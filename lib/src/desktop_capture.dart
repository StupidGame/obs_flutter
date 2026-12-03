import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';

class DesktopCapture {
  DesktopCapture({
    required this.executable,
    required this.videoInput,
    required this.audioInput,
    required this.width,
    required this.height,
    required this.bitrate,
    required this.directory,
    required this.onFrame,
    required this.onExit,
  });

  final String executable;
  final List<String> videoInput;
  final List<String>? audioInput;
  final int width;
  final int height;
  final int bitrate;
  final Directory directory;
  final void Function(Uint8List) onFrame;
  final void Function(String?) onExit;
  final _outputFeeds = <MediaFeed>{};
  final _ready = Completer<void>();
  Process? _capture;
  Process? _microphone;
  ServerSocket? _encoded;
  ServerSocket? _pcm;
  ServerSocket? _overlay;
  Socket? _overlayOutput;
  Timer? _overlayTicker;
  Uint8List? _overlayImage;
  Socket? _encodedInput;
  Socket? _pcmOutput;
  Timer? _silence;
  bool muted = false;
  double gain = 1;
  bool _closed = false;

  int get _overlayHeight => (height * 0.18).ceil();

  Future<void> setOverlay(String text) async {
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final font = height * 0.037;
    final x = width * 0.04;
    if (text.isNotEmpty) {
      final paint = TextPainter(
        text: TextSpan(
          text: text,
          style: TextStyle(
            color: const Color(0xffffffff),
            fontSize: font,
            fontWeight: FontWeight.w700,
          ),
        ),
        textDirection: TextDirection.ltr,
        maxLines: 2,
        ellipsis: '…',
      )..layout(maxWidth: width - x * 2 - 16);
      canvas.drawRect(
        Rect.fromLTWH(x - 6, 4, paint.width + 12, paint.height + 8),
        Paint()..color = const Color(0xb0101818),
      );
      paint.paint(canvas, Offset(x, 8));
      paint.dispose();
    }
    final picture = recorder.endRecording();
    final image = await picture.toImage(width, _overlayHeight);
    try {
      final data = await image.toByteData(
        format: ui.ImageByteFormat.rawStraightRgba,
      );
      _overlayImage = data?.buffer.asUint8List();
    } finally {
      image.dispose();
      picture.dispose();
    }
  }

  void _sendOverlay(Socket socket) {
    var sending = false;
    Future<void> send() async {
      final image = _overlayImage;
      if (sending || image == null || _closed) return;
      sending = true;
      try {
        socket.add(image);
        await socket.flush();
      } catch (_) {
        _overlayTicker?.cancel();
      } finally {
        sending = false;
      }
    }

    unawaited(send());
    _overlayTicker = Timer.periodic(
      const Duration(milliseconds: 500),
      (_) => unawaited(send()),
    );
  }

