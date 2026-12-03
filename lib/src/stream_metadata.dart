import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'models.dart';
import 'stream_chat.dart';

class StreamMetadataException implements Exception {
  const StreamMetadataException(this.message, {this.status, this.reason});
  final String message;
  final int? status;
  final String? reason;
}

typedef StreamCategory = ({String id, String name});

class YouTubeBroadcast {
  const YouTubeBroadcast({
    required this.id,
    required this.title,
    required this.description,
    required this.channel,
    required this.status,
    this.categoryId,
    this.liveChatId,
    this.startTime,
  });

  final String id;
  final String title;
  final String description;
  final String channel;
  final String status;
  final String? categoryId;
  final String? liveChatId;
  final DateTime? startTime;
}

typedef YouTubeBroadcastPage = ({
  List<YouTubeBroadcast> broadcasts,
  String? nextPage,
});

typedef TwitchChannel = ({
  String login,
  String title,
  StreamCategory? category,
  bool canEditBroadcast,
});

class TwitchDeviceCode {
  TwitchDeviceCode._(
    this._clientId,
    this._deviceCode, {
    required this.userCode,
    required this.verificationUri,
    required this.expiresAt,
    required Duration interval,
  }) : _interval = interval,
       _nextPoll = DateTime.now().add(interval);

  final String userCode;
  final Uri verificationUri;
  final DateTime expiresAt;
  final String _clientId;
  final String _deviceCode;
  Duration _interval;
  DateTime _nextPoll;
}

typedef _TwitchAccount = ({
  String token,
  String clientId,
  String id,
  String login,
  Set<String> scopes,
});

class StreamMetadataApi {
  StreamMetadataApi({http.Client? client, this._openTwitchSocket})
    : _client = client ?? http.Client();

  static const youtubeScope =
      'https://www.googleapis.com/auth/youtube.force-ssl';
  static const _twitchBroadcastScope = 'channel:manage:broadcast';
  static const _twitchChatScope = 'user:read:chat';
  static const _twitchDeviceScopes = '$_twitchBroadcastScope $_twitchChatScope';
  static const _deviceGrant = 'urn:ietf:params:oauth:grant-type:device_code';
  static const _timeout = Duration(seconds: 15);
  static const _youtubeHost = 'www.googleapis.com';
  static const _twitchApi = 'api.twitch.tv';
  static const _twitchIdentity = 'id.twitch.tv';

  final http.Client _client;
  final TwitchSocketOpener? _openTwitchSocket;
  final _connectionChanges = StreamController<StreamingService>.broadcast();
  String? _youtubeToken;
  _TwitchAccount? _twitch;
  Timer? _twitchValidation;
  bool _closed = false;

  Stream<StreamingService> get connectionChanges => _connectionChanges.stream;

  bool connected(StreamingService service) => switch (service) {
    StreamingService.youtube => _youtubeToken != null,
    StreamingService.twitch => _twitch != null,
    StreamingService.custom => false,
  };

  void disconnect(StreamingService service) {
    final wasConnected = connected(service);
    switch (service) {
      case StreamingService.youtube:
        _youtubeToken = null;
      case StreamingService.twitch:
        _twitchValidation?.cancel();
        _twitchValidation = null;
        _twitch = null;
      case StreamingService.custom:
        break;
    }
    if (wasConnected && !_closed) _connectionChanges.add(service);
  }

  void close() {
    _closed = true;
    disconnect(StreamingService.youtube);
    disconnect(StreamingService.twitch);
    _client.close();
    unawaited(_connectionChanges.close());
  }

  Future<YouTubeBroadcastPage> connectYouTube(String token) async {
    final credential = _accessToken(token);
    final page = await _youtubeBroadcasts(credential);
    if (!_closed) {
      _youtubeToken = credential;
      _connectionChanges.add(StreamingService.youtube);
    }
    return page;
  }

  Future<YouTubeBroadcastPage> youtubeBroadcasts({String? page}) =>
      _withYouTube((token) => _youtubeBroadcasts(token, page: page));

  Future<List<YouTubeBroadcast>> youtubeLiveChats() =>
      _withYouTube((token) async {
        final page = await _youtubeBroadcasts(token, onlyLive: true);
        return page.broadcasts
            .where((broadcast) => broadcast.liveChatId != null)
            .toList();
      });

