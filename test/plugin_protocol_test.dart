import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:obs_flutter/src/models.dart';
import 'package:obs_flutter/src/obs_connection.dart';

void main() {
  test('sample pack contains valid sources and overlays', () {
    final pack = PluginPack.parse(
      File('examples/studio-scenes.obsplugin').readAsStringSync(),
    );
    expect(pack.scenes.map((scene) => scene.source), [
      CaptureSource.front,
      CaptureSource.screen,
    ]);
    expect(pack.scenes.first.overlay, isNotEmpty);
    expect(
      () => PluginPack.fromJson({...pack.toJson(), 'schemaVersion': 2}),
      throwsFormatException,
    );
    expect(
      () => PluginPack.fromJson({
        ...pack.toJson(),
        'scenes': [
          {'name': 'bad', 'source': 'shell', 'overlay': ''},
        ],
      }),
      throwsFormatException,
    );
  });

  test('OBS WebSocket authenticates and dispatches a vendor request', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async => server.close(force: true));
    final received = <Map<String, dynamic>>[];
    final done = Completer<void>();
    server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(
        request,
        protocolSelector: (protocols) => protocols.contains('obswebsocket.json')
            ? 'obswebsocket.json'
            : null,
      );
      socket.add(
        jsonEncode({
          'op': 0,
          'd': {
            'rpcVersion': 1,
            'authentication': {'salt': 'salt', 'challenge': 'challenge'},
          },
        }),
      );
      socket.listen((message) {
        final packet = jsonDecode(message as String) as Map<String, dynamic>;
        received.add(packet);
        if (packet['op'] == 1) {
          socket.add('{"op":2,"d":{"negotiatedRpcVersion":1}}');
        } else {
          socket.add(
            jsonEncode({
              'op': 7,
              'd': {
                'requestId': packet['d']['requestId'],
                'requestStatus': {'result': true, 'code': 100},
                'responseData': {
                  'responseData': {'enabled': true},
                },
              },
            }),
          );
          done.complete();
        }
      });
    });
    final obs = ObsConnection(
      Uri.parse('ws://127.0.0.1:${server.port}'),
      'password',
    );
    final reply = await obs.request('CallVendorRequest', {
      'vendorName': 'example',
      'requestType': 'Test',
      'requestData': {'enabled': true},
    });
    await done.future;
    expect(
      received.first['d']['authentication'],
      'zTM5ki6L2vVvBQiTG9ckH1Lh64AbnCf6XZ226UmnkIA=',
    );
    expect(received.last['d']['requestType'], 'CallVendorRequest');
    expect(received.last['d']['requestData']['vendorName'], 'example');
    expect(reply['responseData'], {'enabled': true});
  });
}
