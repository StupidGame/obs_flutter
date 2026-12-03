import 'dart:async';
import 'dart:convert';
import 'dart:io';

sealed class ChatEvent {
  const ChatEvent();
}

class ChatMessage extends ChatEvent {
  const ChatMessage(this.id, this.authorId, this.author, this.text);

  final String id;
  final String authorId;
  final String author;
  final String text;
}

class ChatMessageRemoved extends ChatEvent {
  const ChatMessageRemoved(this.id);
  final String id;
}

class ChatCleared extends ChatEvent {
  const ChatCleared([this.authorId]);
  final String? authorId;
}

class ChatConnectionStatus extends ChatEvent {
  const ChatConnectionStatus(this.message);
  final String? message;
}

typedef YouTubeChatPage = ({
  List<ChatEvent> events,
  String? nextPage,
  Duration interval,
  bool offline,
});

ChatEvent? parseYouTubeChatEvent(Map<String, dynamic> item) {
  final snippet = item['snippet'];
  return switch (snippet) {
    {
      'type': 'messageDeletedEvent',
      'messageDeletedDetails': {'deletedMessageId': final String id},
    } =>
      ChatMessageRemoved(id),
    {
      'type': 'userBannedEvent',
      'userBannedDetails': {
        'bannedUserDetails': {'channelId': final String id},
      },
    } =>
      ChatCleared(id),
    {'type': 'tombstone'} when item['id'] is String => ChatMessageRemoved(
      item['id'] as String,
    ),
    {'hasDisplayContent': true, 'displayMessage': final String text}
        when item['id'] is String && text.trim().isNotEmpty =>
      switch (item['authorDetails']) {
        {
          'channelId': final String authorId,
          'displayName': final String name,
        } =>
          ChatMessage(item['id'] as String, authorId, name, text),
        _ => ChatMessage(item['id'] as String, '', '', text),
      },
    _ => null,
  };
}

const twitchChatEventTypes = [
  'channel.chat.message',
  'channel.chat.notification',
  'channel.chat.message_delete',
  'channel.chat.clear_user_messages',
  'channel.chat.clear',
];

typedef TwitchSocketOpener = Future<WebSocket> Function(Uri uri);

class TwitchChatConnection {
  TwitchChatConnection({required this.subscribe, this._openSocket});

  final Future<void> Function(String sessionId) subscribe;
  final TwitchSocketOpener? _openSocket;
  static final _endpoint = Uri.https('eventsub.wss.twitch.tv', '/ws', {
    'keepalive_timeout_seconds': '30',
  }).replace(scheme: 'wss');

  late final _events = StreamController<ChatEvent>(
    onListen: () => unawaited(_connect(_endpoint)),
    onCancel: _stop,
  );
  final _recentEvents = <String>{};
  late final _client = _openSocket == null
      ? (HttpClient()..connectionTimeout = const Duration(seconds: 10))
      : null;
  WebSocket? _socket;
  WebSocket? _previous;
  Timer? _watchdog;
  Timer? _retry;
  Duration _keepalive = const Duration(seconds: 30);
  int _retrySeconds = 2;
  bool _stopped = false;

  Stream<ChatEvent> get stream => _events.stream;

  Future<void> _connect(Uri uri) async {
    final pending = Future.sync(
      () =>
          _openSocket?.call(uri) ??
          WebSocket.connect(uri.toString(), customClient: _client),
    );
    try {
      final socket = await pending.timeout(const Duration(seconds: 12));
      if (_stopped) {
        unawaited(socket.close());
        return;
      }
      _socket = socket;
      _armWatchdog(socket);
      socket.listen(
        (frame) => _onFrame(socket, frame),
        onError: (Object _) => _lost(socket),
        onDone: () => _lost(socket),
      );
    } on TimeoutException {
      unawaited(
        pending.then<void>((socket) async {
          await socket.close();
        }, onError: (Object _) {}),
      );
      _reconnect();
    } catch (_) {
      _reconnect();
    }
  }

