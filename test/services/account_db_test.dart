/// One local database per account (AUTH_CONTRACT §8.4): the file naming
/// and moves in `account_db.dart`, and the swap `AppServices` makes at
/// login and logout.
library vartalap.services.account_db_test;

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:vartalap/main.dart';
import 'package:vartalap/services/account_db.dart';
import 'package:vartalap/services/auth_service.dart';
import 'package:vartalap/services/notifications.dart';
import 'package:vartalap/services/push_service.dart';
import 'package:vartalap_store/vartalap_store.dart';
import 'package:vartalap_transport/vartalap_transport.dart';

import '../../tools/mock_server.dart';
import '../fake_unified_push.dart';

const alice = 'a11ce0001';
const bob = 'b0b000002';

void main() {
  // The file moves are about files, so a scratch dir with placeholder
  // files — no SQLite ever opens one.
  late Directory dir;
  setUp(() async =>
      dir = await Directory.systemTemp.createTemp('vartalap_accounts'));
  tearDown(() => dir.delete(recursive: true));

  Set<String> files() =>
      dir.listSync().map((f) => f.uri.pathSegments.last).toSet();
  void touch(String name) => File('${dir.path}/$name').writeAsStringSync('');

  group('account files', () {
    test('one file per user_id, which cannot leave the dir', () {
      expect(accountDbPath('/d', alice), '/d/vartalap_v3_a11ce0001.db');
      expect(accountDbPath('/d', '../x'), '/d/vartalap_v3____x.db');
    });

    test('the legacy file and its siblings become the restored user\'s',
        () async {
      touch('vartalap_v3.db');
      touch('vartalap_v3.db-wal');
      await migrateLegacyDb(dir.path, alice);
      expect(files(), {'vartalap_v3_$alice.db', 'vartalap_v3_$alice.db-wal'});
    });

    test('with no one signed in the legacy file is deleted', () async {
      touch('vartalap_v3.db');
      touch('vartalap_v3.db-shm');
      await migrateLegacyDb(dir.path, null);
      expect(files(), isEmpty);
    });

    test('nothing to migrate is not an error', () async {
      await migrateLegacyDb(dir.path, alice);
      expect(files(), isEmpty);
    });

    test('deleting an account removes its file and siblings only', () async {
      touch('vartalap_v3_$alice.db');
      touch('vartalap_v3_$alice.db-wal');
      touch('vartalap_v3_$bob.db');
      await deleteAccountDb(dir.path, alice);
      expect(files(), {'vartalap_v3_$bob.db'});
    });
  });

  group('AppServices accounts', () {
    late AppServices services;
    late InMemorySecureStorage storage;
    // Each account's database is a `memdb` one named by its path, which
    // every connection in the process shares; the keeper connection holds
    // it across the close and reopen a logout and a later login make, as
    // the file would. The empty file at the path stands in for that file
    // (and spares sqflite creating a parent dir for the URI).
    final keepers = <String, Database>{};
    final opened = <String>[];
    Object? openError;
    var unreadable = false; // opens, and then every query fails

    AppServices build(Uri api, {Transport? opTransport}) {
      final client = AuthClient(baseUrl: api)..setDeviceId('device-test');
      storage = InMemorySecureStorage();
      return AppServices(
        authClient: client,
        authService: AuthService(client: client, storage: storage),
        wsTransport:
            WsTransport(endpoint: Uri.parse('ws://127.0.0.1:9'), auth: client),
        restTransport: RestTransport(baseUrl: client.baseUrl, auth: client),
        opTransport: opTransport,
        pushService: PushService(authClient: client),
        notifications: MessageNotifications(
            store: () => services.store, selfUserId: () => null),
        consentAccepted: true,
        pushPromptSeen: true,
        dbDir: dir.path,
        openDb: (path, userId) async {
          if (openError case final error?) throw error;
          opened.add(path);
          File(path).createSync();
          final uri = 'file:$path?vfs=memdb';
          keepers[path] ??= await databaseFactoryFfi.openDatabase(uri,
              options: OpenDatabaseOptions(singleInstance: false));
          final store = await ChatStore.open(path: uri, selfUserId: userId);
          if (unreadable) await store.close();
          return store;
        },
      );
    }

    setUp(() => services = build(Uri.parse('http://127.0.0.1:9')));

    tearDown(() async {
      await services.closeAccount();
      for (final k in keepers.values) {
        await k.close();
      }
      keepers.clear();
      opened.clear();
    });

    Future<void> addContact() => services.store!
        .upsertContact(userId: 'c0ffee003', username: 'carol', nowMs: 1);
    Future<List<String?>> contacts() async =>
        (await services.store!.fetchContacts()).map((c) => c.username).toList();

    test('logout keeps the store; the same user finds it again', () async {
      await services.openAccount(alice, adoptGroups: false);
      await addContact();
      final first = services.store!;

      await services.closeAccount();
      expect(first.db.isOpen, isFalse);
      expect([services.store, services.scheduler, services.inboundReceiver],
          everyElement(isNull),
          reason: 'nothing is left to write to the closed store');
      expect(services.cryptoRecords, isNull);
      expect(files(), {'vartalap_v3_$alice.db'});

      await services.openAccount(alice, adoptGroups: false);
      expect(await contacts(), ['carol']);
      expect(opened, everyElement(accountDbPath(dir.path, alice)));
    });

    test('a signup learns who it is connected with once it has a username',
        () async {
      // The server refuses the question while the username is unset, which
      // is when the account opens. Never asked again, every contact looked
      // connected: a composer whose messages failed, until a restart.
      final mock = await MockServer.start();
      addTearDown(mock.stop);
      services = build(mock.apiUrl);
      final auth = services.authService..onLogin = services.openAccount;
      await auth.sendOtp('+919000000009');
      await auth.verifyOtp('+919000000009', devOtpCode);
      int asked() => mock.requests
          .where((r) => r.path == '/v3.0/channels/connections')
          .length;
      Future<PeerLink> link() => services.chatService.watchPeerLink(bob).first;
      expect(auth.username, isNull);
      expect((await link()).connected, isTrue, reason: 'nothing known yet');

      await auth.setUsername('new_user');
      await services.mirrorServer(ifMissing: true);
      expect((await link()).connected, isFalse,
          reason: 'the chat shows Send invite, not a composer');

      final before = asked();
      await services.mirrorServer(ifMissing: true);
      expect(asked(), before, reason: 'a reconnect does not ask again');
    });

    test('a wake repeats a receipt that was cut off, before it ends', () async {
      // It used to end at once and leave the repeat, due in a second, to a
      // job or the next push: a tick 9 s late in a tester's log.
      final cutOnce = _CutOnce();
      services = build(Uri.parse('http://127.0.0.1:9'), opTransport: cutOnce);
      await services.openAccount(alice, adoptGroups: false);
      final now = DateTime.now().millisecondsSinceEpoch;
      await services.store!.enqueueOutboundOp(OutboundOpRow(
        opId: 'receipt-1',
        transport: OpTransport.ws,
        kind: OpKind.chatPayload,
        restMethod: null,
        restPath: null,
        resourceId: 'c-1',
        payload: const [1],
        sealedPayload: const [2],
        status: OpStatus.pending,
        attempts: 0,
        nextRetryAt: now,
        dispatchedAt: null,
        lastError: null,
        acknowledgedAt: null,
        createdAt: now,
        targetMessageId: null,
        targetChannelId: 'c-1',
      ));
      final took = Stopwatch()..start();
      expect(await services.sendQueued(scheduleRest: false), isTrue);
      expect(cutOnce.sent, ['receipt-1', 'receipt-1']);
      expect(took.elapsed, lessThan(const Duration(seconds: 4)));
    });

    test('the timed-message sweeper runs once an account is open', () async {
      // Decision 222: opening an account rebuilds the inbound receiver right
      // after starting the sweeper; the rebuild must not stop it.
      await services.openAccount(alice, adoptGroups: false);
      expect(services.chatService.expiryRunning, isTrue);
    });

    test('another user gets an empty store of their own', () async {
      await services.openAccount(alice, adoptGroups: false);
      await addContact();
      await services.closeAccount();

      await services.openAccount(bob, adoptGroups: false);
      expect(await contacts(), isEmpty);
      expect(opened.last, accountDbPath(dir.path, bob));
    });

    test('a lost crypto key locks the account instead of crashing; reset '
        'starts encryption over and keeps the chats', () async {
      await services.openAccount(alice, adoptGroups: false);
      await addContact();
      await services.closeAccount();
      // The keystore lost the wrapping key (or cannot read it).
      await storage.delete(key: 'v3.e2ee.wrappingKey.$alice');

      await services.openAccount(alice, adoptGroups: false);
      expect(services.cryptoLocked.value, alice);
      expect([services.store, services.scheduler, services.inboundReceiver],
          everyElement(isNull),
          reason: 'nothing reads or writes the locked account');

      await services.retryAccount();
      expect(services.cryptoLocked.value, alice, reason: 'still no key');

      await services.resetCrypto();
      expect(services.cryptoLocked.value, isNull);
      expect(services.cryptoRecords, isNotNull);
      expect(await storage.read(key: 'v3.e2ee.wrappingKey.$alice'), isNotNull);
      expect(await contacts(), ['carol']);
    });

    test('a database that will not open is said so, and Try again opens it',
        () async {
      openError = StateError('database is locked');
      await expectLater(services.openAccount(alice, adoptGroups: false),
          throwsStateError);
      expect(services.openFailed.value?.userId, alice);
      await services.retryAccount();
      expect(services.openFailed.value?.userId, alice,
          reason: 'still locked: the screen stays, nothing is thrown');
      expect(services.cryptoLocked.value, isNull,
          reason: 'its keys are fine: no offer to reset them');

      openError = null;
      final whenCleared = <ChatStore?>[];
      services.openFailed.addListener(() => whenCleared.add(services.store));
      await services.retryAccount();
      expect(services.openFailed.value, isNull);
      expect(whenCleared, [isNotNull],
          reason: 'the chat list is built the moment this clears');
    });

    test('a database error while the keys are read is not a lost key',
        () async {
      unreadable = true;
      await expectLater(services.openAccount(alice, adoptGroups: false),
          throwsA(isA<DatabaseException>()));
      expect(services.cryptoLocked.value, isNull,
          reason: 'resetting encryption would be offered for nothing');
      expect(services.openFailed.value?.userId, alice);

      unreadable = false;
      await services.retryAccount();
      expect(services.openFailed.value, isNull);
    });

    test('deleting the account erases its file', () async {
      await services.openAccount(alice, adoptGroups: false);
      touch('vartalap_v3_$alice.db-wal');
      touch('vartalap_v3_$bob.db');

      await services.closeAccount(erase: true);
      expect(files(), {'vartalap_v3_$bob.db'});
    });
  });
}

/// The first send loses its connection, the next is taken.
class _CutOnce implements Transport {
  final sent = <String>[];
  final _acks = StreamController<AckFrame>.broadcast();

  @override
  Stream<AckFrame> get acks => _acks.stream;
  @override
  Stream<TransportState> get state => const Stream.empty();
  @override
  TransportState get currentState => TransportState.connected;

  @override
  Future<void> send(OutboundFrame frame) async {
    for (final op in frame.ops) {
      sent.add(op.opId);
      final cut = sent.length == 1;
      Timer.run(() => _acks.add(AckFrame(
          opId: op.opId,
          outcome: cut
              ? const AckTransientReject(reason: 'network_error')
              : const AckSuccess(serverTimestampMs: 1))));
    }
  }
}
