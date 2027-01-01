/// The app's end of a push wake without Flutter (lib/services/native_wake.dart),
/// and that NativeWake.kt, which no test runs, reads what the app writes.
library vartalap.services.native_wake_test;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vartalap/services/asset_cache.dart';
import 'package:vartalap/services/chat_service.dart';
import 'package:vartalap/services/native_wake.dart';
import 'package:vartalap/services/notifications.dart';
import 'package:vartalap/services/tester_log.dart';

void main() {
  final kotlin = File('android/app/src/main/kotlin/com/one9x/vartalap/'
          'NativeWake.kt')
      .readAsStringSync();

  test('Kotlin knows the settings by the names Dart gives them', () {
    for (final key in [
      kNativeWakeKey,
      kNativeWakeOffKey,
      kReadReceiptsPrefKey,
      kMediaVisibilityPrefKey,
      MessageNotifications.keyNotified,
      TesterLog.prefKey,
    ]) {
      expect(kotlin, contains('"flutter.$key"'));
    }
    expect(chatMediaVisibilityKey('c'), '$kMediaVisibilityPrefKey.c');
    expect(kotlin, contains('"flutter.$kMediaVisibilityPrefKey.\$'));
    final auth = File('lib/services/auth_service.dart').readAsStringSync();
    final keys = File('lib/services/e2ee_account.dart').readAsStringSync();
    for (final key in [
      'v3.user_id',
      'v3.accesskey',
      'v3.deviceId',
      'v3.attestJwt'
    ]) {
      expect(auth, contains("'$key'"));
      expect(kotlin, contains('"$key"'));
    }
    expect(keys, contains(r"'v3.e2ee.wrappingKey.$accountId'"));
    expect(kotlin, contains(r'"v3.e2ee.wrappingKey.$user"'));
  });

  test('what it is told, and that signing out takes it back', () async {
    SharedPreferences.setMockInitialValues({});
    await allowNativeWake(
        userId: 'a00000001',
        dbPath: '/d/a.db',
        assets: '/d/assets',
        api: Uri.parse('https://chat.example.org'),
        ws: Uri.parse('wss://chat.example.org/wss'),
        build: 109);
    final prefs = await SharedPreferences.getInstance();
    final told = jsonDecode(prefs.getString(kNativeWakeKey)!) as Map;
    expect(told['url'], 'https://chat.example.org');
    expect(told['ops'], 'https://chat.example.org/wss/ops');
    // the plugin converts everything it holds if these ever differ
    expect(told['storage'], const AndroidOptions(resetOnError: false).toMap());
    for (final key in told.keys) {
      expect(kotlin, contains('"$key"'));
    }
    await forbidNativeWake();
    expect(prefs.getString(kNativeWakeKey), isNull);
  });
}
