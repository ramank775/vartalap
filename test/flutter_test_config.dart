import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vartalap/services/asset_cache.dart';
import 'package:vartalap/widgets/location_map.dart';

/// Runs before every test file under test/: maps draw a blank layer in
/// place of OpenStreetMap's tiles, so no test touches the network; media
/// lives in a temp folder, as there is no phone to ask for one.
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  mapTiles = () => const SizedBox.shrink(key: Key('map-tiles'));
  final assets = Directory.systemTemp.createTempSync('vartalap_assets');
  AssetCache.dirProvider = () async => assets;
  await testMain();
  tearDownAll(() => assets.deleteSync(recursive: true));
}
