import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

class ObsConnection {
  const ObsConnection(this.address, this.password);

  final Uri address;
  final String password;
  static const _timeout = Duration(seconds: 8);

  static String authentication(String password, String salt, String challenge) {
    String digest(String input) =>
        base64Encode(sha256.convert(utf8.encode(input)).bytes);
    return digest(digest(password + salt) + challenge);
  }

  Future<Map<String, dynamic>> request(
    String type, [
    Map<String, Object?>? data,
  ]) async {
    final client = HttpClient()..connectionTimeout = _timeout;
    late final WebSocket socket;
    try {
      socket = await WebSocket.connect(
        address.toString(),
        protocols: const ['obswebsocket.json'],
        customClient: client,
      ).timeout(_timeout);
    } catch (_) {
      client.close(force: true);
      rethrow;
    }
    final messages = StreamIterator<dynamic>(socket);
    try {
      if (socket.protocol != 'obswebsocket.json') {
        throw const FormatException('OBS WebSocket 5 の接続先を指定してください。');
      }
      final hello = await _next(messages);
      if (hello['op'] != 0) {
        throw const FormatException('OBS WebSocket 5 の応答を確認できませんでした。');
      }
      final credentials = hello['d']?['authentication'];
      socket.add(
        jsonEncode({
          'op': 1,
          'd': {
            'rpcVersion': 1,
            'eventSubscriptions': 0,
            if (credentials is Map)
              'authentication': authentication(
                password,
                credentials['salt'] as String,
                credentials['challenge'] as String,
              ),
          },
        }),
      );
      final identification = await _next(messages);
      if (identification['op'] != 2) {
        throw const FormatException('OBS WebSocket の認証に失敗しました。');
      }
      socket.add(
        jsonEncode({
          'op': 6,
          'd': {
            'requestType': type,
            'requestId': 'studio',
            'requestData': ?data,
          },
        }),
      );
      final response = await _next(messages);
      final body = response['d'];
      if (response['op'] != 7 ||
          body is! Map ||
          body['requestId'] != 'studio') {
        throw const FormatException('OBS からの応答を確認できませんでした。');
      }
      if (body['requestStatus']?['result'] != true) {
        final status = body['requestStatus'];
        throw FormatException(
          'OBS エラー ${status?['code'] ?? ''} ${status?['comment'] ?? ''}',
        );
      }
      final result = body['responseData'];
      return result is Map<String, dynamic> ? result : {};
    } finally {
      unawaited(socket.close());
      unawaited(messages.cancel());
      client.close(force: true);
    }
  }

  static Future<Map<String, dynamic>> _next(
    StreamIterator<dynamic> messages,
  ) async {
    if (!await messages.moveNext().timeout(_timeout)) {
      throw const FormatException('OBS との接続が切断されました。パスワードと接続先を確認してください。');
    }
    final message = messages.current;
    final value = message is String ? jsonDecode(message) : null;
    if (value is Map<String, dynamic>) return value;
    throw const FormatException('OBS の応答形式が不明です。');
  }
}
