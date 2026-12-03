import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:obs_flutter/src/models.dart';
import 'package:obs_flutter/src/stream_info_page.dart';
import 'package:obs_flutter/src/stream_metadata.dart';

http.Response _json(Object body, [int status = 200]) => http.Response(
  jsonEncode(body),
  status,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

const _upcoming = {
  'id': 'scheduled',
  'snippet': {
    'title': '予約済み',
    'description': '旧説明文',
    'channelId': 'my-channel',
    'categoryId': '20',
  },
  'status': {'lifeCycleStatus': 'ready'},
};

void main() {
  test('YouTube edits the selected broadcast and preserves its writable snippet fields', () async {
    final calls = <http.Request>[];
    final api = StreamMetadataApi(
      client: MockClient((request) async {
        calls.add(request);
        if (request.url.path.endsWith('/liveBroadcasts')) {
          return _json({
            'nextPageToken': 'next',
            'items': [
              _upcoming,
              {
                'id': 'ended',
                'snippet': {'title': '終了済み'},
                'status': {'lifeCycleStatus': 'complete'},
              },
            ],
          });
        }
        if (request.method == 'GET') {
          return _json({
            'items': [
              {
                'id': 'scheduled',
                'snippet': {
                  ..._upcoming['snippet']! as Map<String, String>,
                  'categoryId': '20',
                  'tags': ['配信'],
                  'defaultLanguage': 'ja',
                  'defaultAudioLanguage': 'ja',
                  'thumbnails': {},
                },
              },
            ],
          });
        }
        return _json({
          'snippet': {'title': '新タイトル', 'description': ''},
        });
      }),
    );
    addTearDown(api.close);

    final page = await api.connectYouTube('test-youtube-user-token');
    expect(page.nextPage, 'next');
    expect(page.broadcasts.map((item) => item.id), ['scheduled']);
    await api.youtubeBroadcasts(page: page.nextPage);
    final saved = await api.saveYouTube(
      page.broadcasts.single,
      title: '新タイトル',
      description: '',
    );
    expect(saved, (title: '新タイトル', description: '', categoryId: '20'));
    expect(calls.first.url.queryParameters['mine'], 'true');
    expect(calls[1].url.queryParameters['pageToken'], 'next');
    expect(calls[2].url.queryParameters['id'], 'scheduled');
    expect(calls.last.method, 'PUT');
    expect(calls.last.url.queryParameters, {'part': 'snippet'});
    expect(jsonDecode(calls.last.body), {
      'id': 'scheduled',
      'snippet': {
        'categoryId': '20',
        'tags': ['配信'],
        'defaultLanguage': 'ja',
        'defaultAudioLanguage': 'ja',
        'title': '新タイトル',
        'description': '',
      },
    });
    for (final call in calls) {
      expect(call.url.host, 'www.googleapis.com');
      expect(call.headers['authorization'], 'Bearer test-youtube-user-token');
      expect(call.followRedirects, isFalse);
    }
  });

  test(
    'YouTube avoids overwriting changes made after the form was loaded',
    () async {
      final methods = <String>[];
      final api = StreamMetadataApi(
        client: MockClient((request) async {
          methods.add(request.method);
          if (request.url.path.endsWith('/liveBroadcasts')) {
            return _json({
              'items': [_upcoming],
            });
          }
          return _json({
            'items': [
              {
                'id': 'scheduled',
                'snippet': {
                  'channelId': 'my-channel',
                  'categoryId': '20',
                  'title': '他の端末の変更',
                  'description': '旧説明文',
                },
              },
            ],
          });
        }),
      );
      addTearDown(api.close);
      final page = await api.connectYouTube('test-token');
      await expectLater(
        api.saveYouTube(page.broadcasts.single, title: '変更', description: ''),
        throwsA(
          isA<StreamMetadataException>().having(
            (error) => error.message,
            'message',
            contains('別の画面'),
          ),
        ),
      );
      expect(methods, ['GET', 'GET']);
    },
  );

  test('Twitch updates only the title on the authorized channel', () async {
    final calls = <http.Request>[];
    final api = StreamMetadataApi(
      client: MockClient((request) async {
        calls.add(request);
        if (request.url.path == '/oauth2/validate') {
          return _json({
            'user_id': '12',
            'client_id': 'client123',
            'login': 'broadcaster',
            'scopes': ['channel:manage:broadcast'],
          });
        }
        if (request.method == 'PATCH') return http.Response('', 204);
        return _json({
          'data': [
            {'broadcaster_id': '12', 'title': '旧タイトル'},
          ],
        });
      }),
    );
    addTearDown(api.close);

    final channel = await api.connectTwitch('twitch-user-token');
    expect(channel.login, 'broadcaster');
    expect(channel.canEditBroadcast, isTrue);
    await api.saveTwitch(title: '新タイトル');
    expect(calls.map((request) => request.url.path), [
      '/oauth2/validate',
      '/helix/channels',
      '/helix/channels',
    ]);
    expect(calls.first.headers['authorization'], 'OAuth twitch-user-token');
    final title = calls.last;
    expect(title.method, 'PATCH');
    expect(title.url.queryParameters, {'broadcaster_id': '12'});
    expect(jsonDecode(title.body), {'title': '新タイトル'});
    for (final request in calls.skip(1)) {
      expect(request.headers['client-id'], 'client123');
      expect(request.headers['authorization'], 'Bearer twitch-user-token');
    }
  });

  test(
    'Twitch device authorization waits for grant and validates the user token',
    () async {
      final calls = <http.Request>[];
      int exchanges = 0;
      final api = StreamMetadataApi(
        client: MockClient((request) async {
          calls.add(request);
          return switch (request.url.path) {
            '/oauth2/device' => _json({
              'device_code': 'test-device',
              'user_code': 'ABCD1234',
              'verification_uri':
                  'https://www.twitch.tv/activate?device-code=ABCD1234',
              'expires_in': 600,
              'interval': 1,
            }),
            '/oauth2/token' =>
              ++exchanges == 1
                  ? _json({'message': 'authorization_pending'}, 400)
                  : _json({'access_token': 'authorized-token'}),
            '/oauth2/validate' => _json({
              'user_id': '12',
              'client_id': 'app123',
              'login': 'broadcaster',
              'scopes': ['channel:manage:broadcast'],
            }),
            '/helix/channels' => _json({
              'data': [
                {'broadcaster_id': '12', 'title': '配信'},
              ],
            }),
            _ => _json({
              'data': [
                {'id': '12', 'description': '紹介'},
              ],
            }),
          };
        }),
      );
      addTearDown(api.close);

      final code = await api.beginTwitchAuthorization('app123');
      expect(code.userCode, 'ABCD1234');
      expect(await api.finishTwitchAuthorization(code), isNull);
      final channel = await api.finishTwitchAuthorization(code);
      expect(channel?.canEditBroadcast, isTrue);
      expect(api.connected(StreamingService.twitch), isTrue);
      expect(calls.first.bodyFields, {
        'client_id': 'app123',
        'scopes': 'channel:manage:broadcast user:read:chat',
      });
      expect(calls[1].bodyFields['device_code'], 'test-device');
      expect(
        calls[1].bodyFields['grant_type'],
        'urn:ietf:params:oauth:grant-type:device_code',
      );
      expect(
        calls[1].bodyFields['scopes'],
        'channel:manage:broadcast user:read:chat',
      );
      expect(
        calls.every((request) => request.url.path != '/helix/users'),
        isTrue,
      );
    },
  );

  testWidgets(
    'Twitch searches and saves the selected category without changing the title',
    (tester) async {
      final updates = <Object?>[];
      final api = StreamMetadataApi(
        client: MockClient((request) async {
          if (request.url.path == '/oauth2/validate') {
            return _json({
              'user_id': '12',
              'client_id': 'client123',
              'login': 'broadcaster',
              'scopes': ['channel:manage:broadcast'],
            });
          }
          if (request.url.path == '/helix/search/categories') {
            expect(request.url.queryParameters['query'], '雑談');
            expect(request.headers['client-id'], 'client123');
            expect(request.headers['authorization'], 'Bearer test-token');
            return _json({
              'data': [
                {'id': '509658', 'name': 'Just Chatting'},
              ],
            });
          }
          if (request.method == 'PATCH') {
            expect(request.url.queryParameters['broadcaster_id'], '12');
            updates.add(jsonDecode(request.body));
            return http.Response('', 204);
          }
          return _json({
            'data': [
              {
                'broadcaster_id': '12',
                'title': '現在のタイトル',
                'game_id': '123',
                'game_name': '現在のゲーム',
              },
            ],
          });
        }),
      );
      try {
        await api.connectTwitch('test-token');
        await tester.pumpWidget(
          MaterialApp(
            home: StreamInfoPage(
              initialService: StreamingService.twitch,
              api: api,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.widgetWithText(TextField, '配信タイトル'), findsOneWidget);
        expect(find.byType(TextField), findsOneWidget);
        expect(find.text('配信の説明文'), findsNothing);
        expect(find.text('現在のゲーム'), findsOneWidget);

        await tester.tap(find.text('カテゴリ'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.widgetWithText(TextField, 'カテゴリ名で検索'),
          '雑談',
        );
        await tester.tap(find.byTooltip('検索'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Just Chatting'));
        await tester.pumpAndSettle();
        expect(updates, isEmpty);
        await tester.tap(find.text('Twitch の配信情報を保存'));
        await tester.pumpAndSettle();
        expect(updates, [
          {'game_id': '509658'},
        ]);
        expect(find.text('Just Chatting'), findsOneWidget);
      } finally {
        api.close();
      }
    },
  );

  testWidgets(
    'YouTube lists assignable categories and saves the selection on the chosen broadcast',
    (tester) async {
      final updates = <Object?>[];
      final api = StreamMetadataApi(
        client: MockClient((request) async {
          switch (request.url.path) {
            case '/youtube/v3/liveBroadcasts':
              expect(
                request.url.queryParameters['fields'],
                contains('categoryId'),
              );
              return _json({
                'items': [_upcoming],
              });
            case '/youtube/v3/videoCategories':
              return _json({
                'items': [
                  {
                    'id': '20',
                    'snippet': {'title': 'ゲーム', 'assignable': true},
                  },
                  {
                    'id': '22',
                    'snippet': {'title': 'ブログ', 'assignable': true},
                  },
                  {
                    'id': '42',
                    'snippet': {'title': '選択不可', 'assignable': false},
                  },
                ],
              });
            case '/youtube/v3/videos' when request.method == 'GET':
              expect(request.url.queryParameters['id'], 'scheduled');
              return _json({
                'items': [_upcoming],
              });
            case '/youtube/v3/videos':
              final body = jsonDecode(request.body) as Map<String, dynamic>;
              updates.add(body);
              return _json(body);
            default:
              throw StateError('Unexpected request: ${request.url}');
          }
        }),
      );
      addTearDown(api.close);
      await api.connectYouTube('test-token');
      await tester.pumpWidget(
        MaterialApp(
          home: StreamInfoPage(
            initialService: StreamingService.youtube,
            api: api,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('ゲーム'), findsOneWidget);
      await tester.tap(find.text('カテゴリ'));
      await tester.pumpAndSettle();
      expect(find.text('選択不可'), findsNothing);
      await tester.tap(find.text('ブログ'));
      await tester.pumpAndSettle();
      expect(updates, isEmpty);
      await tester.ensureVisible(find.text('YouTube の配信情報を保存'));
      await tester.tap(find.text('YouTube の配信情報を保存'));
      await tester.pumpAndSettle();
      expect(updates, [
        {
          'id': 'scheduled',
          'snippet': {
            'title': '予約済み',
            'description': '旧説明文',
            'categoryId': '22',
          },
        },
      ]);
      expect(find.text('ブログ'), findsOneWidget);
    },
  );
}