  Future<void> start(String overlay) async {
    await setOverlay(overlay);
    final encoded = _encoded = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
      shared: false,
    );
    final pcm = _pcm = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
      shared: false,
    );
    final overlayServer = _overlay = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    overlayServer.listen((socket) {
      if (_overlayOutput != null || _closed) {
        socket.destroy();
        return;
      }
      _overlayOutput = socket;
      _sendOverlay(socket);
    });
    encoded.listen((socket) {
      if (_encodedInput != null || _closed) {
        socket.destroy();
        return;
      }
      _encodedInput = socket;
      socket.listen(
        (data) {
          if (!_ready.isCompleted) _ready.complete();
          for (final feed in _outputFeeds) {
            feed.send(data);
          }
        },
        onError: (_) {},
        cancelOnError: true,
      );
    });
    pcm.listen((socket) {
      if (_pcmOutput != null || _closed) {
        socket.destroy();
        return;
      }
      _pcmOutput = socket;
      unawaited(_startMicrophone(socket));
    });

    final filter =
        '[0:v]fps=30,scale=$width:$height:force_original_aspect_ratio=decrease:'
        'force_divisible_by=2,pad=$width:$height:(ow-iw)/2:(oh-ih)/2,setsar=1[base];'
        '[base][2:v]overlay=0:H-h-H*0.04,split=2[program][monitor];'
        '[monitor]fps=8,scale=512:512:force_original_aspect_ratio=decrease:'
        'force_divisible_by=2[preview]';

    final capture = _capture = await Process.start(executable, [
      '-hide_banner',
      '-loglevel',
      'warning',
      '-nostdin',
      '-filter_complex_threads',
      '1',
      '-thread_queue_size',
      '32',
      ...videoInput,
      '-thread_queue_size',
      '64',
      '-probesize',
      '32',
      '-analyzeduration',
      '0',
      '-f',
      's16le',
      '-ar',
      '48000',
      '-ac',
      '1',
      '-i',
      _url(pcm.port),
      '-thread_queue_size',
      '4',
      '-probesize',
      '32',
      '-analyzeduration',
      '0',
      '-f',
      'rawvideo',
      '-pixel_format',
      'rgba',
      '-video_size',
      '${width}x$_overlayHeight',
      '-framerate',
      '2',
      '-i',
      _url(overlayServer.port),
      '-filter_complex',
      filter,
      '-map',
      '[program]',
      '-map',
      '1:a:0',
      '-c:v',
      'libx264',
      '-preset',
      'ultrafast',
      '-tune',
      'zerolatency',
      '-pix_fmt',
      'yuv420p',
      '-b:v',
      '$bitrate',
      '-g',
      '30',
      '-x264-params',
      'repeat-headers=1:scenecut=0',
      '-threads',
      '4',
      '-c:a',
      'aac',
      '-b:a',
      '128k',
      '-f',
      'mpegts',
      '-mpegts_flags',
      '+pat_pmt_at_frames',
      '-muxdelay',
      '0',
      '-muxpreload',
      '0',
      _url(encoded.port),
      '-map',
      '[preview]',
      '-an',
      '-c:v',
      'mjpeg',
      '-q:v',
      '7',
      '-threads',
      '1',
      '-f',
      'image2pipe',
      'pipe:1',
    ], workingDirectory: directory.path);
    final jpeg = _JpegFrames(onFrame);
    capture.stdout.listen(jpeg.add, onError: (_) {});
    String? failure;
    capture.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen((line) {
          if (line.isNotEmpty) failure = line;
        });
    unawaited(
      capture.exitCode.then((_) {
        if (_closed) return;
        if (!_ready.isCompleted) {
          _ready.completeError(
            StateError(failure ?? 'FFmpeg could not start.'),
          );
        } else {
          onExit(failure);
        }
      }),
    );
    await _ready.future.timeout(const Duration(seconds: 15));
  }

  Future<void> _startMicrophone(Socket socket) async {
    if (audioInput == null) {
      _sendSilence(socket);
      return;
    }
    try {
      final mic = await Process.start(executable, [
        '-hide_banner',
        '-loglevel',
        'error',
        '-nostdin',
        ...audioInput!,
        '-ac',
        '1',
        '-ar',
        '48000',
        '-f',
        's16le',
        'pipe:1',
      ]);
      if (_closed) {
        mic.kill();
        return;
      }
      _microphone = mic;
      unawaited(mic.stderr.drain<void>());
      try {
        int? carry;
        await for (final data in mic.stdout) {
          if (_closed) break;
          final samples = carry == null
              ? Uint8List.fromList(data)
              : Uint8List.fromList([carry, ...data]);
          final length = samples.length & ~1;
          carry = length == samples.length ? null : samples.last;
          final bytes = Uint8List.sublistView(samples, 0, length);
          final level = muted ? 0.0 : gain;
          if (level != 1) {
            final pcm = ByteData.sublistView(bytes);
            for (var offset = 0; offset < bytes.length; offset += 2) {
              final sample = pcm.getInt16(offset, Endian.little);
              pcm.setInt16(offset, (sample * level).round(), Endian.little);
            }
          }
          socket.add(bytes);
          await socket.flush();
        }
      } on SocketException {
        return;
      } on StateError {
        return;
      }
      if (!_closed) _sendSilence(socket);
    } on ProcessException {
      if (!_closed) _sendSilence(socket);
    }
  }

  void _sendSilence(Socket socket) {
    final samples = Uint8List(1920);
    var sending = false;
    _silence = Timer.periodic(const Duration(milliseconds: 20), (_) async {
      if (sending) return;
      sending = true;
      try {
        socket.add(samples);
        await socket.flush();
      } catch (_) {
        _silence?.cancel();
      } finally {
        sending = false;
      }
    });
  }

  Future<MediaFeed> openFeed() async {
    final feed = await MediaFeed.open();
    _outputFeeds.add(feed);
    return feed;
  }

  Future<void> closeFeed(MediaFeed feed) async {
    _outputFeeds.remove(feed);
    await feed.close();
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _silence?.cancel();
    _overlayTicker?.cancel();
    _overlayOutput?.destroy();
    _microphone?.kill();
    _capture?.kill();
    _pcmOutput?.destroy();
    _encodedInput?.destroy();
    await _pcm?.close();
    await _overlay?.close();
    await _encoded?.close();
    await Future.wait(_outputFeeds.map((feed) => feed.close()));
    _outputFeeds.clear();
    try {
      await _capture?.exitCode.timeout(const Duration(seconds: 3));
    } on TimeoutException {
      _capture?.kill(ProcessSignal.sigkill);
    }
    try {
      await directory.delete(recursive: true);
    } on FileSystemException {
      // The temporary directory can be removed after the process releases it.
    }
  }
}