  Future<YouTubeBroadcastPage> _youtubeBroadcasts(
    String token, {
    String? page,
    bool onlyLive = false,
  }) async {
    final data = await _request(
      'GET',
      Uri.https(_youtubeHost, '/youtube/v3/liveBroadcasts', {
        'part': 'id,snippet,status',
        if (onlyLive) 'broadcastStatus': 'active' else 'mine': 'true',
        'broadcastType': 'all',
        'maxResults': '50',
        'fields': 'nextPageToken,items(id,snippet(title,description,channelId,categoryId,liveChatId,scheduledStartTime),status(lifeCycleStatus))',
        'pageToken': ?page,
      }),
      token: token,
    );
    final items = _entries(data, 'items');
    final broadcasts = <YouTubeBroadcast>[];
    for (final item in items) {
      final id = item['id'];
      final snippet = item['snippet'];
      final status = item['status'];
      if (id is! String ||
          snippet is! Map<String, dynamic> ||
          status is! Map<String, dynamic>) {
        continue;
      }
      final lifecycle = status['lifeCycleStatus'];
      if (lifecycle is! String || {'complete', 'revoked'}.contains(lifecycle)) {
        continue;
      }
      broadcasts.add(
        YouTubeBroadcast(
          id: id,
          title: snippet['title'] as String? ?? '',
          description: snippet['description'] as String? ?? '',
          channel: snippet['channelId'] as String? ?? '',
          status: lifecycle,
          categoryId: snippet['categoryId'] as String?,
          liveChatId: snippet['liveChatId'] as String?,
          startTime: DateTime.tryParse(
            snippet['scheduledStartTime'] as String? ?? '',
          ),
        ),
      );
    }
    return (broadcasts: broadcasts, nextPage: data['nextPageToken'] as String?);
  }

  Future<YouTubeChatPage> youtubeChatMessages(String chatId, {String? page}) =>
      _withYouTube((token) async {
        final data = await _request(
          'GET',
          Uri.https(_youtubeHost, '/youtube/v3/liveChat/messages', {
            'part': 'id,snippet,authorDetails',
            'liveChatId': chatId,
            'maxResults': '200',
            'fields':
                'nextPageToken,pollingIntervalMillis,offlineAt,'
                'items(id,authorDetails(channelId,displayName),'
                'snippet(type,hasDisplayContent,displayMessage,'
                'messageDeletedDetails(deletedMessageId),'
                'userBannedDetails(bannedUserDetails(channelId))))',
            'pageToken': ?page,
          }),
          token: token,
        );
        final interval = data['pollingIntervalMillis'];
        return (
          events: [
            for (final item in _entries(data, 'items'))
              ?parseYouTubeChatEvent(item),
          ],
          nextPage: data['nextPageToken'] as String?,
          interval: Duration(
            milliseconds: interval is int && interval > 5000 ? interval : 5000,
          ),
          offline: data['offlineAt'] is String,
        );
      });

  Future<List<StreamCategory>> youtubeCategories({
    required String regionCode,
    required String languageCode,
  }) => _withYouTube((token) async {
    final data = await _request(
      'GET',
      Uri.https(_youtubeHost, '/youtube/v3/videoCategories', {
        'part': 'snippet',
        'regionCode': regionCode,
        'hl': languageCode,
        'fields': 'items(id,snippet(title,assignable))',
      }),
      token: token,
    );
    return [
      for (final item in _entries(data, 'items'))
        if (item case {
          'id': final String id,
          'snippet': {'title': final String name, 'assignable': true},
        })
          (id: id, name: name),
    ];
  });

