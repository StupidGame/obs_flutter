import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import 'src/desktop_studio.dart';
import 'src/models.dart';
import 'src/plugins_page.dart';
import 'src/stream_chat_overlay.dart';
import 'src/stream_info_page.dart';
import 'src/stream_metadata.dart';

const studioChannel = MethodChannel('obs_flutter/studio');
const studioEvents = EventChannel('obs_flutter/events');
const _studioWindow = MethodChannel('obs_flutter/window');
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
  final _metadata = StreamMetadataApi();
  late final StreamChatFeed _chat;
  List<Map<Object?, Object?>> _clips = [];
  late final StreamSubscription<dynamic> _events;
  late final DesktopStudio? _desktop;
  AppLifecycleListener? _lifecycle;
  Timer? _floatingStudioUpdate;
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
  bool _chatVisible = false;
  bool _floatingStudio = false;
  bool _studioPinned = false;
  bool _muted = false;
  double _gain = 1;
  bool _busy = true;
  bool _ready = false;

  Scene get _scene => _scenes[_selected];
  bool get _outputActive => _stream != 'idle' || _recording;
  StreamingService get _service => StreamingService.forServer(_settings.server);

  @override
  void initState() {
    super.initState();
    _chat = StreamChatFeed(_metadata)..addListener(_syncFloatingStudio);
    final desktopPlatform = {
      TargetPlatform.windows,
      TargetPlatform.linux,
      TargetPlatform.macOS,
    }.contains(defaultTargetPlatform);
    _desktop = desktopPlatform && DesktopStudio.supported
        ? DesktopStudio()
        : null;
    if (_desktop != null) {
      _lifecycle = AppLifecycleListener(
        onExitRequested: () async {
          await _invoke<void>('deactivate');
          return AppExitResponse.exit;
        },
      );
    }
    _events = (_desktop?.events.stream ?? studioEvents.receiveBroadcastStream())
        .listen(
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
    _floatingStudioUpdate?.cancel();
    _chat.dispose();
    _metadata.close();
    _lifecycle?.dispose();
    if (_desktop case final desktop?) unawaited(desktop.dispose());
    super.dispose();
  }

  Future<T?> _invoke<T>(String method, [Object? arguments]) {
    final desktop = _desktop;
    return desktop == null
        ? studioChannel.invokeMethod<T>(method, arguments)
        : desktop.invoke<T>(method, arguments);
  }

  Future<void> _load() async {
    try {
      final raw = await _invoke<String>('load');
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
        if (data['microphoneGain'] case final num gain) {
          _gain = gain.clamp(0, 1).toDouble();
        }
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

  Future<void> _save() => _invoke<void>(
    'save',
    jsonEncode({
      'scenes': _scenes.map((scene) => scene.toJson()).toList(),
      'packs': _packs.map((pack) => pack.toJson()).toList(),
      'output': _settings.toJson(),
      'microphoneGain': _gain,
    }),
  );

  void _onEvent(dynamic event) {
    if (!mounted || event is! Map) return;
    final type = event['type'];
    if (type == 'floatingStudioAction') {
      if (!_floatingStudio) return;
      switch (event['action']) {
        case 'stream':
          if (!_busy && _stream != 'stopping') unawaited(_streamAction());
        case 'record':
          unawaited(_recordAction());
        case 'mute':
          unawaited(_muteAction());
      }
      return;
    }
    setState(() {
      switch (type) {
        case 'engine':
          _notice = event['message'] as String?;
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
          _floatingStudio = false;
        case 'floatingStudioClosed':
          _floatingStudio = false;
      }
      if (event['message'] case final String message) _notice = message;
    });
    if (type == 'captureStopped' || type == 'floatingStudioClosed') {
      _syncChatFeed();
    }
    if (type == 'captureStopped') unawaited(_unpinStudio());
    if (type != 'bitrate') _syncFloatingStudio();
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
    _syncFloatingStudio();
    try {
      await action();
    } on PlatformException catch (error) {
      _notice = error.message ?? '操作に失敗しました。';
    } on FormatException catch (error) {
      _notice = error.message;
    } catch (_) {
      _notice = '操作に失敗しました。もう一度試してください。';
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _syncFloatingStudio();
      }
    }
  }

  Future<void> _activate() => _run(() async {
    if (_capturing) {
      await _invoke<void>('deactivate');
      _capturing = false;
      _texture = null;
      _floatingStudio = false;
      _syncChatFeed();
      await _unpinStudio();
    } else {
      _texture = await _invoke<int>('activate', {
        ..._settings.encoder,
        ..._scene.toJson(),
        'muted': _muted,
        'gain': _gain,
      });
      _capturing = true;
    }
  });

  Future<bool> _applyScene(Scene next) async {
    if (!_capturing) return true;
    final mediaChanged =
        (next.source == CaptureSource.media ||
            _scene.source == CaptureSource.media) &&
        (next.source != _scene.source || next.url != _scene.url);
    final changesCapture =
        mediaChanged ||
        (_desktop != null
            ? next.source != _scene.source
            : (next.source == CaptureSource.screen) !=
                  (_scene.source == CaptureSource.screen));
    if (changesCapture) {
      if (_outputActive) {
        _notice = 'この映像ソースに切り替えるには、配信と録画を停止してください。';
        return false;
      }
      await _invoke<void>('deactivate');
      _capturing = false;
      _texture = null;
      await _unpinStudio();
    } else {
      await _invoke<void>('scene', next.toJson());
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

  void _moveScene(int from, int to) => _run(() async {
    if (from == to) return;
    final selected = _scene;
    _scenes.insert(to, _scenes.removeAt(from));
    _selected = _scenes.indexOf(selected);
    await _save();
  });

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

  void _editStreamInfo(StreamingService service) {
    Navigator.of(context, rootNavigator: true).push<void>(
      MaterialPageRoute(
        builder: (_) => StreamInfoPage(initialService: service, api: _metadata),
      ),
    );
  }

  Future<void> _editOutput({bool startStreaming = false}) async {
    final value = await showDialog<(OutputSettings, String)>(
      context: context,
      builder: (_) => _OutputDialog(
        settings: _settings,
        keyValue: _streamKey,
        captureActive: _capturing,
        startStreaming: startStreaming,
        editStreamInfo: _editStreamInfo,
      ),
    );
    if (value == null || !mounted) return;
    await _run(() async {
      _settings = value.$1;
      _streamKey = value.$2;
      _syncChatFeed();
      await _save();
    });
    if (startStreaming &&
        mounted &&
        _streamKey.isNotEmpty &&
        _settings.server.isNotEmpty) {
      await _streamAction();
    }
  }

  Future<void> _streamAction() async {
    if (_stream == 'idle' && (_settings.server.isEmpty || _streamKey.isEmpty)) {
      await _editOutput(startStreaming: true);
      return;
    }
    if (_stream == 'idle' && !_capturing) {
      await _activate();
      if (!mounted || !_capturing) return;
    }
    await _run(() async {
      if (_stream == 'stopping') return;
      if (_stream != 'idle') {
        await _invoke<void>('stopStream');
      } else {
        setState(() => _stream = 'connecting');
        try {
          await _invoke<void>('startStream', {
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

  Future<void> _recordAction() => _run(() async {
    if (_capturing) {
      await _invoke<void>(_recording ? 'stopRecord' : 'startRecord');
    }
  });

  Future<void> _muteAction() => _run(() async {
    if (_capturing) await _invoke<void>('mute', !_muted);
    _muted = !_muted;
  });

  void _syncChatFeed() {
    final monitor = _floatingStudio || (_chatVisible && _tab == 0);
    final service = _service;
    _chat.watch(monitor && service != StreamingService.custom ? service : null);
  }

  Map<String, Object?> get _floatingStudioContent => {
    'stream': _stream,
    'recording': _recording,
    'muted': _muted,
    'busy': _busy,
    'canStartStream': _streamKey.isNotEmpty && _settings.server.isNotEmpty,
    'notice': _notice,
    'chatStatus': _service == StreamingService.custom
        ? null
        : _chat.status ?? (_chat.needsAccount ? 'スタジオで配信アカウントに接続' : null),
    'messages': [
      for (final message in _chat.messages.take(4))
        [
          if (message.author.isNotEmpty)
            message.author.characters.take(45).string,
          message.text.characters.take(160).string,
        ].join('  '),
    ],
  };

  void _syncFloatingStudio() {
    if (!_floatingStudio || _floatingStudioUpdate?.isActive == true) return;
    _floatingStudioUpdate = Timer(const Duration(milliseconds: 120), () async {
      if (!mounted || !_floatingStudio) return;
      try {
        await _invoke<void>('updateFloatingStudio', _floatingStudioContent);
      } on PlatformException catch (error) {
        if (!mounted) return;
        setState(() {
          _floatingStudio = false;
          _notice = error.message ?? 'フローティングスタジオを更新できませんでした。';
        });
        _syncChatFeed();
      }
    });
  }

  Future<void> _toggleFloatingStudio() => _run(() async {
    if (_floatingStudio) {
      await _invoke<void>('hideFloatingStudio');
      _floatingStudio = false;
    } else {
      final shown = await _invoke<bool>(
        'showFloatingStudio',
        _floatingStudioContent,
      );
      if (!mounted) return;
      _floatingStudio = shown == true && _capturing;
      if (_floatingStudio) {
        _chatVisible = true;
      } else if (_capturing) {
        _notice = 'フローティングスタジオの表示を許可してください。';
      }
    }
    _syncChatFeed();
  });

  Future<void> _toggleStudioPin() => _run(() async {
    final pin = !_studioPinned;
    await _studioWindow.invokeMethod<void>('keepAbove', pin);
    _studioPinned = pin;
    if (!_capturing) await _unpinStudio();
  });

  Future<void> _unpinStudio() async {
    if (!_studioPinned) return;
    try {
      await _studioWindow.invokeMethod<void>('keepAbove', false);
      if (mounted) setState(() => _studioPinned = false);
    } on PlatformException catch (error) {
      if (mounted) {
        setState(() => _notice = error.message ?? '最前面表示を解除できませんでした。');
      }
    }
  }

  Future<void> _loadClips() async {
    try {
      final desktop = _desktop;
      final clips = desktop == null
          ? await studioChannel.invokeListMethod<Map<Object?, Object?>>(
              'recordings',
            )
          : await desktop.invoke<List<Map<Object?, Object?>>>('recordings');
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
      final data = await _invoke<Uint8List>('pickPlugin');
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
            tooltip: '配信情報',
            onPressed: () =>
                _editStreamInfo(StreamingService.forServer(_settings.server)),
            icon: const Icon(Icons.edit_note),
          ),
          IconButton(
            tooltip: '出力設定',
            onPressed: enabled && _stream == 'idle'
                ? () => _editOutput()
                : null,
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
          _syncChatFeed();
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
    final service = _service;
    final showChat = _chatVisible && service != StreamingService.custom;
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
            if (service != StreamingService.custom)
              IconButton(
                tooltip: showChat ? 'コメントを隠す' : 'コメントを表示',
                isSelected: showChat,
                icon: const Icon(Icons.chat_bubble_outline),
                selectedIcon: const Icon(Icons.chat_bubble),
                onPressed: () {
                  setState(() => _chatVisible = !_chatVisible);
                  _syncChatFeed();
                },
              ),
          ],
        ),
        const SizedBox(height: 12),
        ClipRRect(
          borderRadius: BorderRadius.circular(18),
          child: ColoredBox(
            color: const Color(0xff0a0e0f),
            child: AspectRatio(
              aspectRatio: 16 / 9,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Center(
                    child: _capturing && _scene.source != CaptureSource.screen
                        ? AspectRatio(
                            aspectRatio: _settings.portrait ? 9 / 16 : 16 / 9,
                            child: _desktopPreview(),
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
                              Text(
                                _capturing ? '画面キャプチャ中' : _scene.source.label,
                              ),
                            ],
                          ),
                  ),
                  if (showChat)
                    StreamChatOverlay(
                      key: ValueKey(service),
                      feed: _chat,
                      service: service,
                      onConnect: () => _editStreamInfo(service),
                    ),
                ],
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
              onPressed: enabled ? _muteAction : null,
              icon: Icon(_muted ? Icons.mic_off_outlined : Icons.mic_none),
              label: Text(_muted ? 'ミュート中' : 'マイク'),
            ),
            if (defaultTargetPlatform == TargetPlatform.android &&
                _capturing &&
                _scene.source == CaptureSource.screen)
              OutlinedButton.icon(
                onPressed: enabled ? _toggleFloatingStudio : null,
                icon: Icon(
                  _floatingStudio ? Icons.close : Icons.layers_outlined,
                ),
                label: Text(_floatingStudio ? '重ねて表示を終了' : '他のアプリの上に表示'),
              ),
            if (_desktop != null &&
                (_studioPinned ||
                    (_capturing && _scene.source == CaptureSource.screen)))
              OutlinedButton.icon(
                onPressed: enabled ? _toggleStudioPin : null,
                icon: Icon(
                  _studioPinned ? Icons.push_pin : Icons.push_pin_outlined,
                ),
                label: Text(_studioPinned ? '最前面表示を解除' : 'スタジオを最前面に表示'),
              ),
          ],
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: FilledButton.icon(
                onPressed: enabled && _stream != 'stopping'
                    ? _streamAction
                    : null,
                icon: Icon(_stream != 'idle' ? Icons.stop : Icons.sensors),
                label: Text(_stream == 'idle' ? '配信開始' : '配信停止'),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: FilledButton.tonalIcon(
                onPressed: enabled && _capturing ? _recordAction : null,
                icon: Icon(_recording ? Icons.stop : Icons.fiber_manual_record),
                label: Text(_recording ? '録画停止' : '録画開始'),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            const Icon(Icons.volume_down_outlined, size: 19),
            const SizedBox(width: 8),
            const Text('マイク音量'),
            Expanded(
              child: Slider(
                value: _gain,
                divisions: 20,
                label: '${(_gain * 100).round()}%',
                onChanged: enabled
                    ? (gain) => setState(() => _gain = gain)
                    : null,
                onChangeEnd: enabled
                    ? (gain) => _run(() async {
                        if (_capturing) await _invoke<void>('gain', gain);
                        await _save();
                      })
                    : null,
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
        ReorderableListView.builder(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          buildDefaultDragHandles: false,
          itemCount: _scenes.length,
          onReorderItem: (from, to) {
            if (enabled) _moveScene(from, to);
          },
          itemBuilder: (context, index) {
            final scene = _scenes[index];
            return Card(
              key: ObjectKey(scene),
              margin: const EdgeInsets.only(bottom: 8),
              color: index == _selected ? const Color(0xff273d36) : studioPanel,
              child: ListTile(
                selected: index == _selected,
                leading: Icon(switch (scene.source) {
                  CaptureSource.screen => Icons.screen_share_outlined,
                  CaptureSource.media => Icons.link,
                  _ => Icons.videocam_outlined,
                }),
                title: Text(scene.name),
                subtitle: Text(
                  scene.overlay.isEmpty
                      ? scene.source.label
                      : '${scene.source.label} · ${scene.overlay}',
                ),
                onTap: enabled ? () => _selectScene(index) : null,
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    ReorderableDragStartListener(
                      index: index,
                      enabled: enabled && _scenes.length > 1,
                      child: const Padding(
                        padding: EdgeInsets.fromLTRB(8, 12, 8, 12),
                        child: Icon(
                          Icons.drag_handle,
                          semanticLabel: 'ドラッグで並べ替え',
                        ),
                      ),
                    ),
                    PopupMenuButton<String>(
                      enabled: enabled,
                      tooltip: 'シーンの操作',
                      onSelected: (action) {
                        switch (action) {
                          case 'edit':
                            _editScene(index);
                          case 'up':
                            _moveScene(index, index - 1);
                          case 'down':
                            _moveScene(index, index + 1);
                          case 'delete':
                            _deleteScene(index);
                        }
                      },
                      itemBuilder: (_) => [
                        const PopupMenuItem(value: 'edit', child: Text('編集')),
                        if (index > 0)
                          const PopupMenuItem(value: 'up', child: Text('上に移動')),
                        if (index < _scenes.length - 1)
                          const PopupMenuItem(
                            value: 'down',
                            child: Text('下に移動'),
                          ),
                        if (_scenes.length > 1)
                          const PopupMenuItem(
                            value: 'delete',
                            child: Text('削除'),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            );
          },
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

  Widget _desktopPreview() {
    final desktop = _desktop;
    if (desktop == null) {
      return Platform.isAndroid
          ? Texture(textureId: _texture!)
          : const UiKitView(viewType: 'obs_flutter/preview');
    }
    return StreamBuilder<Uint8List>(
      stream: desktop.frames.stream,
      initialData: desktop.latestFrame,
      builder: (context, snapshot) => snapshot.hasData
          ? Image.memory(
              snapshot.data!,
              fit: BoxFit.contain,
              gaplessPlayback: true,
            )
          : const Center(child: CircularProgressIndicator()),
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
                    ? () => _run(() => _invoke<void>('share', clip['name']))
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
  late final _url = TextEditingController(text: widget.initial?.url);
  late var _source = widget.initial?.source ?? CaptureSource.back;

  @override
  void dispose() {
    _name.dispose();
    _overlay.dispose();
    _url.dispose();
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
          if (_source == CaptureSource.media) ...[
            const SizedBox(height: 12),
            TextFormField(
              controller: _url,
              keyboardType: TextInputType.url,
              autocorrect: false,
              decoration: const InputDecoration(labelText: '動画 URL'),
              validator: (value) => Scene.mediaUrlError(value!.trim()),
            ),
          ],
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
              Scene(
                _name.text.trim(),
                _source,
                _overlay.text.trim(),
                url: _source == CaptureSource.media ? _url.text.trim() : null,
              ),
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
    required this.startStreaming,
    required this.editStreamInfo,
  });
  final OutputSettings settings;
  final String keyValue;
  final bool captureActive;
  final bool startStreaming;
  final ValueChanged<StreamingService> editStreamInfo;

  @override
  State<_OutputDialog> createState() => _OutputDialogState();
}

class _OutputDialogState extends State<_OutputDialog> {
  final _form = GlobalKey<FormState>();
  late var _service = StreamingService.forServer(widget.settings.server);
  late final _server = TextEditingController(
    text: widget.settings.server.isEmpty
        ? _service.server
        : widget.settings.server,
  );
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
    title: Text(widget.startStreaming ? '配信先を設定' : '出力設定'),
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
          DropdownButtonFormField<StreamingService>(
            initialValue: _service,
            decoration: const InputDecoration(labelText: '配信先'),
            items: [
              for (final service in StreamingService.values)
                DropdownMenuItem(value: service, child: Text(service.label)),
            ],
            onChanged: (service) {
              if (service == null || service == _service) return;
              setState(() {
                _service = service;
                _server.text = service.server ?? '';
                _key.clear();
              });
            },
          ),
          const SizedBox(height: 10),
          if (_service == StreamingService.custom)
            TextFormField(
              controller: _server,
              autocorrect: false,
              keyboardType: TextInputType.url,
              decoration: const InputDecoration(
                labelText: 'RTMP / RTMPS サーバー',
                hintText: 'rtmps://example.com/live',
              ),
              validator: (value) =>
                  value!.trim().isEmpty && !widget.startStreaming
                  ? null
                  : OutputSettings.serverError(value.trim()),
            )
          else if (_service.dashboard case final dashboard?)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: () async {
                  try {
                    if (await launchUrl(
                      Uri.parse(dashboard),
                      mode: LaunchMode.externalApplication,
                    )) {
                      return;
                    }
                  } catch (_) {
                    // The system may not have a browser configured.
                  }
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('ダッシュボードを開けませんでした。')),
                    );
                  }
                },
                icon: const Icon(Icons.open_in_new),
                label: const Text('配信ダッシュボードを開く'),
              ),
            ),
          if (_service != StreamingService.custom)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: () => widget.editStreamInfo(_service),
                icon: const Icon(Icons.edit_note),
                label: const Text('配信情報を編集'),
              ),
            ),
          const SizedBox(height: 12),
          TextFormField(
            controller: _key,
            obscureText: true,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(
              labelText: 'ストリームキー',
              suffixIcon: IconButton(
                tooltip: 'クリップボードから貼り付け',
                icon: const Icon(Icons.content_paste),
                onPressed: () async {
                  final key = await Clipboard.getData(Clipboard.kTextPlain);
                  if (mounted && key?.text != null) {
                    _key.text = key!.text!.trim();
                  }
                },
              ),
            ),
            validator: (value) {
              final key = value!.trim();
              if (widget.startStreaming && key.isEmpty) {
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
        child: Text(widget.startStreaming ? '保存して配信' : '保存'),
      ),
    ],
  );
}
