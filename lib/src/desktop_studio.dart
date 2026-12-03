import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';

import 'desktop_capture.dart';
import 'desktop_engine.dart';

class DesktopStudio {
  final events = StreamController<Map<String, Object?>>.broadcast();
  final frames = StreamController<Uint8List>.broadcast();
  Uint8List? latestFrame;
  DesktopCapture? _capture;
  _Output? _publisher;
  _Output? _recorder;
  String? _executable;
  bool _closing = false;

  static bool get supported =>
      Platform.isWindows || Platform.isLinux || Platform.isMacOS;

  Directory get _data {
    final env = Platform.environment;
    final home = env['HOME'] ?? env['USERPROFILE'] ?? Directory.current.path;
    final path = Platform.isWindows
        ? '${env['LOCALAPPDATA'] ?? home}/OBS Flutter'
        : Platform.isMacOS
        ? '$home/Library/Application Support/OBS Flutter'
        : '${env['XDG_DATA_HOME'] ?? '$home/.local/share'}/obs-flutter';
    return Directory(path);
  }

  Directory get _recordings => Directory('${_data.path}/Recordings');

  Future<T?> invoke<T>(String method, [Object? arguments]) async {
    Object? result;
    switch (method) {
      case 'load':
        final settings = File('${_data.path}/studio.json');
        if (await settings.exists()) result = await settings.readAsString();
      case 'save':
        await _data.create(recursive: true);
        final file = await File('${_data.path}/studio.next')
            .writeAsString(arguments as String, flush: true);
        await file.rename('${_data.path}/studio.json');
      case 'activate':
        await _activate(arguments as Map<String, Object>);
      case 'deactivate':
        await _deactivate();
      case 'scene':
        final overlay = (arguments as Map<String, Object>)['overlay'] as String;
        await _capture?.setOverlay(overlay);
      case 'mute':
        _capture?.muted = arguments as bool;
      case 'gain':
        _capture?.gain = (arguments as double).clamp(0, 1).toDouble();
      case 'startStream':
        final parameters = arguments as Map<String, String>;
        final address = '${parameters['server']}/${parameters['key']}';
        await _startOutput(address: address);
      case 'stopStream':
        await _stopStream();
      case 'startRecord':
        await _startOutput();
      case 'stopRecord':
        await _stopRecord();
      case 'recordings':
        result = await _listRecordings();
      case 'share':
        await _showRecording(arguments as String);
      case 'pickPlugin':
        final file = await openFile(
          acceptedTypeGroups: const [
            XTypeGroup(
              label: 'OBS Flutter',
              extensions: ['obsplugin', 'json'],
              uniformTypeIdentifiers: ['public.data'],
            ),
          ],
        );
        if (file != null) {
          if (await file.length() > 65536) {
            throw _error('プラグインファイルは64 KBまでです。');
          }
          result = await file.readAsBytes();
        }
      default:
        throw MissingPluginException(method);
    }
    return result as T?;
  }

  void _emit(String type, Map<String, Object?> fields) {
    if (!events.isClosed) events.add({'type': type, ...fields});
  }

  static PlatformException _error(String message) =>
      PlatformException(code: 'desktop', message: message);

  Future<String> _ffmpeg() async {
    if (_executable case final existing?) return existing;
    final separator = Platform.isWindows ? ';' : ':';
    final env = Platform.environment;
    final executable = Platform.isWindows ? 'ffmpeg.exe' : 'ffmpeg';
    final candidates = [
      ?env['OBS_FFMPEG'],
      '${File(Platform.resolvedExecutable).parent.path}/$executable',
      for (final dir in (env['PATH'] ?? '').split(separator))
        if (dir.isNotEmpty) '$dir/$executable',
      if (Platform.isMacOS) ...[
        '/opt/homebrew/bin/ffmpeg',
        '/usr/local/bin/ffmpeg',
        '/opt/local/bin/ffmpeg',
      ],
      if (Platform.isWindows && env['LOCALAPPDATA'] != null)
        '${env['LOCALAPPDATA']}/Microsoft/WinGet/Links/ffmpeg.exe',
    ];
    for (final candidate in candidates) {
      if (await File(candidate).exists()) return _executable = candidate;
    }
    final engine = DesktopEngine(
      Directory('${_data.path}/Engine'),
      (message) => _emit('engine', {'message': message}),
    );
    _emit('engine', {'message': '映像エンジンを準備中'});
    try {
      return _executable = await engine.prepare();
    } catch (_) {
      throw _error('映像エンジンを取得できませんでした。接続を確認してやり直してください。');
    }
  }

