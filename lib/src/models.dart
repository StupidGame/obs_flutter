import 'dart:convert';

import 'package:flutter/widgets.dart' show StringCharacters;

enum CaptureSource {
  back('背面カメラ'),
  front('前面カメラ'),
  screen('画面キャプチャ'),
  media('メディア URL');

  const CaptureSource(this.label);
  final String label;
}

class Scene {
  const Scene(this.name, this.source, this.overlay, {this.url});
  final String name;
  final CaptureSource source;
  final String overlay;
  final String? url;

  static String? mediaUrlError(String value) {
    final url = Uri.tryParse(value);
    if (url == null ||
        !{'http', 'https'}.contains(url.scheme) ||
        url.host.isEmpty ||
        url.userInfo.isNotEmpty ||
        value.contains(RegExp(r'\s'))) {
      return 'http:// または https:// で始まる動画 URL を入力してください。';
    }
    return null;
  }

  static Scene fromJson(Object? value) {
    if (value is! Map ||
        value['name'] is! String ||
        (value['name'] as String).trim().isEmpty ||
        (value['name'] as String).characters.length > 40 ||
        value['overlay'] is! String ||
        (value['overlay'] as String).characters.length > 60) {
      throw const FormatException('シーン名は1〜40文字、テキストは60文字までです。');
    }
    final source = CaptureSource.values.asNameMap()[value['source']];
    if (source == null) throw const FormatException('不明な映像ソースです。');
    final url = value['url'];
    if (source == CaptureSource.media &&
        (url is! String || mediaUrlError(url) != null)) {
      throw const FormatException('メディアソースの動画 URL を確認してください。');
    }
    return Scene(
      value['name'],
      source,
      value['overlay'],
      url: source == CaptureSource.media ? url as String : null,
    );
  }

  Map<String, Object> toJson() => {
    'name': name,
    'source': source.name,
    'overlay': overlay,
    'url': ?url,
  };
}

class PluginPack {
  const PluginPack(this.id, this.name, this.version, this.scenes);
  final String id;
  final String name;
  final String version;
  final List<Scene> scenes;

  static const starter = PluginPack('studio.lower-thirds', '配信用テロップ', '1.0.0', [
    Scene('はじめに', CaptureSource.front, 'まもなく配信開始'),
    Scene('休憩', CaptureSource.back, 'ただいま休憩中'),
    Scene('画面共有', CaptureSource.screen, '画面共有中'),
  ]);

  static PluginPack parse(String input) {
    final Object? document;
    try {
      document = jsonDecode(input.trim());
    } on FormatException {
      throw const FormatException('プラグインファイルを JSON として読み込めません。');
    }
    return fromJson(document);
  }

  static PluginPack fromJson(Object? value) {
    if (value is! Map ||
        value['format'] != 'obs-flutter-plugin' ||
        value['schemaVersion'] != 1) {
      throw const FormatException('OBS Flutter 用プラグインの形式を確認してください。');
    }
    final id = value['id'];
    final name = value['name'];
    final version = value['version'];
    final scenes = value['scenes'];
    if (id is! String ||
        !RegExp(r'^[a-z0-9][a-z0-9._-]{0,79}$').hasMatch(id) ||
        name is! String ||
        name.trim().isEmpty ||
        name.characters.length > 48 ||
        version is! String ||
        !RegExp(r'^\d{1,6}\.\d{1,6}\.\d{1,6}$').hasMatch(version) ||
        scenes is! List ||
        scenes.isEmpty ||
        scenes.length > 20) {
      throw const FormatException('プラグインの名前、バージョン、シーンを確認してください。');
    }
    return PluginPack(
      id,
      name,
      version,
      List.unmodifiable(scenes.map(Scene.fromJson)),
    );
  }

  Map<String, Object> toJson() => {
    'format': 'obs-flutter-plugin',
    'schemaVersion': 1,
    'id': id,
    'name': name,
    'version': version,
    'scenes': scenes.map((scene) => scene.toJson()).toList(),
  };
}

enum StreamingService {
  youtube(
    'YouTube Live',
    'rtmps://a.rtmps.youtube.com:443/live2',
    'https://www.youtube.com/live_dashboard',
  ),
  twitch(
    'Twitch',
    'rtmps://ingest.global-contribute.live-video.net/app',
    'https://dashboard.twitch.tv/',
  ),
  custom('カスタム RTMP', null, null);

  const StreamingService(this.label, this.server, this.dashboard);
  final String label;
  final String? server;
  final String? dashboard;

  static StreamingService forServer(String server) {
    if (server.isEmpty) return youtube;
    return values.firstWhere(
      (service) => service.server == server,
      orElse: () => custom,
    );
  }
}

class OutputSettings {
  const OutputSettings({
    this.resolution = 720,
    this.portrait = false,
    this.bitrate = 3000,
    this.server = '',
  });

  final int resolution;
  final bool portrait;
  final int bitrate;
  final String server;

  Map<String, Object> toJson() => {
    'resolution': resolution,
    'portrait': portrait,
    'bitrate': bitrate,
    'server': server,
  };

  Map<String, Object> get encoder => {
    'width': resolution == 1080 ? 1920 : 1280,
    'height': resolution,
    'portrait': portrait,
    'bitrate': bitrate * 1000,
  };

  static OutputSettings fromJson(Object? value) {
    if (value is! Map) return const OutputSettings();
    final bitrate = value['bitrate'];
    return OutputSettings(
      resolution: value['resolution'] == 1080 ? 1080 : 720,
      portrait: value['portrait'] == true,
      bitrate: bitrate is int && bitrate >= 500 && bitrate <= 12000
          ? bitrate
          : 3000,
      server: value['server'] is String ? value['server'] : '',
    );
  }

  static String? serverError(String value) {
    final url = Uri.tryParse(value);
    if (url == null ||
        !{'rtmp', 'rtmps'}.contains(url.scheme) ||
        url.host.isEmpty ||
        url.pathSegments.where((part) => part.isNotEmpty).isEmpty ||
        url.hasQuery ||
        url.hasFragment ||
        url.userInfo.isNotEmpty ||
        value.contains(RegExp(r'\s'))) {
      return 'rtmps://example.com/live の形式で入力してください。';
    }
    return null;
  }
}
