/// The open app sends by way of the Rust core (packages/vartalap_core,
/// CoreSender): what Dart's own flows leave, in the database and at the server,
/// this must leave too; and what only an open app goes through. Needs
/// `cargo build --examples --lib` in packages/vartalap_core/rust.
library vartalap.services.rust_app_test;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:vartalap_core/vartalap_core.dart';
import 'package:vartalap_proto/vartalap_proto.dart' as pb;
import 'package:vartalap_store/vartalap_store.dart';
import 'package:vartalap_sync/vartalap_sync.dart';
// ignore: implementation_imports
import 'package:vartalap_transport/src/ws_transport.dart'
    show ackFrames, opBytes;
import 'package:vartalap_transport/vartalap_transport.dart';

import '../core_process.dart';
import 'two_phones.dart';

const alice = '0a11ce001', bob = '0b0b00002', carol = '0ca201004';
final dm = dmChannelId(alice, bob);

/// The app's socket to [server], which answers at once unless told otherwise.
class Line implements Transport {
  final Phone phone;
  final Server server;
  final _acks = StreamController<AckFrame>.broadcast();
  final _states = StreamController<TransportState>.broadcast();
  final _unacked = <String>{};

  /// The ops of each frame that went out.
  final sent = <List<String>>[];
  @override
  TransportState currentState;

  Line(this.phone, this.server, {bool up = true})
      : currentState =
            up ? TransportState.connected : TransportState.disconnected;

  @override
  Stream<AckFrame> get acks => _acks.stream;
  @override
  Stream<TransportState> get state => _states.stream;

  void connect() => _states.add(currentState = TransportState.connected);

  void cut() {
    _states.add(currentState = TransportState.disconnected);
    for (final id in _unacked) {
      _acks.add(AckFrame(
          opId: id,
          outcome: const AckTransientReject(
              serverRetryAfter: Duration.zero, reason: 'connection_lost')));
    }
    _unacked.clear();
  }

  @override
  Future<void> send(OutboundFrame frame) async {
    if (currentState != TransportState.connected) throw StateError('down');
    final ids = [for (final op in frame.ops) op.opId];
    sent.add(ids);
    _unacked.addAll(ids);
    final answer = server.handle(phone.user, 'POST', '/wss/ops',
        utf8.encode(jsonEncode({'frame': base64Encode(opBytes(frame))})));
    if (answer == null) return scheduleMicrotask(cut);
    final acks = answer.$1 == 401
        ? [
            for (final id in ids)
              AckFrame(opId: id, outcome: const AckAuthFailure())
          ]
        : ackFrames(pb.WsEnvelope.fromBuffer(base64Decode(
                (jsonDecode(utf8.decode(answer.$2)) as Map)['frame'] as String))
            .acks);
    for (final ack in acks) {
      _unacked.remove(ack.opId);
      _acks.add(ack);
    }
  }
}

/// [phone]'s app on screen: what `AppServices.openAccount` puts together to send.
class OpenApp {
  final Phone phone;
  final Server server;
  final Line line;
  final ChatStore store;
  final SyncScheduler scheduler;
  final CoreProcess? core;

  OpenApp._(this.phone, this.server, this.line, this.store, this.scheduler,
      this.core);

  static Future<OpenApp> start(Phone phone, Server server,
      {bool rust = true,
      bool up = true,
      String? path,
      AskCore Function(AskCore core)? broken}) async {
    final store = path == null
        ? phone.store
        : await ChatStore.open(path: path, selfUserId: phone.user);
    final line = Line(phone, server, up: up);
    final scheduler = SyncScheduler(
        store: store,
        wsTransport: line,
        restTransport: Wire(),
        backoff: const FixedBackoff(Duration(milliseconds: 10)),
        clock: phone.clock)
      ..selfUserId = phone.user
      ..seal = phone.crypto.seal;
    phone.crypto.tick = scheduler.tickSoon;
    phone.wire.to = line;
    CoreProcess? core;
    if (rust) {
      core = await CoreProcess.open(
          db: path ?? phone.path,
          user: phone.user,
          device: phone.device,
          key: phone.key);
      scheduler.sendBy(
          Future.value(broken == null ? core.ask : broken(core.ask)),
          (path, body) async => server.handle(
              phone.user,
              body == null ? 'GET' : 'POST',
              path,
              utf8.encode(body ?? '')) ??
              (throw const SocketException('no answer')));
    }
    await scheduler.start();
    return OpenApp._(phone, server, line, store, scheduler, core);
  }

