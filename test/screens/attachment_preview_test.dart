import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vartalap/screens/chat/attachment_preview.dart';
import 'package:vartalap/services/asset_cache.dart'
    show kVideoFitBytes;
import 'package:vartalap/widgets/photo_editor.dart';

/// The caption and HD of what the preview popped.
(String, bool)? _plain(AttachmentChoice? c) =>
    c == null ? null : (c.caption, c.hd);

/// Pushes the preview from a launcher button and records what it pops.
Future<List<AttachmentChoice?>> _open(WidgetTester tester, String path,
    {bool offerHd = false}) async {
  final popped = <AttachmentChoice?>[];
  await tester.pumpWidget(MaterialApp(
    home: Builder(
      builder: (context) => TextButton(
        onPressed: () async => popped.add(
          await Navigator.of(context).push<AttachmentChoice>(MaterialPageRoute(
            builder: (_) =>
                AttachmentPreviewScreen(path: path, offerHd: offerHd),
          )),
        ),
        child: const Text('open'),
      ),
    ),
  ));
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
  return popped;
}

void main() {
  late Directory dir;
  late String pdf;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('preview_test');
    pdf = '${dir.path}/report.pdf';
    File(pdf).writeAsBytesSync(List.filled(2048, 0));
  });
  tearDown(() => dir.deleteSync(recursive: true));

  testWidgets('a document shows its name and size; send pops the caption',
      (tester) async {
    final popped = await _open(tester, pdf);

    expect(find.text('report.pdf'), findsOneWidget);
    expect(find.text('2 KB'), findsOneWidget);

    expect(find.byTooltip('Standard quality'), findsNothing,
        reason: 'a document goes byte for byte: no HD to choose');
    expect(find.byTooltip('Crop & rotate'), findsNothing);
    await tester.enterText(find.byType(TextField), '  Q3 numbers  ');
    await tester.tap(find.bySemanticsLabel('Send'));
    await tester.pumpAndSettle();
    expect(popped.map(_plain), [('Q3 numbers', false)]);
  });

  testWidgets('send with no caption pops an empty one', (tester) async {
    final popped = await _open(tester, pdf);
    await tester.tap(find.bySemanticsLabel('Send'));
    await tester.pumpAndSettle();
    expect(popped.map(_plain), [('', false)]);
  });

  testWidgets('a photo offers HD, which the choice carries', (tester) async {
    final photo = '${dir.path}/shot.jpg';
    File(photo).writeAsBytesSync(List.filled(16, 0));
    final popped = await _open(tester, photo, offerHd: true);
    expect(find.byTooltip('Crop & rotate'), findsOneWidget);
    await tester.tap(find.byTooltip('Standard quality'));
    await tester.pump();
    expect(find.byTooltip('HD quality'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('Send'));
    await tester.pumpAndSettle();
    expect(popped.map(_plain), [('', true)]);
  });

  testWidgets(
      'a video too long to send whole, even compressed, goes as the first '
      'part that fits (decision 290)', (tester) async {
    final clip = '${dir.path}/clip.mp4';
    // twice what fits, without writing it all
    File(clip).openSync(mode: FileMode.write)
      ..setPositionSync(2 * kVideoFitBytes - 1)
      ..writeByteSync(0)
      ..closeSync();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('vartalap/media'), (call) async {
      final args = call.arguments as Map;
      File(args['out'] as String).writeAsBytesSync(base64Decode(_png));
      return {'width': 640, 'height': 360, 'durationMs': 200000};
    });
    final popped = await _open(tester, clip);
    // the first frame is written and read back as real file I/O
    for (var i = 0; i < 30; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    // compressed at the lowest bitrate, about 1:40 of it fits
    expect(find.textContaining('Too big to send whole: up to 01:40'),
        findsOneWidget);
    expect(find.textContaining('00:00 – 01:40 · about 2'), findsOneWidget,
        reason: 'the size it will be, compressed: about 20 MB');
    await tester.tap(find.bySemanticsLabel('Send'));
    await tester.pumpAndSettle();
    expect(popped.single!.trims, isEmpty,
        reason: 'untouched: videoToSend sends the first part that fits');
  });

  test('the crop frame stays inside the photo, square when it must be', () {
    const box = Size(300, 200);
    const all = Rect.fromLTRB(0, 0, 300, 200);
    // the bottom right corner pulled past the edge stops at it
    expect(dragCrop(all, 2, const Offset(50, 50), box), all);
    // the top left pushed in; square keeps the bottom right put
    expect(
        dragCrop(const Rect.fromLTRB(50, 0, 250, 200), 0,
            const Offset(30, 10), box,
            square: true),
        const Rect.fromLTRB(80, 30, 250, 200));
    // never smaller than the minimum
    expect(dragCrop(all, 0, const Offset(400, 400), box, min: 48).size,
        const Size(48, 48));
    // moved whole, it stays inside
    expect(moveCrop(const Rect.fromLTRB(0, 0, 100, 100),
            const Offset(500, -20), box),
        const Rect.fromLTRB(200, 0, 300, 100));
  });

  testWidgets('cancel pops null so nothing is sent', (tester) async {
    final popped = await _open(tester, pdf);
    await tester.tap(find.byTooltip('Cancel'));
    await tester.pumpAndSettle();
    expect(popped, [null]);
  });
}

/// A 1x1 PNG, for a video's first frame.
const _png = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk'
    'YPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==';
