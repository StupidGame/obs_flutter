import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:obs_flutter/src/models.dart';
import 'package:obs_flutter/src/stream_chat.dart';
import 'package:obs_flutter/src/stream_chat_overlay.dart';
import 'package:obs_flutter/src/stream_metadata.dart';

http.Response _json(Object data, [int status = 200]) => http.Response(
  jsonEncode(data),
  status,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

void main() {
  test('Twitch subscribes to the authorized channel and resumes an EventSub session', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final sockets = StreamController<WebSocket>();
    final disconnected = <WebSocket, Future<void>>{};
    server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      final closed = Completer<void>();
      socket.listen((_) {}, onDone: closed.complete);
      disconnected[socket] = closed.future;
      sockets.add(socket);
    });
    final serverSockets = StreamIterator(sockets.stream);
    addTearDown(() async {
      await serverSockets.cancel();
      await sockets.close();
    });

    final subscriptions = <Map<String, dynamic>>[];
    final websocketUrls = <Uri>[];
    final api = StreamMetadataApi(
      openTwitchSocket: (uri) {
        websocketUrls.add(uri);
        return WebSocket.connect('ws://127.0.0.1:${server.port}/ws');
      },
      client: MockClient((request) async {
        switch (request.url.path) {
          case '/oauth2/validate':
            return _json({
              'user_id': '42',
              'client_id': 'app',
              'login': 'streamer',
              'scopes': ['channel:manage:broadcast', 'user:read:chat'],
            });
          case '/helix/channels':
            return _json({
              'data': [
                {'broadcaster_id': '42'},
              ],
            });
          case '/helix/eventsub/subscriptions':
            expect(request.headers['authorization'], 'Bearer twitch-token');
            expect(request.headers['client-id'], 'app');
            subscriptions.add(jsonDecode(request.body) as Map<String, dynamic>);
            return _json({}, 202);
          default:
            throw StateError('Unexpected request: ${request.url}');
        }
      }),
    );
    addTearDown(api.close);
    await api.connectTwitch('twitch-token');
    final events = StreamIterator(api.twitchChat());
    addTearDown(events.cancel);

    void send(
      WebSocket socket,
      String type,
      Map<String, Object> payload, {
      String? eventType,
      String? eventId,
    }) => socket.add(
      jsonEncode({
        'metadata': {
          'message_type': type,
          'subscription_type': eventType,
          'message_id': eventId,
        },
        'payload': payload,
      }),
    );

    final firstEvent = events.moveNext();
    expect(await serverSockets.moveNext(), isTrue);
    final first = serverSockets.current;
    send(first, 'session_welcome', {
      'session': {'id': 'initial', 'keepalive_timeout_seconds': 30},
    });
    expect(await firstEvent, isTrue);
    expect((events.current as ChatConnectionStatus).message, isNull);
    expect(
      subscriptions.map((request) => request['type']),
      unorderedEquals(twitchChatEventTypes),
    );
    for (final request in subscriptions) {
      expect(request['transport'], {
        'method': 'websocket',
        'session_id': 'initial',
      });
      expect(request['condition'], {
        'broadcaster_user_id': '42',
        'user_id': '42',
      });
    }

    void sendMessage(WebSocket socket) => send(
      socket,
      'notification',
      {
        'event': {
          'message_id': 'message-1',
          'chatter_user_id': 'viewer',
          'chatter_user_name': '視聴者',
          'message': {'text': 'こんにちは'},
        },
      },
      eventType: 'channel.chat.message',
      eventId: 'notification-1',
    );

    sendMessage(first);
    expect(await events.moveNext(), isTrue);
    expect((events.current as ChatMessage).text, 'こんにちは');

    send(first, 'session_reconnect', {
      'session': {
        'reconnect_url':
            'wss://eventsub.wss.twitch.tv/ws?session_token=example',
      },
    });
    expect(await serverSockets.moveNext(), isTrue);
    final second = serverSockets.current;
    send(second, 'session_welcome', {
      'session': {'id': 'resumed', 'keepalive_timeout_seconds': 30},
    });
    expect(await events.moveNext(), isTrue);
    expect(events.current, isA<ChatConnectionStatus>());
    expect(websocketUrls.last.queryParameters['session_token'], 'example');
    expect(subscriptions, hasLength(twitchChatEventTypes.length));

    sendMessage(second);
    send(
      second,
      'notification',
      {
        'event': {'message_id': 'message-1'},
      },
      eventType: 'channel.chat.message_delete',
      eventId: 'notification-2',
    );
    expect(await events.moveNext(), isTrue);
    expect((events.current as ChatMessageRemoved).id, 'message-1');
    await events.cancel();
    await disconnected[second]!.timeout(const Duration(seconds: 2));
  });

  testWidgets(
    'YouTube overlay follows the live chat cursor and removes deleted messages',
    (tester) async {
      final polls = <String?>[];
      final api = StreamMetadataApi(
        client: MockClient((request) async {
          expectSync(request.headers['authorization'], 'Bearer youtube-token');
          if (request.url.path.endsWith('/liveBroadcasts')) {
            final params = request.url.queryParameters;
            if (params['mine'] == 'true') return _json({'items': []});
            expectSync(params['broadcastStatus'], 'active');
            expectSync(params['mine'], isNull);
            return _json({
              'items': [
                {
                  'id': 'broadcast',
                  'snippet': {'title': 'テスト配信', 'liveChatId': 'live-chat'},
                  'status': {'lifeCycleStatus': 'live'},
                },
              ],
            });
          }
          expectSync(request.url.path, '/youtube/v3/liveChat/messages');
          expectSync(request.url.queryParameters['liveChatId'], 'live-chat');
          polls.add(request.url.queryParameters['pageToken']);
          return _json({
            'pollingIntervalMillis': 6000,
            'nextPageToken': 'next-page',
            'items': polls.length == 1
                ? [
                    {
                      'id': 'message',
                      'authorDetails': {
                        'channelId': 'viewer',
                        'displayName': '視聴者',
                      },
                      'snippet': {
                        'hasDisplayContent': true,
                        'displayMessage': 'こんばんは',
                      },
                    },
                  ]
                : [
                    {
                      'id': 'deletion',
                      'snippet': {
                        'type': 'messageDeletedEvent',
                        'messageDeletedDetails': {
                          'deletedMessageId': 'message',
                        },
                      },
                    },
                  ],
          });
        }),
      );
      addTearDown(api.close);
      await api.connectYouTube('youtube-token');
      final feed = StreamChatFeed(api);
      addTearDown(feed.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StreamChatOverlay(
              feed: feed,
              service: StreamingService.youtube,
              onConnect: () {},
            ),
          ),
        ),
      );
      feed.watch(StreamingService.youtube);
      await tester.pumpAndSettle();
      expect(find.text('テスト配信'), findsOneWidget);
      expect(find.text('視聴者  こんばんは'), findsOneWidget);
      expect(polls, [null]);
      await tester.pump(const Duration(seconds: 5));
      expect(polls, [null]);
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(polls, [null, 'next-page']);
      expect(find.text('視聴者  こんばんは'), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 6));
      expect(polls, [null, 'next-page', 'next-page']);
      feed.watch(null);
      await tester.pump(const Duration(seconds: 10));
      expect(polls, hasLength(3));
    },
  );
}