  void _onFrame(WebSocket socket, Object? frame) {
    if (_stopped ||
        (socket != _socket && socket != _previous) ||
        frame is! String) {
      return;
    }
    final Object? data;
    try {
      data = jsonDecode(frame);
    } on FormatException {
      return;
    }
    if (data is! Map || data['metadata'] is! Map || data['payload'] is! Map) {
      return;
    }
    final metadata = data['metadata'] as Map;
    final payload = data['payload'] as Map;
    if (socket == _socket) _armWatchdog(socket);
    switch (metadata['message_type']) {
      case 'session_welcome':
        if (socket != _socket) return;
        if (payload['session'] case {
          'id': final String sessionId,
          'keepalive_timeout_seconds': final int timeout,
        }) {
          _keepalive = Duration(seconds: timeout);
          _armWatchdog(socket);
          final previous = _previous;
          if (previous == null) {
            unawaited(_subscribe(socket, sessionId));
          } else {
            _previous = null;
            unawaited(previous.close());
            _events.add(const ChatConnectionStatus(null));
          }
        }
      case 'session_reconnect':
        if (socket != _socket || _previous != null) return;
        final session = payload['session'];
        final url = session is Map ? session['reconnect_url'] : null;
        final uri = url is String ? Uri.tryParse(url) : null;
        if (uri == null ||
            uri.scheme != 'wss' ||
            uri.host != _endpoint.host ||
            uri.userInfo.isNotEmpty ||
            (uri.hasPort && uri.port != 443) ||
            uri.path != '/ws') {
          _reconnect();
          return;
        }
        _watchdog?.cancel();
        _previous = socket;
        _socket = null;
        unawaited(_connect(uri));
      case 'notification':
        final id = metadata['message_id'];
        if (id is String) {
          if (!_recentEvents.add(id)) return;
          if (_recentEvents.length > 256) {
            _recentEvents.remove(_recentEvents.first);
          }
        }
        if (_parseTwitchEvent(metadata['subscription_type'], payload['event'])
            case final event?) {
          _events.add(event);
        }
      case 'revocation':
        _fail(StateError('Twitch のコメント接続が解除されました。'));
    }
  }

  Future<void> _subscribe(WebSocket socket, String sessionId) async {
    try {
      await subscribe(sessionId);
      if (socket == _socket && !_stopped) {
        _retrySeconds = 2;
        _events.add(const ChatConnectionStatus(null));
      }
    } catch (error, stack) {
      if (socket == _socket && !_stopped) _fail(error, stack);
    }
  }

  void _armWatchdog(WebSocket socket) {
    _watchdog?.cancel();
    _watchdog = Timer(
      _keepalive + const Duration(seconds: 2),
      () => _lost(socket),
    );
  }

  void _lost(WebSocket socket) {
    if (!_stopped && socket == _socket) _reconnect();
  }

  void _reconnect() {
    if (_stopped || _retry?.isActive == true) return;
    _closeSockets();
    _events.add(const ChatConnectionStatus('Twitch に再接続しています…'));
    _retry = Timer(Duration(seconds: _retrySeconds), () {
      _retry = null;
      unawaited(_connect(_endpoint));
    });
    _retrySeconds = (_retrySeconds * 2).clamp(2, 30);
  }

  void _fail(Object error, [StackTrace? stack]) {
    _events.addError(error, stack);
    _stop();
    unawaited(_events.close());
  }

  void _closeSockets() {
    _watchdog?.cancel();
    final sockets = [_socket, _previous];
    _socket = _previous = null;
    for (final socket in sockets.nonNulls) {
      unawaited(socket.close());
    }
  }

  void _stop() {
    if (_stopped) return;
    _stopped = true;
    _retry?.cancel();
    _closeSockets();
    _client?.close(force: true);
  }
}

ChatEvent? _parseTwitchEvent(Object? type, Object? event) => switch ((
  type,
  event,
)) {
  (
    'channel.chat.message',
    {
      'message_id': final String id,
      'chatter_user_id': final String authorId,
      'chatter_user_name': final String name,
      'message': {'text': final String text},
    },
  )
      when text.trim().isNotEmpty =>
    ChatMessage(id, authorId, name, text),
  (
    'channel.chat.notification',
    {'message_id': final String id, 'system_message': final String notice},
  )
      when notice.isNotEmpty =>
    ChatMessage(id, '', '', notice),
  ('channel.chat.message_delete', {'message_id': final String id}) =>
    ChatMessageRemoved(id),
  ('channel.chat.clear_user_messages', {'target_user_id': final String id}) =>
    ChatCleared(id),
  ('channel.chat.clear', _) => const ChatCleared(),
  _ => null,
};
