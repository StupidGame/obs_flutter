import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import 'models.dart';
import 'stream_metadata.dart';

class StreamInfoPage extends StatefulWidget {
  const StreamInfoPage({
    super.key,
    required this.initialService,
    required this.api,
  });

  final StreamingService initialService;
  final StreamMetadataApi api;

  @override
  State<StreamInfoPage> createState() => _StreamInfoPageState();
}

class _StreamInfoPageState extends State<StreamInfoPage> {
  static const _twitchClientId = String.fromEnvironment('OBS_TWITCH_CLIENT_ID');
  final _token = TextEditingController();
  final _clientId = TextEditingController(text: _twitchClientId);
  final _title = TextEditingController();
  final _description = TextEditingController();

  late StreamingService _service;
  List<YouTubeBroadcast> _broadcasts = [];
  YouTubeBroadcast? _broadcast;
  List<StreamCategory>? _youtubeCategories;
  String? _nextPage;
  TwitchChannel? _channel;
  TwitchDeviceCode? _device;
  StreamCategory? _selectedCategory;
  String _savedTitle = '';
  String _savedDescription = '';
  String? _message;
  bool _busy = false;

  StreamMetadataApi get _api => widget.api;
  bool get _youtube => _service == StreamingService.youtube;
  bool get _connected => _api.connected(_service);
  bool get _titleChanged => _title.text.trim() != _savedTitle.trim();
  bool get _categoryChanged =>
      _selectedCategory != null &&
      _selectedCategory?.id !=
          (_youtube ? _broadcast?.categoryId : _channel?.category?.id);

  @override
  void initState() {
    super.initState();
    _service = widget.initialService == StreamingService.twitch
        ? StreamingService.twitch
        : StreamingService.youtube;
    if (_connected) unawaited(_reload());
  }

