import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:obs_flutter/main.dart';
import 'package:obs_flutter/src/models.dart';

void main() {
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
}