  Future<(List<String>, List<String>?)> _devices(
    String ffmpeg,
    String source,
  ) async {
    final screen = source == 'screen';
    if (Platform.isLinux) {
      final devices = await Process.run(ffmpeg, ['-hide_banner', '-devices']);
      final hasPulse = RegExp(r'\bpulse\b')
          .hasMatch('${devices.stdout} ${devices.stderr}');
      final input = ['-f', hasPulse ? 'pulse' : 'alsa', '-i', 'default'];
      final display = Platform.environment['DISPLAY'];
      if (screen &&
          (display == null ||
              display.isEmpty ||
              Platform.environment['XDG_SESSION_TYPE'] == 'wayland')) {
        throw _error('Linux の画面キャプチャには X11 セッションが必要です。');
      }
      final videos =
          screen
                ? <String>[]
                : Directory('/dev')
                      .listSync()
                      .where(
                        (file) =>
                            RegExp(r'^/dev/video\d+$').hasMatch(file.path),
                      )
                      .map((file) => file.path)
                      .toList()
            ..sort();
      if (source == 'audio') return (<String>[], input);
      if (!screen && videos.isEmpty) throw _error('カメラが見つかりません。');
      final index = source == 'front' && videos.length > 1 ? 1 : 0;
      return (
        screen
            ? ['-f', 'x11grab', '-framerate', '30', '-i', display!]
            : ['-f', 'v4l2', '-i', videos[index]],
        input,
      );
    }

    final mac = Platform.isMacOS;
    final format = mac ? 'avfoundation' : 'dshow';
    final process = await Process.run(
      ffmpeg,
      [
        '-hide_banner',
        '-list_devices',
        'true',
        '-f',
        format,
        '-i',
        mac ? '' : 'dummy',
      ],
      stderrEncoding: const Utf8Codec(allowMalformed: true),
    ).timeout(const Duration(seconds: 8));
    final video = <String>[];
    final audio = <String>[];
    String? screenDevice;
    var audioSection = false;

    for (final line in (process.stderr as String).split('\n')) {
      if (mac) {
        if (line.contains('AVFoundation audio devices:')) audioSection = true;
        final device = RegExp(r'\[(\d+)\]\s+(.+?)\s*$').firstMatch(line);
        if (device == null) continue;
        final index = device.group(1)!;
        if (audioSection) {
          audio.add(index);
        } else if (device.group(2)!.startsWith('Capture screen')) {
          screenDevice ??= index;
        } else {
          video.add(index);
        }
      } else {
        if (line.contains('DirectShow audio devices')) audioSection = true;
        final device = RegExp(
          r'"([^"]+)"(?:\s+\((video|audio)(?:, [^)]+)?\))?\s*$',
        ).firstMatch(line);
        if (device == null || line.contains('Alternative name')) continue;
        final name = device.group(1)!;
        final category = device.group(2);
        if (category == 'audio' || (category == null && audioSection)) {
          audio.add(name);
        } else {
          video.add(name);
        }
      }
    }
    final audioInput = audio.isEmpty
        ? null
        : [
            '-f',
            format,
            '-i',
            mac ? 'none:${audio.first}' : 'audio=${audio.first}',
          ];
    if (source == 'audio') return (<String>[], audioInput);
    if (!screen && video.isEmpty) throw _error('カメラが見つかりません。');
    if (screen && mac && screenDevice == null) {
      throw _error('画面が見つかりません。macOS の画面収録の権限を確認してください。');
    }
    final index = source == 'front' && video.length > 1 ? 1 : 0;
    return (
      mac
          ? [
              '-f',
              format,
              '-framerate',
              '30',
              '-pixel_format',
              'nv12',
              '-i',
              '${screen ? screenDevice : video[index]}:none',
            ]
          : screen
          ? ['-f', 'gdigrab', '-framerate', '30', '-i', 'desktop']
          : ['-f', format, '-i', 'video=${video[index]}'],
      audioInput,
    );
  }