  Future<({String title, String description, String categoryId})> saveYouTube(
    YouTubeBroadcast broadcast, {
    required String title,
    required String description,
    String? categoryId,
  }) async {
    final cleanTitle = title == broadcast.title
        ? title
        : _title(title, max: 100);
    if (utf8.encode(description).length > 5000 ||
        cleanTitle.contains(RegExp('[<>]')) ||
        description.contains(RegExp('[<>]'))) {
      throw const StreamMetadataException(
        'YouTube の説明文は UTF-8 で 5,000 バイトまでです。タイトルと説明文には < と > を使用できません。',
      );
    }
    return _withYouTube((token) async {
      final data = await _request(
        'GET',
        Uri.https(_youtubeHost, '/youtube/v3/videos', {
          'part': 'snippet',
          'id': broadcast.id,
          'fields': 'items(id,snippet(title,description,channelId,categoryId,tags,defaultLanguage,defaultAudioLanguage))',
        }),
        token: token,
      );
      final item = _entries(data, 'items').firstOrNull;
      final snippet = item?['snippet'];
      final currentCategoryId = snippet is Map ? snippet['categoryId'] : null;
      if (item?['id'] != broadcast.id ||
          snippet is! Map<String, dynamic> ||
          broadcast.channel.isEmpty ||
          snippet['channelId'] != broadcast.channel ||
          currentCategoryId is! String) {
        throw const StreamMetadataException('配信枠の情報を取得できませんでした。');
      }
      if (snippet['title'] != broadcast.title ||
          (snippet['description'] ?? '') != broadcast.description ||
          (categoryId != null &&
              broadcast.categoryId != null &&
              currentCategoryId != broadcast.categoryId &&
              currentCategoryId != categoryId)) {
        throw const StreamMetadataException(
          '配信情報が別の画面で変更されました。一覧を再読み込みしてください。',
        );
      }

      final newCategoryId = categoryId ?? currentCategoryId;
      final updated = await _request(
        'PUT',
        Uri.https(_youtubeHost, '/youtube/v3/videos', {'part': 'snippet'}),
        token: token,
        json: {
          'id': broadcast.id,
          'snippet': {
            for (final property in [
              'tags',
              'defaultLanguage',
              'defaultAudioLanguage',
            ])
              property: ?snippet[property],
            'categoryId': newCategoryId,
            'title': cleanTitle,
            'description': description,
          },
        },
      );
      final saved = updated['snippet'];
      return (
        title: saved is Map && saved['title'] is String
            ? saved['title'] as String
            : cleanTitle,
        description: saved is Map && saved['description'] is String
            ? saved['description'] as String
            : description,
        categoryId: saved is Map && saved['categoryId'] is String
            ? saved['categoryId'] as String
            : newCategoryId,
      );
    });
  }

  Future<T> _withYouTube<T>(Future<T> Function(String) action) async {
    final token = _youtubeToken;
    if (token == null) {
      throw const StreamMetadataException('YouTube に接続してください。');
    }
    try {
      return await action(token);
    } on StreamMetadataException catch (error) {
      if (error.status == 401 && _youtubeToken == token) {
        disconnect(StreamingService.youtube);
      }
      rethrow;
    }
  }

  Future<TwitchDeviceCode> beginTwitchAuthorization(String clientId) async {
    final id = clientId.trim();
    if (!RegExp(r'^[a-zA-Z0-9]+$').hasMatch(id)) {
      throw const StreamMetadataException('Twitch のクライアント ID を入力してください。');
    }
    final data = await _request(
      'POST',
      Uri.https(_twitchIdentity, '/oauth2/device'),
      form: {'client_id': id, 'scopes': _twitchDeviceScopes},
    );
    final code = data['device_code'];
    final userCode = data['user_code'];
    final expires = data['expires_in'];
    final interval = data['interval'];
    final verificationUri = Uri.tryParse(
      data['verification_uri'] as String? ?? '',
    );
    if (code is! String ||
        userCode is! String ||
        expires is! int ||
        interval is! int ||
        verificationUri == null ||
        verificationUri.scheme != 'https' ||
        !{'www.twitch.tv', 'twitch.tv'}.contains(verificationUri.host) ||
        verificationUri.userInfo.isNotEmpty) {
      throw const StreamMetadataException('Twitch の認証情報を読み取れませんでした。');
    }
    return TwitchDeviceCode._(
      id,
      code,
      userCode: userCode,
      verificationUri: verificationUri,
      expiresAt: DateTime.now().add(Duration(seconds: expires)),
      interval: Duration(seconds: interval > 0 ? interval : 5),
    );
  }

  Future<TwitchChannel?> finishTwitchAuthorization(
    TwitchDeviceCode device,
  ) async {
    if (!DateTime.now().isBefore(device.expiresAt)) {
      throw const StreamMetadataException('認証コードの期限が切れました。新しいコードを取得してください。');
    }
    final wait = device._nextPoll.difference(DateTime.now());
    if (wait > Duration.zero) await Future<void>.delayed(wait);
    if (_closed) throw const StreamMetadataException('接続を終了しました。');
    device._nextPoll = DateTime.now().add(device._interval);
    final data = await _request(
      'POST',
      Uri.https(_twitchIdentity, '/oauth2/token'),
      form: {
        'client_id': device._clientId,
        'scopes': _twitchDeviceScopes,
        'device_code': device._deviceCode,
        'grant_type': _deviceGrant,
      },
      allowDevicePending: true,
    );
    final token = data['access_token'];
    if (token is String) return connectTwitch(token);
    if (data['message'] == 'slow_down' || data['error'] == 'slow_down') {
      device._interval += const Duration(seconds: 5);
      device._nextPoll = DateTime.now().add(device._interval);
    }
    return null;
  }

