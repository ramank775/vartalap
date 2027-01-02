/// A push that finds the app closed is dealt with by Kotlin and the core in
/// Rust, without starting Flutter (NativeWake.kt, packages/vartalap_core).
/// What it cannot do, and any fault, still comes to `initializeApp(background:
/// true)`. This is the app's end of it: where its things are, the switch back,
/// and what a wake leaves for it.
library vartalap.services.native_wake;

import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vartalap/services/asset_cache.dart';
import 'package:vartalap_proto/vartalap_proto.dart' as pb;
import 'package:vartalap_store/vartalap_store.dart';

/// SharedPreferences: what NativeWake.kt needs to know. Without it, it leaves
/// every wake to the app. No secrets: those it reads from secure storage.
const kNativeWakeKey = 'v3.native_wake';

/// The switch back, in Tester mode: true leaves every wake to the app.
const kNativeWakeOffKey = 'v3.native_wake.off';

/// [userId]'s account is open in the app, so it can be opened without it.
Future<void> allowNativeWake({
  required String userId,
  required String dbPath,
  required String assets,
  required Uri api,
  required int build,
}) async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.setString(
      kNativeWakeKey,
      jsonEncode({
        'user': userId,
        'db': dbPath,
        'assets': assets,
        'url': api.origin,
        'build': '$build',
        'storage': const AndroidOptions(resetOnError: false).toMap(),
      }));
}

/// Signed out. What its last connection to the server left behind goes too
/// (rust/vartalap/src/online.rs), if [store] is still open.
Future<void> forbidNativeWake([ChatStore? store]) async {
  await (await SharedPreferences.getInstance()).remove(kNativeWakeKey);
  await store?.db.delete('e2ee_records', where: "namespace = 'https'");
}

/// [stored] runs when a wake or a notification's button has stored something
/// beside the running app: its screens have read the database already. [act]: a
/// notification's button while the app is on screen; false if it cannot.
void onNativeWake({
  required void Function() stored,
  required bool Function(String action, String channelId, String? input) act,
}) =>
    const MethodChannel('vartalap/wake').setMethodCallHandler((call) async {
      if (call.method == 'stored') stored();
      if (call.method != 'act') return null;
      final [action as String, channelId as String, input as String?] =
          call.arguments as List;
      return act(action, channelId, input);
    });

/// The photos and videos a wake brought, `--gallery=[[chat, message], …]` among
/// the engine's arguments: into the gallery, as Media visibility says.
Future<void> showWakesMedia(List<String> args, ChatStore? store) async {
  const flag = '--gallery=';
  final given = args.where((a) => a.startsWith(flag)).firstOrNull;
  final cache = AssetCache.instance;
  if (given == null || store == null || cache == null) return;
  for (final item in jsonDecode(given.substring(flag.length)) as List) {
    final [channel as String, message as String] = item as List;
    final attachments = (await store.fetchMessage(message))?.attachments;
    if (attachments == null) continue;
    await showInGallery(cache, channel, pb.ChatPayload.fromBuffer(attachments));
  }
}