  Future<void> _activate(Map<String, Object> config) async {
    if (_capture != null || _closing) throw _error('キャプチャを停止してからやり直してください。');
    final ffmpeg = await _ffmpeg();
    final source = config['source'] as String;
    final (video, audio) = await _devices(
      ffmpeg,
      source == 'media' ? 'audio' : source,
    );
    final videoInput = source == 'media'
        ? [
            '-re',
            '-rw_timeout',
            '10000000',
            '-protocol_whitelist',
            'http,https,tcp,tls,crypto',
            '-stream_loop',
            '-1',
            '-i',
            config['url'] as String,
          ]
        : video;
    final width = config['width'] as int;
    final height = config['height'] as int;
    final portrait = config['portrait'] == true;
    final directory = await Directory.systemTemp.createTemp('obs-flutter-');
    final capture =
        DesktopCapture(
            executable: ffmpeg,
            directory: directory,
            videoInput: videoInput,
            audioInput: audio,
            width: portrait ? height : width,
            height: portrait ? width : height,
            bitrate: config['bitrate'] as int,
            onFrame: (frame) {
              if (!frames.isClosed) {
                latestFrame = frame;
                frames.add(frame);
              }
            },
            onExit: (_) => unawaited(_deactivate(message: '映像の入力が終了しました。')),
          )
          ..muted = config['muted'] == true
          ..gain = (config['gain'] as double?) ?? 1;
    _capture = capture;
    try {
      await capture.start(config['overlay'] as String);
    } catch (_) {
      await _deactivate();
      throw _error('映像を取得できませんでした。カメラ・画面収録の権限と FFmpeg の設定を確認してください。');
    }
  }

