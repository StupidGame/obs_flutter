import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'src/models.dart';
import 'src/plugins_page.dart';

const studioChannel = MethodChannel('obs_flutter/studio');
const studioEvents = EventChannel('obs_flutter/events');
const studioAccent = Color(0xff83efc9);
const studioPanel = Color(0xff1a2224);

void main() => runApp(const StudioApp());

class StudioApp extends StatelessWidget {
  const StudioApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'OBS Flutter',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      colorScheme: ColorScheme.fromSeed(
        seedColor: studioAccent,
        brightness: Brightness.dark,
        surface: studioPanel,
      ),
      scaffoldBackgroundColor: const Color(0xff101516),
      inputDecorationTheme: const InputDecorationTheme(
        border: OutlineInputBorder(),
      ),
    ),
    home: const StudioPage(),
  );
}

class StudioPage extends StatefulWidget {
  const StudioPage({super.key});

  @override
  State<StudioPage> createState() => _StudioPageState();
}

class _StudioPageState extends State<StudioPage> {
  final _scenes = [const Scene('カメラ', CaptureSource.back, '')];
  final _packs = <PluginPack>[];
  List<Map<Object?, Object?>> _clips = [];
  late final StreamSubscription<dynamic> _events;
  OutputSettings _settings = const OutputSettings();
  String _streamKey = '';
  String _stream = 'idle';
  String? _notice;
  int _selected = 0;
  int _tab = 0;
  int? _texture;
  int _bitrate = 0;
  bool _capturing = false;
  bool _recording = false;
  bool _muted = false;
  bool _busy = true;
  bool _ready = false;

  Scene get _scene => _scenes[_selected];
  bool get _outputActive => _stream != 'idle' || _recording;

  @override
  void initState() {
    super.initState();
    _events = studioEvents.receiveBroadcastStream().listen(
      _onEvent,
      onError: (Object error) {
        if (mounted) setState(() => _notice = '映像エンジンに接続できません。');
      },
    );
    unawaited(_load());
  }

