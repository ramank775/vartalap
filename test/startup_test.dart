/// The app's own start (`initializeApp`, then [App]) on a phone that is
/// signed in: it always gets to a first screen. A tester's phone sat on
/// the launch screen until its process was killed (decisions 375-377).
library vartalap.startup_test;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:unifiedpush_android/unifiedpush_android.dart';
import 'package:vartalap/main.dart';
import 'package:vartalap/screens/login/push_onboarding.dart';
import 'package:vartalap/services/account_db.dart';
import 'package:vartalap/services/crash_reports.dart';
import 'package:vartalap/services/push_service.dart';
import 'package:vartalap/services/tester_log.dart';
import 'package:vartalap_store/vartalap_store.dart';

const alice = 'a11ce0001';
const bob = 'b0b000002';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late _SilentServer server;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('vartalap_startup');
    HttpOverrides.global = null; // the test's own answers 400 to everything
    server = await _SilentServer.start();
    UnifiedPushAndroid.registerWith();
    PackageInfo.setMockInitialValues(
        appName: 'Vartalap',
        packageName: 'com.one9x.vartalap',
        version: '1.0.0',
        buildNumber: '1',
        buildSignature: '');
    SharedPreferences.setMockInitialValues(
        {kPushChoiceKey: kPushChoiceGoogle, kPushPromptSeenKey: true});
    FlutterSecureStorage.setMockInitialValues({
      'v3.accesskey': 'key',
      'v3.refreshToken': 'refresh',
      'v3.user_id': alice,
      'v3.deviceId': 'device-test',
      'v3.username': 'alice',
    });
    // Set, they are not installed over the test's own error handlers.
    CrashReports.instance = CrashReports(dir, build: '1.0.0+1');
    TesterLog.instance = TesterLog(dir);

    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    void channel(String name, Object? Function(MethodCall) answer) {
      final c = MethodChannel(name);
      messenger.setMockMethodCallHandler(c, (call) async => answer(call));
      addTearDown(() => messenger.setMockMethodCallHandler(c, null));
    }

    channel('plugins.flutter.io/path_provider', (_) => dir.path);
    channel('dev.fluttercommunity.plus/connectivity', (_) => ['wifi']);
    channel('dev.fluttercommunity.plus/connectivity_status', (_) => null);
    channel(
        'vartalap/push',
        (call) => switch (call.method) {
              'googleAvailable' => true,
              'googleToken' => 'token',
              _ => null,
            });
    channel('org.unifiedpush.flutter.connector.PLUGIN_CHANNEL',
        (call) => call.method == 'getDistributors' ? <String>[] : true);
  });

  tearDown(() {
    CrashReports.instance = null;
    TesterLog.instance = null;
    dir.deleteSync(recursive: true);
  });

  /// The account's database, as an earlier run left it.
  Future<ChatStore> database() =>
      ChatStore.open(path: accountDbPath(dir.path, alice), selfUserId: alice);

  Future<AppServices> start() => initializeApp(server: server.url).timeout(
      const Duration(seconds: 15),
      onTimeout: () => fail('the launch screen is still up'));

  Future<void> stop(AppServices services) async {
    await server.stop();
    await services.closeAccount();
  }

  test('a server that never answers does not hold up the first screen',
      () async {
    await (await database()).close();
    // Something to send, which needs the other phone's keys first.
    var services = await start();
    final chat = await services.chatService.startDirectMessage(
        localUserId: alice, peerUserId: bob, peerName: 'Bob');
    await services.chatService
        .sendMessage(channelId: chat, body: 'hi', authorUserId: alice);
    await stop(services);

    server = await _SilentServer.start();
    services = await start();
    expect(services.store, isNotNull, reason: 'the chats are open');
    expect(services.pushService.state.value, PushState.unknown,
        reason: 'the push registration still waits for its answer');
    await stop(services);
  });

  testWidgets('a database another engine holds: the app says so, and Try '
      'again opens the chats', (tester) async {
    late AppServices services;
    late Database other;
    await tester.runAsync(() async {
      await (await database()).close();
      other = await databaseFactoryFfi.openDatabase(
          accountDbPath(dir.path, alice),
          options: OpenDatabaseOptions(singleInstance: false));
      await other.execute('BEGIN EXCLUSIVE');
      services = await start();
    });
    await tester.pumpWidget(App(services: services));
    expect(find.text('Your chats are still busy'), findsOneWidget);
    expect(find.text('Report'), findsOneWidget);

    await tester.runAsync(() async {
      await other.execute('ROLLBACK');
      await other.close();
      await services.retryAccount();
    });
    expect(services.openFailed.value, isNull);
    expect(services.store, isNotNull);
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() => stop(services));
  });
}

/// A server that takes every connection and never answers, on this
/// computer: no test may reach the real one.
class _SilentServer {
  _SilentServer._(this._listening);

  final ServerSocket _listening;
  final _held = <Socket>[];

  Uri get url => Uri.parse('http://127.0.0.1:${_listening.port}');

  static Future<_SilentServer> start() async {
    final server = _SilentServer._(
        await ServerSocket.bind(InternetAddress.loopbackIPv4, 0));
    server._listening.listen((socket) {
      server._held.add(socket);
      socket.listen((_) {}, onError: (_) {});
    });
    return server;
  }

  Future<void> stop() async {
    await _listening.close();
    for (final socket in _held) {
      socket.destroy();
    }
    _held.clear();
  }
}