  @override
  void dispose() {
    _token.dispose();
    _clientId.dispose();
    _title.dispose();
    _description.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      await action();
    } on StreamMetadataException catch (error) {
      if (mounted) _message = error.message;
    } catch (_) {
      if (mounted) _message = '配信情報の操作に失敗しました。';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _changeService(StreamingService service) {
    if (service == _service) return;
    setState(() {
      _service = service;
      _message = null;
      _clearView();
    });
    if (_connected) unawaited(_reload());
  }

  void _clearView() {
    _token.clear();
    _broadcasts = [];
    _broadcast = null;
    _youtubeCategories = null;
    _nextPage = null;
    _channel = null;
    _device = null;
    _setFields('', '');
  }

  void _disconnect() {
    _api.disconnect(_service);
    setState(() {
      _message = null;
      _clearView();
    });
  }

  void _setFields(String title, String description) {
    _title.text = _savedTitle = title;
    _description.text = _savedDescription = description;
    _selectedCategory = null;
  }

  void _setBroadcast(YouTubeBroadcast? broadcast) {
    _broadcast = broadcast;
    _setFields(broadcast?.title ?? '', broadcast?.description ?? '');
  }

  void _loadBroadcasts(YouTubeBroadcastPage page, {bool append = false}) {
    final broadcasts = {
      if (append)
        for (final item in _broadcasts) item.id: item,
      for (final item in page.broadcasts) item.id: item,
    };
    _broadcasts = broadcasts.values.toList()
      ..sort((a, b) {
        final live = (a.status == 'live' ? 0 : 1).compareTo(
          b.status == 'live' ? 0 : 1,
        );
        return live != 0
            ? live
            : (a.startTime ?? DateTime.utc(9999)).compareTo(
                b.startTime ?? DateTime.utc(9999),
              );
      });
    _nextPage = page.nextPage;
    if (!append || _broadcast == null) {
      _setBroadcast(broadcasts[_broadcast?.id] ?? _broadcasts.firstOrNull);
    }
  }

  void _setChannel(TwitchChannel channel) {
    _channel = channel;
    _setFields(channel.title, '');
  }

  Future<void> _reload({bool append = false}) => _run(() async {
    if (_youtube) {
      final page = await _api.youtubeBroadcasts(
        page: append ? _nextPage : null,
      );
      if (!mounted) return;
      _loadBroadcasts(page, append: append);
      if (_broadcast != null) await _loadYouTubeCategories();
    } else {
      final channel = await _api.twitchChannel();
      if (mounted) _setChannel(channel);
    }
  });

  Future<void> _connectWithToken() => _run(() async {
    final token = _token.text;
    if (_youtube) {
      final page = await _api.connectYouTube(token);
      if (!mounted) return;
      _loadBroadcasts(page);
    } else {
      final channel = await _api.connectTwitch(token);
      if (!mounted) return;
      _setChannel(channel);
    }
    _token.clear();
    if (_youtube && _broadcast != null) await _loadYouTubeCategories();
  });

  Future<void> _loadYouTubeCategories() async {
    if (_youtubeCategories != null) return;
    final locale = WidgetsBinding.instance.platformDispatcher.locale;
    final categories = await _api.youtubeCategories(
      regionCode:
          locale.countryCode ?? (locale.languageCode == 'ja' ? 'JP' : 'US'),
      languageCode: locale.languageCode,
    );
    if (mounted) _youtubeCategories = categories;
  }

  Future<void> _chooseYouTubeCategory() async {
    if (_youtubeCategories == null) await _run(_loadYouTubeCategories);
    if (!mounted || !_connected || _busy || _youtubeCategories == null) return;
    final categories = _youtubeCategories!;
    if (categories.isEmpty) {
      setState(() => _message = '選択できる YouTube カテゴリがありません。');
      return;
    }
    final currentId = _selectedCategory?.id ?? _broadcast?.categoryId;
    final category = await showDialog<StreamCategory>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('YouTube カテゴリ'),
        children: [
          for (final category in categories)
            ListTile(
              selected: category.id == currentId,
              title: Text(category.name),
              trailing: category.id == currentId
                  ? const Icon(Icons.check)
                  : null,
              onTap: () => Navigator.pop(context, category),
            ),
        ],
      ),
    );
    if (mounted && category != null) {
      setState(() => _selectedCategory = category);
    }
  }

  Future<void> _chooseTwitchCategory() async {
    final category = await showDialog<StreamCategory>(
      context: context,
      builder: (context) => _TwitchCategoryPicker(api: _api),
    );
    if (mounted) {
      setState(() {
        if (category != null) _selectedCategory = category;
      });
    }
  }

  Future<void> _requestDeviceCode() => _run(() async {
    final code = await _api.beginTwitchAuthorization(_clientId.text);
    if (mounted) _device = code;
  });

  Future<void> _checkDeviceCode(TwitchDeviceCode code) => _run(() async {
    final channel = await _api.finishTwitchAuthorization(code);
    if (!mounted) return;
    if (channel == null) {
      _message = 'ブラウザで認証を完了してから、もう一度確認してください。';
      return;
    }
    _setChannel(channel);
    _device = null;
  });

  Future<void> _saveYouTube() => _run(() async {
    final broadcast = _broadcast;
    if (broadcast == null) return;
    final title = _titleChanged ? _title.text.trim() : _savedTitle;
    final description = _description.text;
    final result = await _api.saveYouTube(
      broadcast,
      title: title,
      description: description,
      categoryId: _categoryChanged ? _selectedCategory?.id : null,
    );
    if (!mounted) return;
    final updated = YouTubeBroadcast(
      id: broadcast.id,
      title: result.title,
      description: result.description,
      channel: broadcast.channel,
      status: broadcast.status,
      categoryId: result.categoryId,
      liveChatId: broadcast.liveChatId,
      startTime: broadcast.startTime,
    );
    _broadcasts = [
      for (final item in _broadcasts) item.id == updated.id ? updated : item,
    ];
    _setBroadcast(updated);
    _message = 'YouTube の配信情報を更新しました。';
  });

  Future<void> _saveTwitch() => _run(() async {
    final channel = _channel;
    if (channel == null) return;
    final title = _titleChanged ? _title.text.trim() : channel.title;
    final category = _categoryChanged ? _selectedCategory : null;
    await _api.saveTwitch(
      title: _titleChanged ? title : null,
      categoryId: category?.id,
    );
    if (!mounted) return;
    _setChannel((
      login: channel.login,
      title: title,
      category: category ?? channel.category,
      canEditBroadcast: channel.canEditBroadcast,
    ));
    _message = 'Twitch の配信情報を更新しました。';
  });

  Future<void> _open(Uri uri) async {
    try {
      if (await launchUrl(uri, mode: LaunchMode.externalApplication)) return;
    } catch (_) {
      // Show the same error when a browser is unavailable.
    }
    if (mounted) setState(() => _message = 'ブラウザを開けませんでした。');
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('配信情報'),
      actions: [
        if (_connected)
          IconButton(
            tooltip: '接続解除',
            onPressed: _busy ? null : _disconnect,
            icon: const Icon(Icons.logout),
          ),
      ],
    ),
    body: SafeArea(
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 600),
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              SegmentedButton<StreamingService>(
                segments: const [
                  ButtonSegment(
                    value: StreamingService.youtube,
                    label: Text('YouTube Live'),
                  ),
                  ButtonSegment(
                    value: StreamingService.twitch,
                    label: Text('Twitch'),
                  ),
                ],
                selected: {_service},
                onSelectionChanged: _busy
                    ? null
                    : (selection) => _changeService(selection.single),
              ),
              const SizedBox(height: 16),
              if (_busy) const LinearProgressIndicator(),
              if (_message case final message?)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  child: Semantics(liveRegion: true, child: Text(message)),
                ),
              ...(_connected
                  ? (_youtube
                        ? _youtubeFields(context)
                        : _twitchFields(context))
                  : _connectionFields()),
            ],
          ),
        ),
      ),
    ),
  );

  List<Widget> _connectionFields() {
    if (_youtube) {
      return [
        const Text('配信枠を編集する Google アカウントのアクセストークンを入力してください。'),
        const SizedBox(height: 12),
        _tokenField(),
        ExpansionTile(
          title: const Text('アクセストークンを取得'),
          children: [
            const ListTile(
              title: Text(
                'OAuth 2.0 Playground で YouTube の権限を認可し、Access token をコピーします。',
              ),
              subtitle: SelectableText(StreamMetadataApi.youtubeScope),
            ),
            TextButton.icon(
              onPressed: () => _open(
                Uri.https('developers.google.com', '/oauthplayground/'),
              ),
              icon: const Icon(Icons.open_in_new),
              label: const Text('OAuth 2.0 Playground を開く'),
            ),
          ],
        ),
      ];
    }

    if (_device case final device?) {
      return [
        const Text('ブラウザで Twitch の認証を完了してください。'),
        const SizedBox(height: 8),
        SelectableText(device.userCode, style: const TextStyle(fontSize: 24)),
        const SizedBox(height: 12),
        FilledButton.tonalIcon(
          onPressed: _busy ? null : () => _open(device.verificationUri),
          icon: const Icon(Icons.open_in_new),
          label: const Text('Twitch で認証'),
        ),
        const SizedBox(height: 8),
        FilledButton(
          onPressed: _busy ? null : () => _checkDeviceCode(device),
          child: const Text('認証を確認'),
        ),
        TextButton(
          onPressed: _busy ? null : () => setState(() => _device = null),
          child: const Text('認証コードを取り消す'),
        ),
      ];
    }

    return [
      TextField(
        controller: _clientId,
        enabled: !_busy,
        autocorrect: false,
        decoration: const InputDecoration(labelText: 'Twitch クライアント ID'),
      ),
      const SizedBox(height: 12),
      FilledButton(
        onPressed: _busy ? null : _requestDeviceCode,
        child: const Text('認証コードを取得'),
      ),
      TextButton.icon(
        onPressed: () => _open(Uri.https('dev.twitch.tv', '/console/apps')),
        icon: const Icon(Icons.open_in_new),
        label: const Text('Twitch アプリの登録画面を開く'),
      ),
      ExpansionTile(
        title: const Text('アクセストークンで接続'),
        children: [_tokenField()],
      ),
    ];
  }

  Widget _tokenField() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      TextField(
        controller: _token,
        enabled: !_busy,
        obscureText: true,
        autocorrect: false,
        enableSuggestions: false,
        decoration: InputDecoration(
          labelText: 'OAuth アクセストークン',
          suffixIcon: IconButton(
            tooltip: 'アクセストークンを貼り付け',
            onPressed: _busy
                ? null
                : () async {
                    final value = await Clipboard.getData(Clipboard.kTextPlain);
                    if (mounted && !_busy && value?.text != null) {
                      _token.text = value!.text!;
                    }
                  },
            icon: const Icon(Icons.content_paste),
          ),
        ),
      ),
      const SizedBox(height: 12),
      FilledButton(
        onPressed: _busy ? null : _connectWithToken,
        child: Text('${_service.label} に接続'),
      ),
    ],
  );

  List<Widget> _youtubeFields(BuildContext context) => [
    Row(
      children: [
        const Expanded(child: Text('編集する配信枠')),
        IconButton(
          tooltip: '配信枠を再読み込み',
          onPressed: _busy ? null : () => _reload(),
          icon: const Icon(Icons.refresh),
        ),
      ],
    ),
    if (_broadcasts.isEmpty && !_busy) const Text('配信中または予約済みの配信枠がありません。'),
    if (_broadcasts.isNotEmpty)
      DropdownButton<String>(
        value: _broadcast?.id,
        isExpanded: true,
        items: [
          for (final broadcast in _broadcasts)
            DropdownMenuItem(
              value: broadcast.id,
              child: Text(
                _broadcastLabel(context, broadcast),
                overflow: TextOverflow.ellipsis,
              ),
            ),
        ],
        onChanged: _busy
            ? null
            : (id) => setState(
                () => _setBroadcast(
                  _broadcasts.where((item) => item.id == id).firstOrNull,
                ),
              ),
      ),
    if (_nextPage != null)
      TextButton(
        onPressed: _busy ? null : () => _reload(append: true),
        child: const Text('さらに配信枠を読み込む'),
      ),
    if (_broadcast != null) ...[
      const SizedBox(height: 12),
      _titleField(enabled: !_busy, max: 100),
      const SizedBox(height: 12),
      _descriptionField(),
      const SizedBox(height: 12),
      _categoryField(
        name: _youtubeCategoryName,
        onTap: _busy ? null : _chooseYouTubeCategory,
      ),
      const SizedBox(height: 12),
      FilledButton(
        onPressed:
            !_busy &&
                (_titleChanged ||
                    _description.text != _savedDescription ||
                    _categoryChanged)
            ? _saveYouTube
            : null,
        child: const Text('YouTube の配信情報を保存'),
      ),
    ],
  ];

  String? get _youtubeCategoryName {
    final categoryId = _broadcast?.categoryId;
    if (categoryId == null) return null;
    return _youtubeCategories
            ?.where((category) => category.id == categoryId)
            .firstOrNull
            ?.name ??
        '現在のカテゴリ（ID: $categoryId）';
  }

  String _broadcastLabel(BuildContext context, YouTubeBroadcast broadcast) {
    if (broadcast.status == 'live') return '配信中 · ${broadcast.title}';
    final time = broadcast.startTime?.toLocal();
    if (time == null) return broadcast.title;
    final localizations = MaterialLocalizations.of(context);
    final date = localizations.formatShortDate(time);
    final clock = localizations.formatTimeOfDay(TimeOfDay.fromDateTime(time));
    return '$date $clock · ${broadcast.title}';
  }

  List<Widget> _twitchFields(BuildContext context) => [
    if (_channel case final channel?) ...[
      Text('@${channel.login}', style: Theme.of(context).textTheme.titleMedium),
      const SizedBox(height: 12),
      _titleField(enabled: !_busy && channel.canEditBroadcast, max: 140),
      _categoryField(
        name: channel.category?.name,
        onTap: !_busy && channel.canEditBroadcast
            ? _chooseTwitchCategory
            : null,
      ),
      if (!channel.canEditBroadcast)
        const Text('配信情報を保存するには channel:manage:broadcast 権限が必要です。'),
      const SizedBox(height: 8),
      FilledButton(
        onPressed:
            !_busy &&
                channel.canEditBroadcast &&
                (_titleChanged || _categoryChanged)
            ? _saveTwitch
            : null,
        child: const Text('Twitch の配信情報を保存'),
      ),
    ] else
      TextButton(
        onPressed: _busy ? null : () => _reload(),
        child: const Text('チャンネル情報を再読み込み'),
      ),
  ];

  Widget _categoryField({
    required String? name,
    required VoidCallback? onTap,
  }) => ListTile(
    contentPadding: EdgeInsets.zero,
    enabled: onTap != null,
    title: const Text('カテゴリ'),
    subtitle: Text(_selectedCategory?.name ?? name ?? 'カテゴリを選択'),
    trailing: const Icon(Icons.arrow_drop_down),
    onTap: onTap,
  );

  Widget _titleField({required bool enabled, required int max}) => TextField(
    controller: _title,
    enabled: enabled,
    maxLength: max,
    decoration: const InputDecoration(labelText: '配信タイトル'),
    onChanged: (_) => setState(() {}),
  );

  Widget _descriptionField() => TextField(
    controller: _description,
    enabled: !_busy,
    minLines: 3,
    maxLines: 8,
    decoration: const InputDecoration(labelText: '配信の説明文'),
    onChanged: (_) => setState(() {}),
  );
}

