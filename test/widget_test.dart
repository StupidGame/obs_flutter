import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:obs_flutter/main.dart';
import 'package:obs_flutter/src/models.dart';

void main() {
  testWidgets(
    'Android screen capture controls the floating studio through the platform',
    (tester) async {
      final calls = <MethodCall>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        const MethodChannel('obs_flutter/events'),
        (_) async => null,
      );
      messenger.setMockMethodCallHandler(studioChannel, (call) async {
        calls.add(call);
        return switch (call.method) {
          'load' => jsonEncode({
            'scenes': [const Scene('画面', CaptureSource.screen, '').toJson()],
            'packs': [],
          }),
          'activate' => 1,
          'showFloatingStudio' => true,
          _ => null,
        };
      });
      await tester.pumpWidget(const StudioApp());
      await tester.pumpAndSettle();
      expect(find.text('他のアプリの上に表示'), findsNothing);
      await tester.ensureVisible(find.text('キャプチャを開始'));
      await tester.tap(find.text('キャプチャを開始'));
      await tester.pumpAndSettle();
      final enable = find.text('他のアプリの上に表示');
      await tester.ensureVisible(enable);
      await tester.tap(enable);
      await tester.pumpAndSettle();
      expect(
        calls.where((call) => call.method == 'showFloatingStudio'),
        hasLength(1),
      );
      expect(find.text('重ねて表示を終了'), findsOneWidget);

      await messenger.handlePlatformMessage(
        'obs_flutter/events',
        const StandardMethodCodec().encodeSuccessEnvelope({
          'type': 'floatingStudioAction',
          'action': 'mute',
        }),
        (_) {},
      );
      await tester.pumpAndSettle();
      expect(
        calls.singleWhere((call) => call.method == 'mute').arguments,
        isTrue,
      );
      await tester.pump(const Duration(milliseconds: 120));
      expect(
        calls
            .lastWhere((call) => call.method == 'updateFloatingStudio')
            .arguments,
        containsPair('muted', true),
      );
      final close = find.text('重ねて表示を終了');
      await tester.ensureVisible(close);
      await tester.tap(close);
      await tester.pumpAndSettle();
      expect(
        calls.where((call) => call.method == 'hideFloatingStudio'),
        hasLength(1),
      );
    },
  );

  testWidgets('one-tap installation adds the bundled scenes to the studio', (
    tester,
  ) async {
    String? saved;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('obs_flutter/events'),
      (_) async => null,
    );
    messenger.setMockMethodCallHandler(studioChannel, (call) async {
      switch (call.method) {
        case 'load':
          return saved;
        case 'save':
          saved = call.arguments as String;
          return null;
        default:
          throw MissingPluginException(call.method);
      }
    });

    await tester.pumpWidget(const StudioApp());
    await tester.pumpAndSettle();
    await tester.tap(find.text('プラグイン'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('インストール'));
    await tester.pumpAndSettle();

    final data = jsonDecode(saved!) as Map<String, dynamic>;
    expect(data['packs'].single['id'], PluginPack.starter.id);
    expect(data['scenes'], hasLength(4));
    expect(find.text('インストール'), findsNothing);

    await tester.tap(find.text('スタジオ'));
    await tester.pumpAndSettle();
    expect(find.text('はじめに'), findsOneWidget);
  });

  testWidgets(
    'imported packs replace matching ids without duplicating scenes',
    (tester) async {
      String? saved;
      var file = PluginPack.starter;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        const MethodChannel('obs_flutter/events'),
        (_) async => null,
      );
      messenger.setMockMethodCallHandler(studioChannel, (call) async {
        switch (call.method) {
          case 'load':
            return saved;
          case 'save':
            saved = call.arguments as String;
            return null;
          case 'pickPlugin':
            return Uint8List.fromList(utf8.encode(jsonEncode(file.toJson())));
          default:
            throw MissingPluginException(call.method);
        }
      });

      await tester.pumpWidget(const StudioApp());
      await tester.pumpAndSettle();
      await tester.tap(find.text('プラグイン'));
      await tester.pumpAndSettle();
      final import = find.text('ファイルからインストール');
      await tester.tap(import);
      await tester.pumpAndSettle();
      file = PluginPack(file.id, file.name, '1.1.0', file.scenes);
      await tester.tap(import);
      await tester.pumpAndSettle();

      final data = jsonDecode(saved!) as Map<String, dynamic>;
      expect(data['packs'], hasLength(1));
      expect(data['packs'].single['version'], '1.1.0');
      expect(data['scenes'], hasLength(4));
    },
  );

  testWidgets(
    'Twitch preset starts publishing without persisting the stream key',
    (tester) async {
      String? saved;
      Map<Object?, Object?>? published;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        const MethodChannel('obs_flutter/events'),
        (_) async => null,
      );
      messenger.setMockMethodCallHandler(studioChannel, (call) async {
        switch (call.method) {
          case 'load':
            return null;
          case 'activate':
            return 1;
          case 'save':
            saved = call.arguments as String;
            return null;
          case 'startStream':
            published = call.arguments as Map<Object?, Object?>;
            return null;
          default:
            throw MissingPluginException(call.method);
        }
      });
      await tester.pumpWidget(const StudioApp());
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('配信開始'));
      await tester.tap(find.text('配信開始'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('YouTube Live'));
      await tester.tap(find.text('YouTube Live'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Twitch').last);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextFormField, 'ストリームキー'),
        'example-test-key',
      );
      await tester.tap(find.text('保存して配信'));
      await tester.pumpAndSettle();
      expect(published?['server'], StreamingService.twitch.server);
      expect(published?['key'], 'example-test-key');
      expect(saved, isNot(contains('example-test-key')));
      final showChat = find.byIcon(Icons.chat_bubble_outline);
      await tester.ensureVisible(showChat);
      await tester.pumpAndSettle();
      await tester.tap(showChat);
      await tester.pumpAndSettle();
      expect(find.text('Twitch のコメント'), findsOneWidget);
      final connect = find.text('アカウントに接続');
      await tester.ensureVisible(connect);
      await tester.tap(connect);
      await tester.pumpAndSettle();
      expect(find.text('Twitch クライアント ID'), findsOneWidget);
    },
  );

  testWidgets(
    'moving a scene changes the saved order and keeps the active scene',
    (tester) async {
      String? saved;
      final scene = Scene(
        'ニュース',
        CaptureSource.media,
        '',
        url: 'https://example.net/live.m3u8',
      );
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        const MethodChannel('obs_flutter/events'),
        (_) async => null,
      );
      messenger.setMockMethodCallHandler(studioChannel, (call) async {
        if (call.method == 'load') {
          return jsonEncode({
            'scenes': [
              const Scene('カメラ', CaptureSource.back, '').toJson(),
              scene.toJson(),
            ],
            'packs': [],
            'output': const OutputSettings().toJson(),
          });
        }
        if (call.method == 'save') {
          saved = call.arguments as String;
          return null;
        }
        throw MissingPluginException(call.method);
      });
      await tester.pumpWidget(const StudioApp());
      await tester.pumpAndSettle();
      final menu = find.byTooltip('シーンの操作').last;
      await tester.ensureVisible(menu);
      await tester.tap(menu);
      await tester.pumpAndSettle();
      await tester.tap(find.text('上に移動'));
      await tester.pumpAndSettle();
      final data = jsonDecode(saved!) as Map<String, dynamic>;
      expect(data['scenes'].first['url'], scene.url);
      expect(
        find.widgetWithText(ListTile, 'カメラ').evaluate().single.widget,
        isA<ListTile>().having((tile) => tile.selected, 'selected', true),
      );
    },
  );
}
