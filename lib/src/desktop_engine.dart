import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:crypto/crypto.dart';

class DesktopEngine {
  const DesktopEngine(this.directory, this.onProgress);

  final Directory directory;
  final void Function(String?) onProgress;

  static const _release =
      'https://github.com/eugeneware/ffmpeg-static/releases/download/b6.1.1';

  static const _targets = {
    Abi.windowsX64: (
      'win32-x64',
      82797568,
      '04e1307997530f9cf2fe35cba2ca7e8875ca91da02f89d6c7243df819c94ad00',
    ),
    Abi.linuxX64: (
      'linux-x64',
      79826272,
      'e7e7fb30477f717e6f55f9180a70386c62677ef8a4d4d1a5d948f4098aa3eb99',
    ),
    Abi.linuxArm64: (
      'linux-arm64',
      51134160,
      '6bb182d0d75d23028db82e9e4f723ca69b853d055698486e6984ddb2c06fb8ce',
    ),
    Abi.macosArm64: (
      'darwin-arm64',
      45568216,
      'a90e3db6a3fd35f6074b013f948b1aa45b31c6375489d39e572bea3f18336584',
    ),
    Abi.macosX64: (
      'darwin-x64',
      78862176,
      'ebdddc936f61e14049a2d4b549a412b8a40deeff6540e58a9f2a2da9e6b18894',
    ),
  };

  Future<String> prepare() async {
    final target = _targets[Abi.current()];
    if (target == null) {
      throw UnsupportedError('FFmpeg is unavailable for this architecture.');
    }
    final (platform, size, digest) = target;
    final executable = Platform.isWindows ? 'ffmpeg.exe' : 'ffmpeg';
    final version = Directory('${directory.path}/b6.1.1-$platform');
    final file = File('${version.path}/$executable');
    if (await _matches(file, size, digest)) return file.path;

    await version.create(recursive: true);
    final partial = File('${version.path}/$executable.download');
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    try {
      final request = await client.getUrl(
        Uri.parse('$_release/ffmpeg-$platform'),
      );
      final response = await request.close().timeout(
        const Duration(seconds: 20),
      );
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException('FFmpeg download failed: ${response.statusCode}.');
      }
      final output = await partial.open(mode: FileMode.write);
      try {
        var total = 0;
        var progress = -1;
        await for (final bytes in response.timeout(
          const Duration(seconds: 20),
        )) {
          total += bytes.length;
          if (total > size) {
            throw const FormatException('Invalid FFmpeg file size.');
          }
          await output.writeFrom(bytes);
          final percent = total * 100 ~/ size;
          if (percent ~/ 5 > progress) {
            progress = percent ~/ 5;
            onProgress('映像エンジンを準備中（$percent%）');
          }
        }
      } finally {
        await output.close();
      }
      if (!await _matches(partial, size, digest)) {
        throw const FormatException('FFmpeg signature check failed.');
      }
      if (!Platform.isWindows) {
        final mode = await Process.run('chmod', ['u+x', partial.path]);
        if (mode.exitCode != 0) {
          throw StateError('Could not make FFmpeg executable.');
        }
      }
      if (await file.exists()) await file.delete();
      return (await partial.rename(file.path)).path;
    } finally {
      client.close(force: true);
      if (await partial.exists()) await partial.delete();
      onProgress(null);
    }
  }

  static Future<bool> _matches(File file, int size, String digest) async =>
      await file.exists() &&
      await file.length() == size &&
      (await sha256.bind(file.openRead()).first).toString() == digest;
}