  @override
  void dispose() {
    unawaited(_events.cancel());
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final raw = await studioChannel.invokeMethod<String>('load');
      if (!mounted) return;
      if (raw != null) {
        final data = jsonDecode(raw);
        if (data is! Map || data['scenes'] is! List || data['packs'] is! List) {
          throw const FormatException('保存した設定の形式が不明です。');
        }
        final scenes = (data['scenes'] as List).map(Scene.fromJson).toList();
        final packs = (data['packs'] as List).map(PluginPack.fromJson).toList();
        if (scenes.isNotEmpty) {
          _scenes
            ..clear()
            ..addAll(scenes);
        }
        _packs.addAll(packs);
        _settings = OutputSettings.fromJson(data['output']);
      }
      _ready = true;
    } on FormatException {
      _ready = true;
      _notice = '保存済み設定を読み取れなかったため、初期設定を使用します。';
    } catch (_) {
      _notice = '映像エンジンを初期化できませんでした。';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _save() => studioChannel.invokeMethod<void>(
    'save',
    jsonEncode({
      'scenes': _scenes.map((scene) => scene.toJson()).toList(),
      'packs': _packs.map((pack) => pack.toJson()).toList(),
      'output': _settings.toJson(),
    }),
  );

  void _onEvent(dynamic event) {
    if (!mounted || event is! Map) return;
    setState(() {
      switch (event['type']) {
        case 'stream':
          _stream = event['state'] as String;
          if (_stream == 'idle') _bitrate = 0;
        case 'bitrate':
          if (_stream == 'live') _bitrate = (event['value'] as int) ~/ 1000;
        case 'recording':
          _recording = event['active'] == true;
        case 'captureStopped':
          _capturing = false;
          _texture = null;
          _recording = false;
          _stream = 'idle';
          _bitrate = 0;
      }
      if (event['message'] case final String message) _notice = message;
    });
    if (_tab == 1 &&
        (event['type'] == 'recording' || event['type'] == 'captureStopped')) {
      unawaited(_loadClips());
    }
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      await action();
    } on PlatformException catch (error) {
      _notice = error.message ?? '操作に失敗しました。';
    } on FormatException catch (error) {
      _notice = error.message;
    } catch (_) {
      _notice = '操作に失敗しました。もう一度試してください。';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _activate() => _run(() async {
    if (_capturing) {
      await studioChannel.invokeMethod<void>('deactivate');
      _capturing = false;
      _texture = null;
    } else {
      _texture = await studioChannel.invokeMethod<int>('activate', {
        ..._settings.encoder,
        ..._scene.toJson(),
        'muted': _muted,
      });
      _capturing = true;
    }
  });

  Future<bool> _applyScene(Scene next) async {
    if (!_capturing) return true;
    final changesScreen =
        (next.source == CaptureSource.screen) !=
        (_scene.source == CaptureSource.screen);
    if (changesScreen) {
      if (_outputActive) {
        _notice = '画面とカメラを切り替えるには、配信と録画を停止してください。';
        return false;
      }
      await studioChannel.invokeMethod<void>('deactivate');
      _capturing = false;
      _texture = null;
    } else {
      await studioChannel.invokeMethod<void>('scene', next.toJson());
    }
    return true;
  }

  void _selectScene(int index) => _run(() async {
    if (index != _selected && await _applyScene(_scenes[index])) {
      _selected = index;
    }
  });

  Future<void> _editScene([int? index]) async {
    final value = await showDialog<Scene>(
      context: context,
      builder: (_) =>
          _SceneDialog(initial: index == null ? null : _scenes[index]),
    );
    if (value == null || !mounted) return;
    await _run(() async {
      if (index == null) {
        _scenes.add(value);
      } else if (index != _selected || await _applyScene(value)) {
        _scenes[index] = value;
      }
      await _save();
    });
  }

  void _deleteScene(int index) => _run(() async {
    if (_scenes.length <= 1) return;
    if (_selected == index) {
      final next = index == 0 ? _scenes[1] : _scenes[index - 1];
      if (!await _applyScene(next)) return;
      _selected = index == 0 ? 0 : index - 1;
    } else if (_selected > index) {
      _selected--;
    }
    _scenes.removeAt(index);
    await _save();
  });

  Future<void> _editOutput() async {
    final value = await showDialog<(OutputSettings, String)>(
      context: context,
      builder: (_) => _OutputDialog(
        settings: _settings,
        keyValue: _streamKey,
        captureActive: _capturing,
      ),
    );
    if (value == null || !mounted) return;
    await _run(() async {
      _settings = value.$1;
      _streamKey = value.$2;
      await _save();
    });
  }

  Future<void> _streamAction() async {
    if (_stream == 'idle' && (_settings.server.isEmpty || _streamKey.isEmpty)) {
      await _editOutput();
      return;
    }
    await _run(() async {
      if (_stream == 'stopping') return;
      if (_stream != 'idle') {
        await studioChannel.invokeMethod<void>('stopStream');
      } else {
        setState(() => _stream = 'connecting');
        try {
          await studioChannel.invokeMethod<void>('startStream', {
            'server': _settings.server,
            'key': _streamKey,
          });
        } catch (_) {
          _stream = 'idle';
          rethrow;
        }
      }
    });
  }

  Future<void> _loadClips() async {
    try {
      final clips = await studioChannel.invokeListMethod<Map<Object?, Object?>>(
        'recordings',
      );
      if (mounted) setState(() => _clips = clips ?? []);
    } on PlatformException {
      if (mounted) setState(() => _notice = '録画一覧を取得できませんでした。');
    }
  }

  Future<void> _install(PluginPack pack) => _run(() async {
    final existing = _packs.indexWhere((item) => item.id == pack.id);
    if (existing == -1) {
      _packs.add(pack);
    } else {
      _packs[existing] = pack;
    }
    final added = _copyPackScenes(pack);
    await _save();
    _notice =
        '${pack.name} をインストールしました。'
        '${added == 0 ? '' : 'スタジオに $added 件のシーンを追加しました。'}';
  });

  Future<void> _importPlugin() async {
    PluginPack? parsed;
    await _run(() async {
      final data = await studioChannel.invokeMethod<Uint8List>('pickPlugin');
      if (data != null) parsed = PluginPack.parse(utf8.decode(data));
    });
    if (parsed case final pack?) await _install(pack);
  }

  Future<void> _addPackScenes(PluginPack pack) => _run(() async {
    final added = _copyPackScenes(pack);
    await _save();
    _notice = added == 0 ? 'このパックのシーンは追加済みです。' : '$added 件のシーンを追加しました。';
  });

  int _copyPackScenes(PluginPack pack) {
    final existing = _scenes.map((scene) => jsonEncode(scene.toJson())).toSet();
    final added = pack.scenes
        .where((scene) => existing.add(jsonEncode(scene.toJson())))
        .toList();
    _scenes.addAll(added);
    return added.length;
  }

  @override
  Widget build(BuildContext context) {
    final enabled = !_busy && _ready;
    return Scaffold(
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        title: const Row(
          children: [
            Icon(Icons.radio_button_checked, color: studioAccent),
            SizedBox(width: 10),
            Text('OBS Flutter', style: TextStyle(fontWeight: FontWeight.w700)),
          ],
        ),
        actions: [
          IconButton(
            tooltip: '出力設定',
            onPressed: enabled && _stream == 'idle' ? _editOutput : null,
            icon: const Icon(Icons.tune),
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            if (_notice case final note?)
              Material(
                color: studioPanel,
                child: ListTile(
                  dense: true,
                  leading: const Icon(Icons.info_outline),
                  title: Text(note),
                  trailing: IconButton(
                    tooltip: '閉じる',
                    onPressed: () => setState(() => _notice = null),
                    icon: const Icon(Icons.close),
                  ),
                ),
              ),
            if (_busy) const LinearProgressIndicator(minHeight: 2),
            Expanded(
              child: switch (_tab) {
                1 => _recordings(enabled),
                2 => PluginsPage(
                  installed: _packs,
                  enabled: enabled,
                  onImport: _importPlugin,
                  onInstallStarter: () => _install(PluginPack.starter),
                  onAddScenes: _addPackScenes,
                  onRemove: (pack) => _run(() async {
                    _packs.remove(pack);
                    await _save();
                    _notice = '${pack.name} をアンインストールしました。';
                  }),
                ),
                _ => _studio(enabled),
              },
            ),
          ],
        ),
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        onDestinationSelected: (index) {
          setState(() => _tab = index);
          if (index == 1) unawaited(_loadClips());
        },
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.videocam_outlined),
            label: 'スタジオ',
          ),
          NavigationDestination(
            icon: Icon(Icons.video_library_outlined),
            label: '録画',
          ),
          NavigationDestination(
            icon: Icon(Icons.extension_outlined),
            label: 'プラグイン',
          ),
        ],
      ),
    );
  }

  Widget _studio(bool enabled) {
    final preview = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            const Expanded(
              child: Text(
                'プレビュー',
                style: TextStyle(fontSize: 19, fontWeight: FontWeight.w700),
              ),
            ),
            if (_stream != 'idle')
              _Status(switch (_stream) {
                'live' => 'LIVE',
                'stopping' => '停止中',
                _ => '接続中',
              }, const Color(0xffff8f89)),
            if (_recording) const _Status('REC', Color(0xffffb680)),
          ],
        ),
        const SizedBox(height: 12),
        ClipRRect(
          borderRadius: BorderRadius.circular(18),
          child: ColoredBox(
            color: const Color(0xff0a0e0f),
            child: AspectRatio(
              aspectRatio: 16 / 9,
              child: Center(
                child: _capturing && _scene.source != CaptureSource.screen
                    ? AspectRatio(
                        aspectRatio: _settings.portrait ? 9 / 16 : 16 / 9,
                        child: Platform.isAndroid
                            ? Texture(textureId: _texture!)
                            : const UiKitView(viewType: 'obs_flutter/preview'),
                      )
                    : Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            _capturing
                                ? Icons.screen_share_outlined
                                : Icons.videocam_off_outlined,
                            size: 36,
                            color: studioAccent,
                          ),
                          const SizedBox(height: 10),
                          Text(_capturing ? '画面キャプチャ中' : _scene.source.label),
                        ],
                      ),
              ),
            ),
          ),
        ),
        const SizedBox(height: 10),
        Text(
          '${_settings.resolution}p・30 fps・${_settings.portrait ? '縦' : '横'}'
          '${_bitrate > 0 ? '・$_bitrate kbps' : ''}',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 18),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            FilledButton.tonalIcon(
              onPressed: enabled && !_outputActive ? _activate : null,
              icon: Icon(_capturing ? Icons.stop : Icons.visibility_outlined),
              label: Text(_capturing ? 'キャプチャを停止' : 'キャプチャを開始'),
            ),
            OutlinedButton.icon(
              onPressed: enabled
                  ? () => _run(() async {
                      if (_capturing) {
                        await studioChannel.invokeMethod<void>('mute', !_muted);
                      }
                      _muted = !_muted;
                    })
                  : null,
              icon: Icon(_muted ? Icons.mic_off_outlined : Icons.mic_none),
              label: Text(_muted ? 'ミュート中' : 'マイク'),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: FilledButton.icon(
                onPressed: enabled && _capturing ? _streamAction : null,
                icon: Icon(_stream != 'idle' ? Icons.stop : Icons.sensors),
                label: Text(_stream == 'idle' ? '配信開始' : '配信停止'),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: FilledButton.tonalIcon(
                onPressed: enabled && _capturing
                    ? () => _run(() async {
                        await studioChannel.invokeMethod<void>(
                          _recording ? 'stopRecord' : 'startRecord',
                        );
                      })
                    : null,
                icon: Icon(_recording ? Icons.stop : Icons.fiber_manual_record),
                label: Text(_recording ? '録画停止' : '録画開始'),
              ),
            ),
          ],
        ),
      ],
    );

    final scenes = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            const Expanded(
              child: Text(
                'シーン',
                style: TextStyle(fontSize: 19, fontWeight: FontWeight.w700),
              ),
            ),
            IconButton(
              tooltip: 'シーンを追加',
              onPressed: enabled ? () => _editScene() : null,
              icon: const Icon(Icons.add),
            ),
          ],
        ),
        for (final (index, scene) in _scenes.indexed)
          Card(
            margin: const EdgeInsets.only(bottom: 8),
            color: index == _selected ? const Color(0xff273d36) : studioPanel,
            child: ListTile(
              selected: index == _selected,
              leading: Icon(
                scene.source == CaptureSource.screen
                    ? Icons.screen_share_outlined
                    : Icons.videocam_outlined,
              ),
              title: Text(scene.name),
              subtitle: Text(
                scene.overlay.isEmpty
                    ? scene.source.label
                    : '${scene.source.label} · ${scene.overlay}',
              ),
              onTap: enabled ? () => _selectScene(index) : null,
              trailing: PopupMenuButton<String>(
                enabled: enabled,
                tooltip: 'シーンの操作',
                onSelected: (action) {
                  if (action == 'edit') {
                    _editScene(index);
                  } else {
                    _deleteScene(index);
                  }
                },
                itemBuilder: (_) => [
                  const PopupMenuItem(value: 'edit', child: Text('編集')),
                  if (_scenes.length > 1)
                    const PopupMenuItem(value: 'delete', child: Text('削除')),
                ],
              ),
            ),
          ),
      ],
    );

    return LayoutBuilder(
      builder: (context, constraints) => ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          if (constraints.maxWidth >= 760)
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(flex: 3, child: preview),
                const SizedBox(width: 24),
                Expanded(flex: 2, child: scenes),
              ],
            )
          else ...[
            preview,
            const SizedBox(height: 20),
            scenes,
          ],
        ],
      ),
    );
  }

  Widget _recordings(bool enabled) {
    if (_clips.isEmpty) return const Center(child: Text('保存済みの録画はありません。'));
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        for (final clip in _clips)
          Card(
            child: ListTile(
              leading: const Icon(Icons.movie_outlined),
              title: Text(clip['name'] as String),
              subtitle: Text(
                '${((clip['bytes'] as int) / 1000000).toStringAsFixed(1)} MB',
              ),
              trailing: IconButton(
                tooltip: '録画を共有',
                icon: const Icon(Icons.ios_share),
                onPressed: enabled
                    ? () => _run(
                        () => studioChannel.invokeMethod<void>(
                          'share',
                          clip['name'],
                        ),
                      )
                    : null,
              ),
            ),
          ),
      ],
    );
  }
}