class _TwitchCategoryPicker extends StatefulWidget {
  const _TwitchCategoryPicker({required this.api});

  final StreamMetadataApi api;

  @override
  State<_TwitchCategoryPicker> createState() => _TwitchCategoryPickerState();
}

class _TwitchCategoryPickerState extends State<_TwitchCategoryPicker> {
  final _query = TextEditingController();
  List<StreamCategory>? _results;
  String? _error;
  bool _searching = false;

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  Future<void> _search() async {
    final query = _query.text.trim();
    if (_searching || query.isEmpty) return;
    setState(() {
      _searching = true;
      _error = null;
      _results = null;
    });
    try {
      final results = await widget.api.searchTwitchCategories(query);
      if (mounted) _results = results;
    } on StreamMetadataException catch (error) {
      if (mounted) _error = error.message;
    } finally {
      if (mounted) setState(() => _searching = false);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Twitch カテゴリ'),
    content: SizedBox(
      width: 420,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _query,
            enabled: !_searching,
            textInputAction: TextInputAction.search,
            onSubmitted: (_) => _search(),
            decoration: InputDecoration(
              labelText: 'カテゴリ名で検索',
              suffixIcon: IconButton(
                tooltip: '検索',
                icon: const Icon(Icons.search),
                onPressed: _searching ? null : _search,
              ),
            ),
          ),
          if (_searching) const LinearProgressIndicator(),
          if (_error case final error?) Text(error),
          if (_results case final results?)
            if (results.isEmpty)
              const Text('該当するカテゴリがありません。')
            else
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: results.length,
                  itemBuilder: (context, index) {
                    final category = results[index];
                    return ListTile(
                      title: Text(category.name),
                      onTap: () => Navigator.pop(context, category),
                    );
                  },
                ),
              ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('キャンセル'),
      ),
    ],
  );
}
