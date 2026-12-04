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

  testWidgets('bytes in memory paint on the first frame and every rebuild',
      (tester) async {
    final cache = _Warm({'f1': onePixelPng});
    await tester.pumpWidget(view(cache, 0));
    expect(find.text('placeholder'), findsNothing);
    expect(find.byType(Image), findsOneWidget);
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
    await tester.pumpWidget(view(cache, 1));
    expect(find.text('placeholder'), findsNothing);
  });
}