class _Status extends StatelessWidget {
  const _Status(this.label, this.color);
  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(left: 7),
    child: Chip(
      label: Text(
        label,
        style: TextStyle(color: color, fontWeight: FontWeight.bold),
      ),
      visualDensity: VisualDensity.compact,
    ),
  );
}

class _SceneDialog extends StatefulWidget {
  const _SceneDialog({required this.initial});
  final Scene? initial;

  @override
  State<_SceneDialog> createState() => _SceneDialogState();
}

class _SceneDialogState extends State<_SceneDialog> {
  final _form = GlobalKey<FormState>();
  late final _name = TextEditingController(text: widget.initial?.name);
  late final _overlay = TextEditingController(text: widget.initial?.overlay);
  late var _source = widget.initial?.source ?? CaptureSource.back;

  @override
  void dispose() {
    _name.dispose();
    _overlay.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.initial == null ? 'シーンを追加' : 'シーンを編集'),
    scrollable: true,
    content: Form(
      key: _form,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextFormField(
            controller: _name,
            maxLength: 40,
            decoration: const InputDecoration(labelText: 'シーン名'),
            validator: (value) => value!.trim().isEmpty ? '名前を入力してください。' : null,
          ),
          DropdownButtonFormField(
            initialValue: _source,
            decoration: const InputDecoration(labelText: '映像ソース'),
            items: [
              for (final source in CaptureSource.values)
                DropdownMenuItem(value: source, child: Text(source.label)),
            ],
            onChanged: (source) => setState(() => _source = source!),
          ),
          const SizedBox(height: 12),
          TextFormField(
            controller: _overlay,
            maxLength: 60,
            decoration: const InputDecoration(labelText: 'テキスト（任意）'),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('キャンセル'),
      ),
      FilledButton(
        onPressed: () {
          if (_form.currentState!.validate()) {
            Navigator.pop(
              context,
              Scene(_name.text.trim(), _source, _overlay.text.trim()),
            );
          }
        },
        child: const Text('保存'),
      ),
    ],
  );
}