  Future<void> _startOutput({String? address}) async {
    final capture = _capture;
    if (capture == null || _closing) throw _error('キャプチャを開始してください。');
    if ((address == null ? _recorder : _publisher) != null) return;
    final isRecording = address == null;
    File? destination;
    File? partial;
    if (isRecording) {
      await _recordings.create(recursive: true);
      final stamp = DateTime.now().millisecondsSinceEpoch;
      destination = File('${_recordings.path}/OBS-$stamp.mp4');
      partial = File('${_recordings.path}/OBS-$stamp.partial');
    }

    final feed = await capture.openFeed();
    try {
      final process = await Process.start(capture.executable, [
        '-hide_banner',
        '-loglevel',
        'error',
        '-y',
        '-progress',
        'pipe:1',
        '-stats_period',
        '0.5',
        '-f',
        'mpegts',
        '-probesize',
        '6000000',
        '-analyzeduration',
        '3000000',
        '-i',
        feed.address,
        '-map',
        '0:v:0',
        '-map',
        '0:a:0',
        '-c',
        'copy',
        if (isRecording) ...[
          '-movflags',
          '+faststart',
          '-f',
          'mp4',
          partial!.path,
        ] else ...[
          '-rw_timeout',
          '10000000',
          '-f',
          'flv',
          address,
        ],
      ]);
      final output = _Output(capture, feed, process, partial, destination);
      if (isRecording) {
        _recorder = output;
      } else {
        _publisher = output;
      }
      process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
            if (line != 'progress=continue' || output.started.isCompleted) {
              return;
            }
            output.started.complete(true);
            if (_publisher == output) {
              _emit('stream', {'state': 'live'});
            }
          });
      unawaited(process.stderr.drain<void>());
      unawaited(
        process.exitCode.then((_) async {
          if (!output.started.isCompleted) output.started.complete(false);
          if (_publisher == output) {
            await _stopStream(message: '配信サーバーとの接続が終了しました。');
          }
          if (_recorder == output) {
            await _stopRecord();
          }
        }),
      );
      if (isRecording) {
        final ready = await output.started.future.timeout(
          const Duration(seconds: 12),
          onTimeout: () => false,
        );
        if (!ready || _recorder != output) {
          if (_recorder == output) await _stopRecord();
          throw _error('録画の映像を受け取れませんでした。');
        }
        _emit('recording', {'active': true});
      } else {
        output.timeout = Timer(const Duration(seconds: 20), () {
          if (_publisher == output && !output.started.isCompleted) {
            unawaited(_stopStream(message: '配信サーバーへの接続がタイムアウトしました。'));
          }
        });
      }
    } catch (_) {
      await capture.closeFeed(feed);
      rethrow;
    }
  }

  Future<void> _stopStream({String? message}) async {
    final output = _publisher;
    if (output == null) return;
    _publisher = null;
    await output.finish();
    _emit('stream', {'state': 'idle', 'message': message});
  }

  Future<void> _stopRecord() async {
    final output = _recorder;
    if (output == null) return;
    _recorder = null;
    final exitCode = await output.finish();
    final partial = output.partial!;
    var saved = false;
    if (await partial.exists()) {
      if (exitCode == 0 && await partial.length() > 0) {
        try {
          await partial.rename(output.destination!.path);
          saved = true;
        } on FileSystemException {
          // Preserve the original file if final naming failed.
        }
      } else {
        await partial.delete();
      }
    }
    _emit('recording', {
      'active': false,
      'message': saved ? '録画を保存しました。' : '録画を保存できませんでした。',
    });
  }

  Future<void> _deactivate({String? message}) async {
    if (_closing) return;
    _closing = true;
    try {
      await Future.wait([_stopStream(), _stopRecord()]);
    } finally {
      await _capture?.close();
      _capture = null;
      latestFrame = null;
      _closing = false;
      if (message != null) _emit('captureStopped', {'message': message});
    }
  }

  Future<List<Map<Object?, Object?>>> _listRecordings() async {
    if (!await _recordings.exists()) return [];
    final files =
        await _recordings
              .list(followLinks: false)
              .where((file) => file is File && file.path.endsWith('.mp4'))
              .cast<File>()
              .toList()
          ..sort((left, right) => right.path.compareTo(left.path));
    return [
      for (final file in files)
        {'name': file.uri.pathSegments.last, 'bytes': await file.length()},
    ];
  }

  Future<void> _showRecording(String name) async {
    if (name != Uri.file(name).pathSegments.last || !name.endsWith('.mp4')) {
      throw _error('録画を開けませんでした。');
    }
    final file = File('${_recordings.path}/$name');
    if (!await file.exists()) throw _error('録画ファイルが見つかりません。');
    await Process.start(
      Platform.isWindows
          ? 'explorer.exe'
          : Platform.isMacOS
          ? 'open'
          : 'xdg-open',
      Platform.isWindows ? [file.path.replaceAll('/', '\\')] : [file.path],
      mode: ProcessStartMode.detached,
    );
  }

  Future<void> dispose() async {
    await _deactivate();
    await events.close();
    await frames.close();
  }
}

class _Output {
  _Output(
    this.capture,
    this.feed,
    this.process,
    this.partial,
    this.destination,
  );
  final DesktopCapture capture;
  final MediaFeed feed;
  final Process process;
  final File? partial;
  final File? destination;
  Timer? timeout;
  final started = Completer<bool>();

  Future<int> finish() async {
    timeout?.cancel();
    try {
      process.stdin.writeln('q');
      unawaited(
        process.stdin.close().then<void>((_) {}, onError: (Object _) {}),
      );
    } on StateError {
      // The output process already exited.
    }
    try {
      return await process.exitCode.timeout(const Duration(seconds: 4));
    } on TimeoutException {
      await capture.closeFeed(feed);
      try {
        return await process.exitCode.timeout(const Duration(seconds: 2));
      } on TimeoutException {
        process.kill();
        return -1;
      }
    } finally {
      await capture.closeFeed(feed);
    }
  }
}
