import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'models.dart';
import 'stream_chat.dart';
import 'stream_metadata.dart';

class StreamChatFeed extends ChangeNotifier {
  StreamChatFeed(this._api) {
    _connections = _api.connectionChanges.listen((service) {
      if (service == _service) restart();
    });
  }

  static const _waitForLive = Duration(seconds: 15);
  final StreamMetadataApi _api;
  final _messages = <String, ChatMessage>{};
  late final StreamSubscription<StreamingService> _connections;
  StreamSubscription<ChatEvent>? _twitch;
  Timer? _poll;
  int _generation = 0;
  List<YouTubeBroadcast> _broadcasts = [];
  YouTubeBroadcast? _broadcast;
  String? _page;
  String? _status;
  bool _reauthorize = false;
  bool _retry = false;
  StreamingService? _service;

  bool get _connected => _service != null && _api.connected(_service!);
  bool get needsAccount => !_connected || _reauthorize;
  Iterable<ChatMessage> get messages => _messages.values.toList().reversed;
  String? get status =>
      _status ?? (_messages.isEmpty && !needsAccount ? 'コメントを待っています…' : null);

  void watch(StreamingService? service) {
    if (_service == service) return;
    _service = service;
    restart();
  }

  @override
  void dispose() {
    _stop();
    unawaited(_connections.cancel());
    super.dispose();
  }

  void _stop() {
    _generation++;
    _poll?.cancel();
    final twitch = _twitch;
    if (twitch != null) unawaited(twitch.cancel());
    _twitch = null;
  }

  void restart() {
    _stop();
    _messages.clear();
    _page = null;
    _broadcasts = [];
    _broadcast = null;
    _status = _connected ? 'コメントに接続しています…' : null;
    _reauthorize = _retry = false;
    notifyListeners();
    if (!_connected) return;
    if (_service == StreamingService.twitch) {
      final generation = _generation;
      _twitch = _api.twitchChat().listen(
        (event) {
          if (!_isCurrent(generation)) return;
          _apply(event);
          notifyListeners();
        },
        onError: (Object error) {
          if (_isCurrent(generation)) _showError(error);
        },
      );
    } else {
      unawaited(_pollYouTube(_generation));
    }
  }

  bool _isCurrent(int generation) => generation == _generation;

  void _selectBroadcast(YouTubeBroadcast broadcast) {
    _stop();
    _broadcast = broadcast;
    _messages.clear();
    _page = null;
    _retry = false;
    _status = 'コメントに接続しています…';
    notifyListeners();
    unawaited(_pollYouTube(_generation));
  }

  void _pollAgain(int generation, Duration interval) {
    _poll = Timer(interval, () => unawaited(_pollYouTube(generation)));
  }

  Future<void> _pollYouTube(int generation) async {
    if (!_isCurrent(generation) || !_connected) return;
    try {
      var broadcast = _broadcast;
      if (broadcast == null) {
        final choices = await _api.youtubeLiveChats();
        if (!_isCurrent(generation)) return;
        broadcast = choices.length == 1 ? choices.single : null;
        _broadcasts = choices;
        _broadcast = broadcast;
        _status = switch (choices.length) {
          0 => 'YouTube のライブチャット開始を待っています…',
          1 => 'コメントに接続しています…',
          _ => 'スタジオでコメントを表示する配信枠を選択',
        };
        notifyListeners();
        if (broadcast == null) {
          _pollAgain(generation, _waitForLive);
          return;
        }
      }
      final batch = await _api.youtubeChatMessages(
        broadcast.liveChatId!,
        page: _page,
      );
      if (!_isCurrent(generation)) return;
      if (batch.offline) {
        _waitForNextBroadcast(generation);
        return;
      }
      _page = batch.nextPage;
      _status = null;
      for (final event in batch.events) {
        _apply(event);
      }
      notifyListeners();
      _pollAgain(generation, batch.interval);
    } catch (error) {
      if (!_isCurrent(generation)) return;
      if (error is StreamMetadataException) {
        if (const {
          'liveChatEnded',
          'liveChatNotFound',
          'liveChatDisabled',
        }.contains(error.reason)) {
          _waitForNextBroadcast(generation);
          return;
        }
        if (error.reason == 'rateLimitExceeded' ||
            error.status == 429 ||
            (error.status ?? 503) >= 500) {
          _status = 'YouTube に再接続しています…';
          notifyListeners();
          _pollAgain(generation, _waitForLive);
          return;
        }
      }
      _showError(error);
    }
  }

