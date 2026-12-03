import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:obs_flutter/src/desktop_studio.dart';

void main() {
  test(
    'X11 input can be captured and finalized into a playable MP4',
    () async {
      final studio = DesktopStudio();
      addTearDown(studio.dispose);
      await studio.invoke<void>('activate', {
        'source': 'screen',
        'overlay': 'Desktop capture',
        'width': 1280,
        'height': 720,
        'portrait': false,
        'bitrate': 1800000,
        'muted': true,
      });
      final frame =
          studio.latestFrame ??
          await studio.frames.stream.first.timeout(const Duration(seconds: 5));
      expect(frame.length, greaterThan(100));
      await studio.invoke<void>('startRecord');
      await Future<void>.delayed(const Duration(seconds: 3));
      await studio.invoke<void>('stopRecord');
      final clips = await studio.invoke<List<Map<Object?, Object?>>>(
        'recordings',
      );
      expect(clips, hasLength(1));
      final path =
          '${Platform.environment['XDG_DATA_HOME']}/obs-flutter/Recordings/${clips!.single['name']}';
      final probe = await Process.run('ffprobe', [
        '-v',
        'error',
        '-show_entries',
        'stream=codec_name',
        '-of',
        'csv=p=0',
        path,
      ]);
      expect(probe.exitCode, 0, reason: probe.stderr.toString());
      expect(probe.stdout, contains('h264'));
      expect(probe.stdout, contains('aac'));
    },
    skip:
        !Platform.isLinux ||
        Platform.environment['OBS_DESKTOP_INTEGRATION'] != '1',
    timeout: const Timeout(Duration(seconds: 40)),
  );
}