  Future<TwitchChannel> connectTwitch(String token) async {
    final account = await _validateTwitch(_accessToken(token));
    final channel = await _twitchChannel(account);
    if (!_closed) {
      _twitchValidation?.cancel();
      _twitch = account;
      _connectionChanges.add(StreamingService.twitch);
      _twitchValidation = Timer.periodic(const Duration(hours: 1), (_) async {
        try {
          await _validateTwitch(account.token);
        } on StreamMetadataException catch (error) {
          if (error.status == 401 && identical(_twitch, account)) {
            disconnect(StreamingService.twitch);
          }
        }
      });
    }
    return channel;
  }

  Future<_TwitchAccount> _validateTwitch(String token) async {
    final data = await _request(
      'GET',
      Uri.https(_twitchIdentity, '/oauth2/validate'),
      token: token,
      authorizationScheme: 'OAuth',
    );
    final id = data['user_id'];
    final clientId = data['client_id'];
    final login = data['login'];
    final scopes = data['scopes'];
    if (id is! String || clientId is! String || login is! String) {
      throw const StreamMetadataException('Twitch のユーザーアクセストークンを入力してください。');
    }
    return (
      token: token,
      clientId: clientId,
      id: id,
      login: login,
      scopes: scopes is List ? scopes.whereType<String>().toSet() : <String>{},
    );
  }

  Future<TwitchChannel> twitchChannel() => _withTwitch(_twitchChannel);

  Stream<ChatEvent> twitchChat() {
    final account = _twitch;
    if (account == null || !account.scopes.contains(_twitchChatScope)) {
      return Stream.error(
        const StreamMetadataException(
          'Twitch をコメント閲覧権限付きで接続し直してください。',
          reason: 'chatScopeRequired',
        ),
      );
    }
    return TwitchChatConnection(
      openSocket: _openTwitchSocket,
      subscribe: (session) => _withTwitch((current) async {
        if (!identical(current, account)) {
          throw const StreamMetadataException('Twitch の接続が切り替わりました。');
        }
        await Future.wait([
          for (final type in twitchChatEventTypes)
            _twitchRequest(
              account,
              'POST',
              Uri.https(_twitchApi, '/helix/eventsub/subscriptions'),
              json: {
                'type': type,
                'version': '1',
                'condition': {
                  'broadcaster_user_id': account.id,
                  'user_id': account.id,
                },
                'transport': {'method': 'websocket', 'session_id': session},
              },
            ),
        ]);
      }),
    ).stream;
  }

  Future<TwitchChannel> _twitchChannel(_TwitchAccount account) async {
    final data = await _twitchRequest(
      account,
      'GET',
      Uri.https(_twitchApi, '/helix/channels', {'broadcaster_id': account.id}),
    );
    final channel = _entries(data, 'data').firstOrNull;
    if (channel?['broadcaster_id'] != account.id) {
      throw const StreamMetadataException('Twitch のチャンネル情報を取得できませんでした。');
    }
    return (
      login: account.login,
      title: channel?['title'] as String? ?? '',
      category: switch (channel) {
        {'game_id': final String id, 'game_name': final String name}
            when id.isNotEmpty =>
          (id: id, name: name),
        _ => null,
      },
      canEditBroadcast: _canEditTwitchBroadcast(account),
    );
  }

  static bool _canEditTwitchBroadcast(_TwitchAccount account) =>
      account.scopes.contains(_twitchBroadcastScope) ||
      account.scopes.contains('user:edit:broadcast');

  Future<List<StreamCategory>> searchTwitchCategories(String query) =>
      _withTwitch((account) async {
        final keywords = query.trim();
        if (keywords.isEmpty) return [];
        final data = await _twitchRequest(
          account,
          'GET',
          Uri.https(_twitchApi, '/helix/search/categories', {
            'query': keywords,
            'first': '25',
          }),
        );
        return [
          for (final item in _entries(data, 'data'))
            if (item case {'id': final String id, 'name': final String name})
              (id: id, name: name),
        ];
      });

  Future<void> saveTwitch({String? title, String? categoryId}) => _withTwitch((
    account,
  ) async {
    if (!_canEditTwitchBroadcast(account)) {
      throw const StreamMetadataException('Twitch の配信情報を変更する権限がありません。');
    }
    if (title == null && categoryId == null) return;
    await _twitchRequest(
      account,
      'PATCH',
      Uri.https(_twitchApi, '/helix/channels', {'broadcaster_id': account.id}),
      json: {
        if (title != null) 'title': _title(title, max: 140),
        'game_id': ?categoryId,
      },
    );
  });