  void _waitForNextBroadcast(int generation) {
    _broadcast = null;
    _broadcasts = [];
    _page = null;
    _messages.clear();
    _status = 'YouTube のライブチャット開始を待っています…';
    notifyListeners();
    _pollAgain(generation, _waitForLive);
  }

  void _showError(Object error) {
    _status = switch (error) {
      StreamMetadataException(:final message) => message,
      StateError(:final message) => message,
      _ => 'コメントを取得できませんでした。',
    };
    _reauthorize =
        error is StreamMetadataException && error.reason == 'chatScopeRequired';
    _retry = !_reauthorize;
    notifyListeners();
  }

  void _apply(ChatEvent event) {
    switch (event) {
      case ChatMessage():
        _messages[event.id] = event;
        if (_messages.length > 50) _messages.remove(_messages.keys.first);
      case ChatMessageRemoved():
        _messages.remove(event.id);
      case ChatCleared():
        if (event.authorId case final authorId?) {
          _messages.removeWhere((_, message) => message.authorId == authorId);
        } else {
          _messages.clear();
        }
      case ChatConnectionStatus():
        _status = event.message;
    }
  }

  void _prepareAuthorization() {
    final service = _service;
    if (_reauthorize && service != null) {
      _api.disconnect(service);
    }
  }
}

class StreamChatOverlay extends StatelessWidget {
  const StreamChatOverlay({
    super.key,
    required this.feed,
    required this.service,
    required this.onConnect,
  });

  final StreamChatFeed feed;
  final StreamingService service;
  final VoidCallback onConnect;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: feed,
    builder: (context, _) => _panel(context),
  );

  Widget _panel(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) => Align(
      alignment: Alignment.bottomRight,
      child: Container(
        margin: const EdgeInsets.all(8),
        width: math.min(constraints.maxWidth * 0.82, 380),
        height: math.min(constraints.maxHeight * 0.84, 235),
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: const Color(0xe5192428),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Material(
          color: Colors.transparent,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.chat_bubble_outline, size: 15),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        feed._broadcast?.title ?? '${service.label} のコメント',
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.labelMedium,
                      ),
                    ),
                    if (feed._broadcasts.length > 1)
                      PopupMenuButton<YouTubeBroadcast>(
                        tooltip: '配信枠を選択',
                        onSelected: feed._selectBroadcast,
                        iconSize: 17,
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(
                          minWidth: 160,
                          maxWidth: 280,
                        ),
                        itemBuilder: (_) => [
                          for (final broadcast in feed._broadcasts)
                            PopupMenuItem(
                              value: broadcast,
                              child: Text(
                                broadcast.title,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                        ],
                      ),
                  ],
                ),
                Expanded(child: _body(context)),
              ],
            ),
          ),
        ),
      ),
    ),
  );

  Widget _body(BuildContext context) {
    final canConnect = feed.needsAccount;
    final status = feed.status;
    return ListView(
      reverse: !canConnect && !feed._retry && status == null,
      padding: const EdgeInsets.symmetric(vertical: 4),
      children: [
        if (status != null)
          Text(status, style: Theme.of(context).textTheme.bodySmall),
        if (canConnect || feed._retry)
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              onPressed: canConnect ? _connect : feed.restart,
              child: Text(canConnect ? 'アカウントに接続' : '再試行'),
            ),
          ),
        for (final message in feed.messages)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: Text.rich(
              TextSpan(
                children: [
                  if (message.author.isNotEmpty)
                    TextSpan(
                      text: '${message.author}  ',
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                  TextSpan(text: message.text),
                ],
              ),
              style: Theme.of(context).textTheme.bodySmall,
              maxLines: 5,
              overflow: TextOverflow.ellipsis,
            ),
          ),
      ],
    );
  }

  void _connect() {
    feed._prepareAuthorization();
    onConnect();
  }
}