class _OutputDialog extends StatefulWidget {
  const _OutputDialog({
    required this.settings,
    required this.keyValue,
    required this.captureActive,
  });
  final OutputSettings settings;
  final String keyValue;
  final bool captureActive;

  @override
  State<_OutputDialog> createState() => _OutputDialogState();
}

class _OutputDialogState extends State<_OutputDialog> {
  final _form = GlobalKey<FormState>();
  late final _server = TextEditingController(text: widget.settings.server);
  late final _key = TextEditingController(text: widget.keyValue);
  late final _bitrate = TextEditingController(
    text: '${widget.settings.bitrate}',
  );
  late var _resolution = widget.settings.resolution;
  late var _portrait = widget.settings.portrait;

  @override
  void dispose() {
    _server.dispose();
    _key.dispose();
    _bitrate.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('出力設定'),
    scrollable: true,
    content: Form(
      key: _form,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          DropdownButtonFormField<int>(
            initialValue: _resolution,
            decoration: const InputDecoration(labelText: '解像度'),
            items: const [
              DropdownMenuItem(value: 720, child: Text('720p')),
              DropdownMenuItem(value: 1080, child: Text('1080p')),
            ],
            onChanged: widget.captureActive
                ? null
                : (value) => setState(() => _resolution = value!),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('縦向き映像'),
            value: _portrait,
            onChanged: widget.captureActive
                ? null
                : (value) => setState(() => _portrait = value),
          ),
          TextFormField(
            controller: _bitrate,
            enabled: !widget.captureActive,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(labelText: '映像ビットレート（kbps）'),
            validator: (value) {
              final rate = int.tryParse(value ?? '');
              return rate == null || rate < 500 || rate > 12000
                  ? '500〜12000 を指定してください。'
                  : null;
            },
          ),
          const SizedBox(height: 12),
          TextFormField(
            controller: _server,
            autocorrect: false,
            keyboardType: TextInputType.url,
            decoration: const InputDecoration(
              labelText: 'RTMP / RTMPS サーバー',
              hintText: 'rtmps://example.com/live',
            ),
            validator: (value) => value!.trim().isEmpty
                ? null
                : OutputSettings.serverError(value.trim()),
          ),
          const SizedBox(height: 12),
          TextFormField(
            controller: _key,
            obscureText: true,
            autocorrect: false,
            enableSuggestions: false,
            decoration: const InputDecoration(labelText: 'ストリームキー'),
            validator: (value) {
              final key = value!.trim();
              if (_server.text.trim().isNotEmpty && key.isEmpty) {
                return 'ストリームキーを入力してください。';
              }
              if (key.contains(RegExp(r'\s')) ||
                  key.startsWith('/') ||
                  key.contains('#')) {
                return 'ストリームキーの形式を確認してください。';
              }
              return null;
            },
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('キャンセル'),
      ),
      FilledButton(
        onPressed: () {
          if (_form.currentState!.validate()) {
            Navigator.pop(context, (
              OutputSettings(
                resolution: _resolution,
                portrait: _portrait,
                bitrate: int.parse(_bitrate.text),
                server: _server.text.trim().replaceFirst(RegExp(r'/+$'), ''),
              ),
              _key.text.trim(),
            ));
          }
        },
        child: const Text('保存'),
      ),
    ],
  );
}
