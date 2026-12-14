/// A video is sent smaller (WhatsApp's way): when it goes as it is, the
/// bitrate it is compressed at, what fits, and the cut when the phone
/// cannot compress it.
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vartalap/services/asset_cache.dart';

import '../fake_asset_cache.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const mb = 1024 * 1024;

  test('as it is: small and light, or compressing would not shrink it', () {
    // 720p at 3 Mbps for 30 s, 11 MB
    expect(sendVideoAsIs(11 * mb, 30000, 1280, 720), isTrue);
    // a phone's 1080p at 20 Mbps
    expect(sendVideoAsIs(95 * mb, 40000, 1920, 1080), isFalse);
    // 1080p, fits, 5 Mbps: compressed at 4 comes out smaller
    expect(sendVideoAsIs(18 * mb, 30000, 1920, 1080), isFalse);
    // 1080p at 3 Mbps: 720p at 4 would be bigger
    expect(sendVideoAsIs(11 * mb, 30000, 1920, 1080), isTrue);
    // 720p but heavier than 4 Mbps
    expect(sendVideoAsIs(20 * mb, 20000, 720, 1280), isFalse);
    // light but past the limit
    expect(sendVideoAsIs(kVideoFitBytes + 1, 600000, 640, 360), isFalse);
    // unknown length: as before
    expect(sendVideoAsIs(mb, 0, 0, 0), isTrue);
  });

  test('the bitrate fills the limit, between 1.5 and 4 Mbps', () {
    expect(videoBitrate(10000), kVideoMaxBitrate);
    expect(videoBitrate(40000), kVideoMaxBitrate);
    final minute = videoBitrate(60000);
    expect(minute, inExclusiveRange(kVideoMinBitrate, kVideoMaxBitrate));
    // with the margin, a minute at that rate fits
    expect(videoBytes(minute, 60000), lessThan(kVideoFitBytes));
    expect(videoBytes(minute, 60000), greaterThan(kVideoFitBytes * 0.85));
    expect(videoBitrate(kVideoLongestMs + 1), kVideoMinBitrate);
    expect(videoBitrate(600000), kVideoMinBitrate);
    // the longest at the lowest rate fits; about 1:40 with the defaults
    expect(videoBytes(kVideoMinBitrate, kVideoLongestMs),
        lessThan(kVideoFitBytes));
    expect(kVideoLongestMs, inInclusiveRange(95000, 105000));
  });

  group('videoToSend', () {
    late Directory dir;
    late List<MethodCall> calls;
    late List<String> lines;
    late FakeAssetCache cache;

    setUp(() {
      cache = FakeAssetCache({});
      dir = Directory.systemTemp.createTempSync('video_plan');
      AssetCache.dirProvider = () async => dir;
      calls = [];
    });
    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel('vartalap/media'), null);
      dir.deleteSync(recursive: true);
    });

    /// A [size] byte video, 1080p and [lengthMs] long to the phone, which
    /// compresses it ([compresses]) to 1 MB or fails.
    Future<String?> send(int size, int lengthMs,
        {required bool compresses, (int, int)? trim}) async {
      final video = '${dir.path}/clip.mp4';
      File(video).openSync(mode: FileMode.write)
        ..truncateSync(size)
        ..closeSync();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('vartalap/media'),
              (call) async {
        calls.add(call);
        final out = call.arguments['out'] as String;
        switch (call.method) {
          case 'videoThumbnail':
            File(out).writeAsBytesSync(onePixelPng);
            final small = out.contains('-small');
            return {
              'width': small ? 1280 : 1920,
              'height': small ? 720 : 1080,
              'durationMs': lengthMs,
            };
          case 'compressVideo':
            if (!compresses) {
              throw PlatformException(code: 'media_failed', message: 'no');
            }
            File(out).writeAsBytesSync(List.filled(mb, 0));
            return mb;
          case 'trimVideo':
            File(out).writeAsBytesSync(List.filled(1024, 0));
            return 1024;
        }
        return null;
      });
      lines = [];
      return runZoned(() => videoToSend(cache, video, trim: trim),
          zoneSpecification:
              ZoneSpecification(print: (_, __, ___, line) => lines.add(line)));
    }

    Map<String, Object?> args(String method) =>
        Map.from(calls.lastWhere((c) => c.method == method).arguments as Map);

    test('a heavy one is compressed whole, logged in one line', () async {
      final out = await send(95 * mb, 40000, compresses: true);
      expect(out, endsWith('clip-small.mp4'));
      expect(args('compressVideo'), containsPair('endMs', 40000));
      expect(args('compressVideo'), containsPair('bitrate', kVideoMaxBitrate));
      expect(args('compressVideo'), containsPair('maxSide', 1280));
      expect(lines, [
        matches(RegExp(r'^Video: a video of 97280 KB, 1920x1080, 19\.9 Mbps, '
            r'40000 ms: compressed to 1024 KB, 1280x720, 0\.2 Mbps, 40000 ms '
            r'in \d+ ms$')),
      ]);
    });

    test('a long one is cut to what fits at the lowest bitrate', () async {
      await send(300 * mb, 300000, compresses: true);
      expect(args('compressVideo'), containsPair('endMs', kVideoLongestMs));
      expect(args('compressVideo')['bitrate'], closeTo(kVideoMinBitrate, 100));
    });

    test('the part the user kept is what is compressed', () async {
      await send(95 * mb, 40000, compresses: true, trim: (5000, 15000));
      expect(args('compressVideo'), containsPair('startMs', 5000));
      expect(args('compressVideo'), containsPair('endMs', 15000));
    });

    test('when the phone cannot compress it, it is cut as before', () async {
      final out = await send(2 * kVideoFitBytes, 100000, compresses: false);
      expect(out, endsWith('clip-cut.mp4'));
      expect(args('trimVideo'), containsPair('startMs', 0));
      expect(args('trimVideo'), containsPair('endMs', 50000),
          reason: 'what fits as it is');
      expect(lines, [
        'Video compression failed: no',
        endsWith(': could not be compressed; cut to 50000 ms, 1 KB'),
      ]);
      expect(dir.listSync(recursive: true).map((f) => f.path),
          isNot(contains(endsWith('-small.mp4'))));
    });

    test('...and one that fits goes as it is', () async {
      final out = await send(20 * mb, 20000, compresses: false);
      expect(out, isNull);
      expect(calls.map((c) => c.method), isNot(contains('trimVideo')));
      expect(lines.last, endsWith(': could not be compressed; sent as it is'));
    });

    test('a light one goes as it is, or only cut', () async {
      expect(await send(5 * mb, 30000, compresses: true), isNull);
      expect(calls.map((c) => c.method), ['videoThumbnail']);
      expect(lines, isEmpty);
      await send(5 * mb, 30000, compresses: true, trim: (0, 10000));
      expect(calls.last.method, 'trimVideo');
    });
  });
}
