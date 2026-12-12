import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vartalap/widgets/asset_image.dart';

import '../fake_asset_cache.dart';

/// Bytes already in the cache's memory, as after a first download.
class _Warm extends FakeAssetCache {
  _Warm(super.blobs);

  @override
  Uint8List? peek(String uri) => blobs[uri];
}

void main() {
  // A parent rebuild (a chat list emission, a keystroke) must never show
  // the placeholder for a frame: that was the avatar and photo flicker.
  Widget view(FakeAssetCache cache, int rebuild) => MaterialApp(
        home: Column(children: [
          Text('rebuild $rebuild'),
          SizedBox.square(
            dimension: 10,
            child: AssetImageView(
              uri: 'f1',
              cache: cache,
              placeholder: const Text('placeholder'),
            ),
          ),
        ]),
      );

  /// Decodes [png] for real (fake async never does), as the phone would
  /// in the frames after the first.
  Future<void> decode(WidgetTester tester) async {
    await tester.runAsync(() => precacheImage(
        MemoryImage(onePixelPng), tester.element(find.byType(Image))));
    await tester.pump();
  }

  testWidgets('the placeholder until decoded, never a blank box; then the '
      'image on every rebuild', (tester) async {
    final cache = _Warm({'f1': onePixelPng});
    await tester.pumpWidget(view(cache, 0));
    // A bare Image painted nothing here: the blank flash between the
    // placeholder and the photo.
    expect(find.text('placeholder'), findsOneWidget);
    await decode(tester);
    expect(find.text('placeholder'), findsNothing);
    expect(find.byType(RawImage), findsOneWidget);
    await tester.pumpWidget(view(cache, 1));
    expect(find.text('placeholder'), findsNothing);
  });

  testWidgets('once loaded, a rebuild keeps the image while it asks again',
      (tester) async {
    final cache = FakeAssetCache({'f1': onePixelPng});
    await tester.pumpWidget(view(cache, 0));
    expect(find.text('placeholder'), findsOneWidget);
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsOneWidget);
    await decode(tester);
    await tester.pumpWidget(view(cache, 1));
    expect(find.text('placeholder'), findsNothing);
  });

  test('bytes read out of a message again are one image, not a new one', () {
    // equal, not identical: what each rebuild's protobuf parse gives
    final a = IdMemoryImage('f1', Uint8List.fromList(onePixelPng));
    final b = IdMemoryImage('f1', Uint8List.fromList(onePixelPng));
    expect(a, b);
    expect(a.hashCode, b.hashCode);
    expect(a == IdMemoryImage('f2', a.bytes), isFalse);
    // what a plain MemoryImage did: a new decode and cache entry each time
    expect(MemoryImage(a.bytes) == MemoryImage(b.bytes), isFalse);
  });
}