  /// Until [done]. What waits for its time gets it after a while.
  Future<void> until(FutureOr<bool> Function() done, String what) async {
    for (var i = 0; i < 600; i++) {
      if (await done()) return;
      if (i > 20) {
        phone.clock.advance(const Duration(milliseconds: 500));
        scheduler.tickSoon();
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    fail('$what: ${await store.db.query('outbound_ops')}');
  }

  Future<void> allSent() =>
      until(() async => !await store.hasUnsentOps(), 'not all of it went');

  Future<void> close() async {
    await scheduler.stop();
    await core?.close();
    phone.wire.to = null;
    if (!identical(store, phone.store)) await store.close();
  }
}

void main() {
  sqfliteFfiInit();

  late Directory dir;
  late FakeClock clock;
  late Server server;
  final phones = <Phone>[];
  Future<Phone> phone(String user, int n) async {
    final it = await Phone.on(
        dir,
        user,
        '0190aaaa-0000-4000-8000-${n.toRadixString(16).padLeft(12, '0')}',
        clock);
    phones.add(it);
    server.devices[user] = it.device;
    return it;
  }

  Future<void> groupOf(List<Phone> members,
      {List<String> and = const []}) async {
    final all = [for (final p in members) p.user, ...and];
    server.groups[kGroup] = {
      'name': 'Trip',
      'members': all,
      'roles': {all.first: 'owner'},
      'created_at': 1,
    };
    for (final p in members) {
      await p.group(all);
    }
  }

  late Phone a, b;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('rust_app');
    clock = FakeClock(kStart);
    server = Server(clock);
    published.clear();
    a = await phone(alice, 1);
    b = await phone(bob, 2);
    await a.dm(bob);
    await b.dm(alice);
  });
  tearDown(() async {
    for (final p in phones) {
      await p.close();
    }
    phones.clear();
    await dir.delete(recursive: true);
  });

  Future<List<String?>> texts(Phone phone, String channel) async => [
        for (final m
            in (await phone.store.fetchChannelMessages(channel)).reversed)
          m.body
      ];

  Future<MessageState> stateOf(String id, [Phone? phone]) async =>
      (await (phone ?? a).store.fetchMessage(id))!.state;

  /// [a]'s app is opened, sends all there is, and is closed: by Rust on a copy
  /// of its database and of the server, then by Dart.
  Future<void> sameSend() async {
    final copy = '${a.path}.app';
    if (File(copy).existsSync()) File(copy).deleteSync();
    await a.store.db.execute('VACUUM INTO ?', [copy]);
    final other = Server.copy(server);
    final now = clock.nowMs();
    final app = await OpenApp.start(a, other, path: copy);
    await app.allSent();
    final got = await Phone.tables(app.store.db);
    await app.close();
    clock.advance(Duration(milliseconds: now - clock.nowMs()));
    final dart = await OpenApp.start(a, server, rust: false);
    await dart.allSent();
    await dart.close();
    expect(rowsApart(got, await Phone.tables(a.store.db), now), isEmpty,
        reason: 'the database');
    expect(rowsApart(sentOf(other), sentOf(server), now), isEmpty,
        reason: 'what the server has');
  }

  group('as Dart sends it:', () {
    test('first messages, edits, a reaction, a delete', () async {
      await a.write(dm, 'hello');
      await a.write(dm, 'again');
      await sameSend();
      final [first, second] =
          (await a.store.fetchChannelMessages(dm)).reversed.toList();
      await a.chat.editMessage(
          channelId: dm, messageId: first.messageId, newBody: 'hello you');
      await a.chat.reactToMessage(
          channelId: dm,
          messageId: first.messageId,
          userId: alice,
          emoji: '👍',
          add: true);
      await a.chat.deleteMessage(messageId: second.messageId);
      await a.chat.commitDelete(channelId: dm, messageId: second.messageId);
      await sameSend();
      await b.wakeDart(server);
      expect(await texts(b, dm), ['hello you', null]);
    }, skip: skipCore);

    test('a group, one of it without keys', () async {
      final c = await phone(carol, 3);
      await groupOf([a, b, c], and: ['0da7e0005']);
      await a.write(kGroup, 'hello all');
      await a.write(kGroup, 'and more');
      await sameSend();
      for (final p in [b, c]) {
        await p.wakeDart(server);
        expect(await texts(p, kGroup), ['hello all', 'and more']);
      }
    }, skip: skipCore);

    test('what the server refuses', () async {
      await a.write(dm, 'first');
      await sameSend();
      await a.write(dm, 'no');
      server.faults.add(Fault.refused);
      await sameSend();
      expect((await a.store.fetchChannelMessages(dm)).first.state,
          MessageState.rejected);
    }, skip: skipCore);
  });