  Future<T> _withTwitch<T>(Future<T> Function(_TwitchAccount) action) async {
    final account = _twitch;
    if (account == null) {
      throw const StreamMetadataException('Twitch に接続してください。');
    }
    try {
      return await action(account);
    } on StreamMetadataException catch (error) {
      if (error.status == 401 && identical(_twitch, account)) {
        disconnect(StreamingService.twitch);
      }
      rethrow;
    }
  }

  Future<Map<String, dynamic>> _twitchRequest(
    _TwitchAccount account,
    String method,
    Uri uri, {
    Map<String, Object?>? json,
  }) => _request(
    method,
    uri,
    token: account.token,
    clientId: account.clientId,
    json: json,
  );

  static String _accessToken(String value) {
    final token = value.trim().replaceFirst(
      RegExp(r'^Bearer\s+', caseSensitive: false),
      '',
    );
    if (token.isEmpty || RegExp(r'\s').hasMatch(token)) {
      throw const StreamMetadataException('OAuth アクセストークンを入力してください。');
    }
    return token;
  }

  static String _title(String value, {required int max}) {
    final title = value.trim();
    if (title.isEmpty || title.runes.length > max) {
      throw StreamMetadataException('タイトルは 1〜$max 文字で入力してください。');
    }
    return title;
  }

  static List<Map<String, dynamic>> _entries(
    Map<String, dynamic> data,
    String key,
  ) {
    final items = data[key];
    return items is List
        ? items.whereType<Map<String, dynamic>>().toList()
        : [];
  }

  Future<Map<String, dynamic>> _request(
    String method,
    Uri uri, {
    String? token,
    String authorizationScheme = 'Bearer',
    String? clientId,
    Map<String, String>? form,
    Map<String, Object?>? json,
    bool allowDevicePending = false,
  }) async {
    final request = http.Request(method, uri)..followRedirects = false;
    if (token != null) {
      request.headers['Authorization'] = '$authorizationScheme $token';
    }
    if (clientId != null) request.headers['Client-Id'] = clientId;
    if (form != null) request.bodyFields = form;
    if (json != null) {
      request.headers['Content-Type'] = 'application/json; charset=utf-8';
      request.body = jsonEncode(json);
    }
    final response = await _send(request).timeout(
      _timeout,
      onTimeout: () =>
          throw const StreamMetadataException('配信サービスからの応答がタイムアウトしました。'),
    );
    final status = response.statusCode;
    if (status == 204) return {};
    if (status >= 200 && status < 300) return _decode(response);
    if (allowDevicePending && (status == 400 || status == 429)) {
      final data = _decode(response);
      final code = data['error'] ?? data['message'];
      if (code == 'authorization_pending' || code == 'slow_down') return data;
    }
    throw StreamMetadataException(
      switch (status) {
        400 => '配信サービスが入力内容を受け付けませんでした。',
        401 => '認証が切れました。最新のアクセストークンで接続し直してください。',
        403 => 'アクセス権限を確認してください。YouTube の場合はライブ配信の有効化も確認してください。',
        404 => '配信枠またはチャンネルが見つかりませんでした。',
        429 => 'リクエストが多すぎます。少し待ってから再試行してください。',
        _ => '配信サービスとの通信に失敗しました（HTTP $status）。',
      },
      status: status,
      reason: uri.host == _youtubeHost ? _youtubeErrorReason(response) : null,
    );
  }

  static String? _youtubeErrorReason(http.Response response) {
    try {
      final error = _decode(response)['error'];
      if (error is Map<String, dynamic>) {
        final reason = _entries(error, 'errors').firstOrNull?['reason'];
        if (reason is String) return reason;
      }
    } on StreamMetadataException {
      return null;
    }
    return null;
  }

  Future<http.Response> _send(http.Request request) async {
    try {
      return await http.Response.fromStream(await _client.send(request));
    } on http.ClientException {
      throw const StreamMetadataException('配信サービスに接続できませんでした。');
    }
  }

  static Map<String, dynamic> _decode(http.Response response) {
    final Object? data;
    try {
      data = jsonDecode(utf8.decode(response.bodyBytes));
    } on FormatException {
      throw const StreamMetadataException('配信サービスからの応答を読み取れませんでした。');
    }
    if (data is Map<String, dynamic>) return data;
    throw const StreamMetadataException('配信サービスからの応答を読み取れませんでした。');
  }
}