String _url(int port) => 'tcp://127.0.0.1:$port';

class MediaFeed {
  MediaFeed._(this._listener) {
    _listener.listen((socket) {
      if (_socket != null) {
        socket.destroy();
        return;
      }
      _socket = socket;
      socket.listen(
        (_) {},
        onDone: socket.destroy,
        onError: (_) => socket.destroy(),
      );
    });
  }

  final ServerSocket _listener;
  Socket? _socket;
  int _pendingBytes = 0;
  bool _closing = false;

  static Future<MediaFeed> open() async =>
      MediaFeed._(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0));

  String get address => _url(_listener.port);

  void send(Uint8List bytes) {
    final socket = _socket;
    if (socket == null || _closing) return;
    _pendingBytes += bytes.length;
    if (_pendingBytes > 4 * 1024 * 1024) {
      _closing = true;
      socket.destroy();
      return;
    }
    try {
      socket.add(bytes);
      unawaited(
        socket.flush().then(
          (_) {
            _pendingBytes -= bytes.length;
          },
          onError: (Object _) {
            _closing = true;
            socket.destroy();
          },
        ),
      );
    } on StateError {
      _closing = true;
      socket.destroy();
    }
  }

  Future<void> close() async {
    _closing = true;
    _socket?.destroy();
    await _listener.close();
  }
}

class _JpegFrames {
  _JpegFrames(this.onFrame);
  final void Function(Uint8List) onFrame;
  final _buffer = BytesBuilder(copy: false);
  bool _reading = false;
  int _previous = 0;

  void add(List<int> bytes) {
    final data = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    var start = _reading ? 0 : -1;
    for (var i = 0; i < data.length; i++) {
      final byte = data[i];
      if (!_reading && _previous == 0xff && byte == 0xd8) {
        _reading = true;
        if (i == 0) _buffer.addByte(0xff);
        start = i == 0 ? 0 : i - 1;
      } else if (_reading && _previous == 0xff && byte == 0xd9) {
        _buffer.add(Uint8List.sublistView(data, start, i + 1));
        onFrame(_buffer.takeBytes());
        _reading = false;
        start = -1;
      }
      _previous = byte;
    }
    if (_reading) {
      _buffer.add(Uint8List.sublistView(data, start));
      if (_buffer.length > 2 * 1024 * 1024) {
        _buffer.clear();
        _reading = false;
      }
    }
  }
}