  test('written while the app is open: sent at once, and its chats hear of it',
      () async {
    final app = await OpenApp.start(a, server);
    final heard = <String>{};
    final sub = a.store.tableChanges.listen(heard.addAll);
    final id = await a.write(dm, 'hello');
    app.scheduler.tickSoon();
    await app.allSent();
    expect(await stateOf(id), MessageState.sent);
    expect(heard, containsAll(['messages', 'channels', 'outbound_ops']));
    await sub.cancel();
    await app.close();
    await b.wakeDart(server);
    expect(await texts(b, dm), ['hello']);
  }, skip: skipCore);

  test('sixty in one chat and a few in another keep their order', () async {
    final c = await phone(carol, 3);
    await groupOf([a, b, c]);
    final app = await OpenApp.start(a, server);
    final want = [for (var i = 0; i < 60; i++) 'line $i'];
    for (final text in want) {
      await a.write(dm, text);
      if (text.endsWith('0')) await a.write(kGroup, text);
      app.scheduler.tickSoon();
    }
    await app.allSent();
    await app.close();
    await b.wakeDart(server);
    expect(await texts(b, dm), want);
    expect(await texts(b, kGroup), want.where((t) => t.endsWith('0')));
  }, skip: skipCore);

  test('without a connection it waits, and costs no try', () async {
    final app = await OpenApp.start(a, server, up: false);
    final id = await a.write(dm, 'hello');
    for (var i = 0; i < 5; i++) {
      app.scheduler.tickSoon();
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(server.asked, isEmpty);
    expect((await a.rows('outbound_ops')).single['attempts'], 0);
    expect(await stateOf(id), MessageState.pending);
    app.line.connect();
    await app.allSent();
    await app.close();
    await b.wakeDart(server);
    expect(await texts(b, dm), ['hello']);
  }, skip: skipCore);

  for (final fault in [Fault.lost, Fault.cut]) {
    test('the connection breaks (${fault.name}): again on the next, once there',
        () async {
      final app = await OpenApp.start(a, server);
      await a.write(dm, 'first');
      app.scheduler.tickSoon();
      await app.allSent();
      server.faults.add(fault);
      await a.write(dm, 'hello');
      app.scheduler.tickSoon();
      await app.until(
          () => app.line.currentState == TransportState.disconnected, 'no cut');
      await app.until(
          () async =>
              (await a.rows('outbound_ops')).single['status'] == 'retrying',
          'not handed back');
      app.line.connect();
      await app.allSent();
      expect(app.line.sent[2], app.line.sent[1], reason: 'the same op');
      await app.close();
      await b.wakeDart(server);
      expect(await texts(b, dm), ['first', 'hello']);
    }, skip: skipCore);
  }

  test('a group whose keys were cut off gets them again', () async {
    await groupOf([a, b]);
    final app = await OpenApp.start(a, server);
    await a.write(kGroup, 'hello all');
    // the two questions for the keys go well
    server.faults.addAll([null, null, Fault.lost]);
    app.scheduler.tickSoon();
    await app.until(
        () => app.line.currentState == TransportState.disconnected, 'no cut');
    app.line.connect();
    await app.allSent();
    await a.write(kGroup, 'and more');
    app.scheduler.tickSoon();
    await app.allSent();
    expect(server.asked.last, 'POST 1', reason: 'b has the key by now');
    await app.close();
    await b.wakeDart(server);
    expect(await texts(b, kGroup), ['hello all', 'and more']);
  }, skip: skipCore);

  test('no answer about the keys: asked for again; the rest does not wait',
      () async {
    final app = await OpenApp.start(a, server);
    await a.write(dm, 'first');
    app.scheduler.tickSoon();
    await app.allSent();
    final c = await phone(carol, 3);
    final other = dmChannelId(alice, carol);
    await a.dm(carol);
    await c.dm(alice);
    server.faults.add(Fault.lost);
    await a.write(other, 'hi carol');
    app.scheduler.tickSoon();
    await app.until(() => server.asked.contains('lost'), 'never asked');
    final id = await a.write(dm, 'second');
    app.scheduler.tickSoon();
    await app.until(
        () async => await stateOf(id) == MessageState.sent, 'held up');
    await app.allSent();
    await app.close();
    await c.wakeDart(server);
    expect(await texts(c, other), ['hi carol']);
  }, skip: skipCore);

  test('signed out: nothing more goes until signed in again', () async {
    final app = await OpenApp.start(a, server);
    await a.write(dm, 'first');
    app.scheduler.tickSoon();
    await app.allSent();
    var told = 0;
    final sub = app.scheduler.authFailures.listen((_) => told++);
    server.faults.add(Fault.signedOut);
    final id = await a.write(dm, 'hello');
    app.scheduler.tickSoon();
    await app.until(() => told > 0, 'the app was not told');
    final frames = app.line.sent.length;
    for (var i = 0; i < 5; i++) {
      app.scheduler.tickSoon();
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect((app.line.sent.length, told), (frames, 1));
    app.scheduler.resumeAfterAuthRefresh();
    await app.allSent();
    expect(await stateOf(id), MessageState.sent);
    await sub.cancel();
    await app.close();
  }, skip: skipCore);

  test('notes to oneself need no connection', () async {
    final notes = dmChannelId(alice, alice);
    await a.store.insertChannel(
        channelId: notes, kind: 'one_to_one', ownerUserId: alice, createdAt: 1);
    await a.store.insertChannelMember(
        channelId: notes, userId: alice, role: 'owner', joinedAt: 1);
    final app = await OpenApp.start(a, server, up: false);
    final ids = [
      for (final text in ['milk', 'eggs']) await a.write(notes, text)
    ];
    app.scheduler.tickSoon();
    await app.until(() async => !await a.store.hasUnsentOps(), 'still there');
    for (final id in ids) {
      expect(await stateOf(id), MessageState.read);
    }
    expect(server.asked, isEmpty);
    await app.close();
  }, skip: skipCore);

  test('a notification\'s button at the same moment: each goes once', () async {
    await b.write(dm, 'hi');
    await b.wakeDart(server);
    await a.wakeDart(server);
    final app = await OpenApp.start(a, server);
    final want = {'from a button'};
    Future<void> writes() async {
      for (var i = 0; i < 20; i++) {
        want.add('line $i');
        await a.write(dm, 'line $i');
        app.scheduler.tickSoon();
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
    }

    final [_, wake as Wake] = await Future.wait<Object?>([
      writes(),
      a.wakeRust(server, channel: dm, reply: 'from a button'),
    ]);
    // what the other of the two has on its way is not its own to settle
    expect(wake.app, anyOf(isNull, 'something is still to be sent'));
    await app.allSent();
    await app.close();
    await b.wakeDart(server);
    final got = await texts(b, dm);
    expect(got.skip(1).toSet(), want);
    expect(got, hasLength(want.length + 1), reason: 'none twice');
    final lines = got.where((t) => t!.startsWith('line')).toList();
    expect(lines, [for (var i = 0; i < 20; i++) 'line $i']);
  }, skip: skipCore);

  test('one they could not open is sent again by the core', () async {
    final app = await OpenApp.start(a, server);
    await a.write(dm, 'first');
    app.scheduler.tickSoon();
    await app.allSent();
    await b.wakeDart(server);
    await b.lose('session');
    final id = await a.write(dm, 'second');
    app.scheduler.tickSoon();
    await app.allSent();
    await b.wakeDart(server); // asks for it
    await a.wakeRust(server); // and a's phone hears that
    app.scheduler.tickSoon();
    await app.allSent();
    await b.wakeDart(server);
    expect(await texts(b, dm), ['first', 'second']);
    expect(await stateOf(id), isNot(MessageState.rejected));
    await app.close();
  }, skip: skipCore);

  test('the app is closed with one on its way: the next start sends it',
      () async {
    final app = await OpenApp.start(a, server);
    server.faults.addAll([null, null, Fault.cut]);
    await a.write(dm, 'hello');
    app.scheduler.tickSoon();
    await app.until(() => app.line.sent.isNotEmpty, 'nothing went');
    await app.close();
    final next = await OpenApp.start(a, server);
    await next.allSent();
    await next.close();
    await b.wakeDart(server);
    expect(await texts(b, dm), ['hello']);
  }, skip: skipCore);

  test('typing is sealed by the core, and only for who can open it', () async {
    final app = await OpenApp.start(a, server);
    a.crypto.core = app.core!.ask;
    final typing = Uint8List.fromList(
        pb.ChatPayload(version: 1, type: pb.ChatPayloadType.TYPE_TYPING)
            .writeToBuffer());
    var n = 0;
    Future<Uint8List?> seal(String channel, String? peer) => a.crypto.sealTyping(
        opId: a.ids.next(nowMs: clock.nowMs() + n++),
        channelId: channel,
        peer: peer,
        payload: typing);
    await groupOf([a, b]);
    expect(await seal(dm, bob), isNull, reason: 'no session yet');
    expect(await seal(kGroup, null), isNull, reason: 'b has no key yet');
    await a.write(dm, 'hello');
    await a.write(kGroup, 'hello all');
    app.scheduler.tickSoon();
    await app.allSent();
    await b.wakeDart(server);
    for (final (channel, peer) in [(dm, bob), (kGroup, null)]) {
      final op = a.ids.next(nowMs: clock.nowMs() + 100 + n++);
      final sealed = await a.crypto.sealTyping(
          opId: op, channelId: channel, peer: peer, payload: typing);
      final opened = await b.crypto.open(InboundEnvelope(
          opId: op,
          channelId: channel,
          senderUserId: alice,
          senderDeviceId: a.device,
          peer: peer ?? '',
          payload: sealed!,
          ephemeral: true,
          serverTimestampMs: clock.nowMs()));
      expect(opened!.payload, typing, reason: channel);
    }
    a.crypto.core = null;
    await app.close();
  }, skip: skipCore);

  test('the core breaks: Dart goes on with what there is', () async {
    var fine = 2;
    final app = await OpenApp.start(a, server,
        broken: (core) => (what) =>
            fine-- > 0 ? core(what) : throw StateError('broken'));
    final id = await a.write(dm, 'hello');
    await app.until(
        () async => await stateOf(id) == MessageState.sent, 'not sent');
    await app.allSent();
    await app.close();
    await b.wakeDart(server);
    expect(await texts(b, dm), ['hello']);
  }, skip: skipCore);

  test('there is no core: Dart sends', () async {
    final line = Line(a, server);
    final scheduler = SyncScheduler(
        store: a.store,
        wsTransport: line,
        restTransport: Wire(),
        backoff: const FixedBackoff(Duration(milliseconds: 10)),
        clock: clock)
      ..selfUserId = alice
      ..seal = a.crypto.seal
      ..sendBy(
          Core.open(
                  db: a.path,
                  user: alice,
                  device: a.device,
                  key: a.key,
                  library: '/nowhere.so')
              .then((core) => core.ask),
          (_, __) => throw StateError('not asked'));
    await a.write(dm, 'hello');
    await scheduler.start();
    while (await a.store.hasUnsentOps()) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await scheduler.stop();
    await b.wakeDart(server);
    expect(await texts(b, dm), ['hello']);
  });

  group('in the app\'s own process', () {
    const library =
        'packages/vartalap_core/rust/target/debug/libvartalap_core.so';
    Future<Core> open(String db) => Core.open(
        db: db,
        user: alice,
        device: a.device,
        key: a.key,
        library: library);
    final skip = File(library).existsSync() ||
            Platform.environment['CI'] == 'true'
        ? null
        : 'cargo build in packages/vartalap_core/rust';

    test('it opens, answers in order, and closes', () async {
      await a.write(dm, 'hello');
      // not one that Dart has open too: here the two have an SQLite each
      final copy = '${dir.path}/copy.db';
      await a.store.db.execute('VACUUM INTO ?', [copy]);
      final core = await open(copy);
      Future<Map<String, dynamic>> turn(bool online) => core.ask({
            'turn': {'now': clock.nowMs(), 'online': online}
          });
      final [waits, goes, nonsense] = await Future.wait([
        turn(false),
        turn(true),
        core.ask({'dance': 1}).catchError((Object e) => {'why': '$e'}),
      ]);
      expect(waits['questions'], isEmpty);
      expect(waits['frame'], isNull);
      expect(goes['questions'], [
        {'path': '/v3.0/keys/$bob', 'body': null}
      ]);
      expect(nonsense['why'], contains('not something the core does'));
      final last = turn(true);
      await core.close();
      expect((await last)['frame'], isNull, reason: 'asked before the end');
      await expectLater(turn(true), throwsStateError);
    }, skip: skip);

    test('no file: an error, not a new one', () async {
      await expectLater(open('${dir.path}/none.db'), throwsStateError);
      expect(File('${dir.path}/none.db').existsSync(), isFalse);
    }, skip: skip);
  });
}
