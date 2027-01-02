/// Two phones over real encryption for the tests of the Rust core
/// (packages/vartalap_core): each has the app's own parts, over a database file
/// that the Rust code opens too.
library vartalap.services.two_phones;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:fixnum/fixnum.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:vartalap/main.dart' show pullPendingPages;
import 'package:vartalap/services/asset_cache.dart';
import 'package:vartalap/services/chat_service.dart';
import 'package:vartalap/services/live_location.dart';
import 'package:vartalap/services/message_crypto.dart';
import 'package:vartalap/services/notifications.dart';
import 'package:vartalap_crypto/vartalap_crypto.dart';
import 'package:vartalap_proto/vartalap_proto.dart' as pb;
import 'package:vartalap_store/vartalap_store.dart';
import 'package:vartalap_sync/vartalap_sync.dart';
import 'package:vartalap_transport/vartalap_transport.dart';

import '../core_process.dart';

final kReceive = Platform.environment['RUST_RECEIVE'] ??
    'packages/vartalap_core/rust/target/debug/examples/receive';
const kGroup = '0190aaaa-bbbb-7ccc-8ddd-eeeeffff0001';
const kStart = 1800000000000;

/// What the server knows of each phone's keys.
final published = <String, (String, Map<String, dynamic>)>{};

E2eeKeyClaim claimOf(String user, {bool take = true}) {
  final (device, keys) = published[user]!;
  final preKeys = keys['preKeys'] as List;
  return E2eeKeyClaim.fromJson({
    for (final k in ['identityKey', 'registrationId', 'signedPreKey'])
      k: keys[k],
    'deviceId': device,
    'generation': '7f1c2b3a-0000-4000-8000-000000000001',
    'preKey': preKeys.isEmpty || !take ? null : preKeys.removeAt(0),
  });
}

/// Hands the group keys that go out ahead of an op to the test.
class Wire implements Transport {
  final sent = <OutboundFrame>[];

  /// Set: they go there instead.
  Transport? to;
  @override
  Future<void> send(OutboundFrame frame) async =>
      to == null ? sent.add(frame) : await to!.send(frame);
  @override
  Stream<AckFrame> get acks => const Stream.empty();
  @override
  Stream<TransportState> get state => const Stream.empty();
  @override
  TransportState get currentState => TransportState.connected;
}

class Phone {
  final String user;
  final String device;
  final Uint8List key;
  final String path;
  final ChatStore store;
  final E2eeRecordStore records;
  final E2eeCrypto keys;
  final MessageCrypto crypto;
  final Wire wire;
  final FakeClock clock;
  final pushes = StreamController<InboundEnvelope>.broadcast();
  late final InboundReceiver receiver;

  /// Who receives: the Rust core, or the Dart code.
  bool rust = false;

  Phone._(this.user, this.device, this.key, this.path, this.store, this.records,
      this.keys, this.crypto, this.wire, this.clock);

  static Future<Phone> on(
      Directory dir, String user, String device, FakeClock clock) async {
    final random = Random.secure();
    final key =
        Uint8List.fromList(List.generate(32, (_) => random.nextInt(256)));
    final path = '${dir.path}/$user.db';
    final store =
        await patient(await ChatStore.open(path: path, selfUserId: user));
    await E2eeRecordStore.createSchema(store.db);
    final records =
        E2eeRecordStore(store.db, accountId: user, wrappingKey: key);
    await store.db.transaction((t) async {
      final s = SignalStores(records.forTransaction(t));
      await s.createIdentity();
      await s.addPreKeys(20);
    });
    published[user] = (device, (await SignalStores(records).upload()).toJson());
    final keys = E2eeCrypto(
      db: store.db,
      records: records,
      selfUserId: user,
      selfDeviceId: device,
      directory: (u) async =>
          [if (published.containsKey(u)) claimOf(u, take: false).bundle],
      claim: (u, _, __) async => claimOf(u),
    );
    final wire = Wire();
    final crypto = MessageCrypto(
        crypto: keys, store: store, ws: wire, selfUserId: user, clock: clock);
    final phone = Phone._(
        user, device, key, path, store, records, keys, crypto, wire, clock);
    phone.receiver = InboundReceiver(
      store: store,
      pushes: phone.pushes.stream,
      localUserId: user,
      clock: clock,
      open: crypto.open,
      applied: crypto.applied,
      undecryptable: crypto.requestResend,
    );
    await phone.receiver.start();
    return phone;
  }

  /// What it publishes of its keys.
  Future<Map<String, dynamic>> upload() async =>
      (await SignalStores(E2eeRecordStore(store.db,
                  accountId: user, wrappingKey: key))
              .upload())
          .toJson();

  /// [other]'s phone with another key to its records.
  static Phone withKey(Phone other, List<int> key) => Phone._(
      other.user,
      other.device,
      Uint8List.fromList(key),
      other.path,
      other.store,
      other.records,
      other.keys,
      other.crypto,
      other.wire,
      other.clock);

  Future<void> close() async {
    await receiver.stop();
    await _stored.close();
    await pushes.close();
    await keys.close();
    await store.close();
  }

  Future<void> _dart(InboundEnvelope env) async {
    pushes.add(env);
    await receiver.drainPending();
    // a new identity's line in the chat comes by a stream of its own
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }

  Future<void> receive(InboundEnvelope env) =>
      rust ? _rust(env, path) : _dart(env);

  /// Both receive [env], Rust on a copy, and must leave the same database.
  Future<void> receiveTwice(InboundEnvelope env) async {
    final copy = '$path.copy';
    if (File(copy).existsSync()) File(copy).deleteSync();
    await store.db.execute('VACUUM INTO ?', [copy]);
    await _dart(env);
    await _rust(env, copy);
    final db = await databaseFactoryFfi.openDatabase(copy,
        options: OpenDatabaseOptions(singleInstance: false));
    final got = await tables(db);
    await db.close();
    expect(got, await tables(store.db), reason: 'Rust, after ${env.opId}');
  }

  /// The receipts for [channel]: both queue them, Rust on a copy, and must
  /// leave the same database.
  Future<void> receipts(String channel,
      {required bool read, bool shown = true}) async {
    if (read) await store.markChannelRead(channel, clock.nowMs());
    final copy = '$path.copy';
    if (File(copy).existsSync()) File(copy).deleteSync();
    await store.db.execute('VACUUM INTO ?', [copy]);
    chat.readReceipts.value = shown;
    if (read) {
      await chat.markRead(channel);
    } else {
      _stored.add(channel);
      await chat.queueDeliveryReceiptsNow();
    }
    await ask({'receipts': channel, 'read': read, 'read_receipts': shown},
        path: copy);
    final db = await databaseFactoryFfi.openDatabase(copy,
        options: OpenDatabaseOptions(singleInstance: false));
    final got = await tables(db);
    await db.close();
    expect(got, await tables(store.db), reason: 'Rust, receipts read=$read');
  }

  final _stored = StreamController<String>.broadcast(sync: true);
  late final chat = ChatService(
    store: store,
    scheduler: SyncScheduler(
        store: store,
        wsTransport: Wire(),
        restTransport: Wire(),
        backoff: const FixedBackoff(Duration(milliseconds: 10))),
    authClient: AuthClient(baseUrl: Uri.parse('http://localhost'))
      ..restoreSession(accesskey: 'a', userId: user),
    wsTransport: WsTransport(
        endpoint: Uri.parse('ws://example.invalid/wss'),
        auth: AuthClient(baseUrl: Uri.parse('http://example.invalid'))),
    uuidGen: Uuid7Gen(userIdBits: Uuid7Gen.parseUserIdHex(user)),
    clock: clock,
  )..bindDeliverySource(_stored.stream);

  /// Every row of every table, but for what is chance: the ids of ops this
  /// phone makes, and what is in the key records.
  static Future<Map<String, List<String>>> tables(Database db) async => {
        for (final table in await db.query('sqlite_master',
            where: "type = 'table' AND name NOT LIKE 'sqlite_%'"))
          table['name'] as String: [
            for (final row in await db.query(table['name'] as String))
              jsonEncode({
                ...row,
                if (table['name'] == 'outbound_ops') 'op_id': '',
                if (table['name'] == 'e2ee_records') 'value': '',
                // what was sent, by the id of its op
                if (row['namespace'] == 'sent') 'record_key': '',
              }),
          ]..sort()
      };

  Future<void> _rust(InboundEnvelope env, String path) async {
    await ask(path: path, {
      'env': {
        'op': env.opId,
        'channel': env.channelId,
        'user': env.senderUserId,
        'device': env.senderDeviceId,
        'peer': env.peer,
        'payload': env.payload,
        'ephemeral': env.ephemeral,
        'ttl': env.ttlSec,
        'flags': env.flags,
        'at': env.serverTimestampMs,
      }
    });
  }

  Future<List<String>> ask(Map<String, Object?> job, {String? path}) async {
    final process = await Process.start(kReceive, []);
    process.stdin.write(jsonEncode({
      'db': path ?? this.path,
      'user': user,
      'device': device,
      'key': key,
      'read_receipts': true,
      'asked': <Object>[],
      'now': clock.nowMs(),
      ...job,
    }));
    await process.stdin.close();
    final [out, error] = await Future.wait([
      process.stdout.transform(utf8.decoder).join(),
      process.stderr.transform(utf8.decoder).join(),
    ]);
    expect(await process.exitCode, 0, reason: error);
    final answer = jsonDecode(out) as Map<String, Object?>;
    expect(answer['effects'], isNotNull, reason: '$answer');
    return (answer['effects'] as List).cast<String>();
  }

  Future<List<Object?>> held(String namespace) async => [
        for (final row in await rows('e2ee_records'))
          if (row['namespace'] == namespace) row['record_key']
      ];

  Future<void> lose(String namespace) => store.db
      .delete('e2ee_records', where: 'namespace = ?', whereArgs: [namespace]);

  Future<List<Map<String, Object?>>> rows(String table) =>
      store.db.query(table);

  /// Everything queued goes out, sealed: for each op what the server would
  /// fan out, the keys that go ahead of it first. [again]: it is a re-send.
  Future<List<({bool again, List<InboundEnvelope> ops})>> flush() async {
    final out = <({bool again, List<InboundEnvelope> ops})>[];
    // one op a chat at a time, until none waits
    for (var next = await store.selectDispatchable(now: clock.nowMs());
        next.isNotEmpty;
        next = await store.selectDispatchable(now: clock.nowMs())) {
      for (final op in next) {
        final peer = isDmChannelId(op.resourceId)
            ? op.peer ?? await store.dmPeer(op.resourceId, user)
            : null;
        final sealed = await crypto.seal(op, peer);
        final at = clock.nowMs();
        out.add((
          again: op.retryOf != null,
          ops: [
            for (final frame in wire.sent)
              _env(frame.ops.single.opId, frame.resourceId, frame.peer!,
                  frame.ops.single.payload, frame.ops.single.flags, 0),
            _env(op.opId, op.resourceId, peer ?? '', sealed,
                FrameClass.message.flags, ttlSecOf(op)),
          ]
        ));
        wire.sent.clear();
        // the server's ACK
        if (op.targetMessageId case final String id) {
          await store.applyAckSuccess(
              opId: op.opId, messageId: id, serverTimestampMs: at, nowMs: at);
        } else {
          await store.applyMessageOpAck(
              opId: op.opId, kind: op.kind, messageId: null, nowMs: at);
        }
        clock.advance(const Duration(milliseconds: 5));
      }
    }
    return out;
  }

  InboundEnvelope _env(String op, String channel, String peer,
          List<int> payload, int flags, int ttl) =>
      InboundEnvelope(
          opId: op,
          channelId: channel,
          senderUserId: user,
          senderDeviceId: device,
          peer: peer,
          payload: payload,
          flags: flags,
          ttlSec: ttl,
          serverTimestampMs: clock.nowMs());

  late final ids = Uuid7Gen(userIdBits: Uuid7Gen.parseUserIdHex(user));

  OutboundOpRow _op(String channel, pb.ChatPayload chat,
      {String? peer, String kind = OpKind.chatPayload, String? target}) {
    final now = clock.nowMs();
    return OutboundOpRow(
        opId: ids.next(nowMs: now),
        transport: OpTransport.ws,
        kind: kind,
        restMethod: null,
        restPath: null,
        resourceId: channel,
        payload: chat.writeToBuffer(),
        status: OpStatus.pending,
        attempts: 0,
        nextRetryAt: now,
        dispatchedAt: null,
        lastError: null,
        acknowledgedAt: null,
        createdAt: now,
        targetMessageId: target,
        targetChannelId: channel,
        peer: peer);
  }

  Future<void> queue(String channel, pb.ChatPayload chat, {String? peer}) =>
      store.enqueueOutboundOp(_op(channel, chat, peer: peer));

  /// Writes [body] in [channel], as ChatService does.
  Future<String> write(String channel, String body) async {
    final now = clock.nowMs();
    final id = ids.next(nowMs: now);
    await store.enqueueLocalMessage(
        message: MessageRow(
            messageId: id,
            channelId: channel,
            authorUserId: user,
            body: body,
            contentType: 'text/plain',
            replyToMessageId: null,
            isEdited: false,
            lastEditMs: null,
            tombstoned: false,
            tombstonePendingUntil: null,
            clientTimestampMs: now,
            serverTimestampMs: null,
            state: MessageState.pending,
            stateUpdatedAt: now),
        op: _op(
            channel,
            pb.ChatPayload(
                version: 1,
                type: pb.ChatPayloadType.TYPE_MESSAGE_CREATE,
                messageId: uuidBytes(id),
                body: body,
                contentType: 'text/plain'),
            target: id),
        nowMs: now);
    return id;
  }

  Future<void> dm(String peer) async {
    final id = dmChannelId(user, peer);
    await store.insertChannel(
        channelId: id, kind: 'one_to_one', ownerUserId: user, createdAt: 1);
    for (final (member, role) in [(user, 'owner'), (peer, 'member')]) {
      await store.insertChannelMember(
          channelId: id, userId: member, role: role, joinedAt: 1);
    }
  }

  Future<void> group(List<String> members) async {
    await store.insertChannel(
        channelId: kGroup, kind: 'group', ownerUserId: user, createdAt: 1);
    for (final member in members) {
      await store.insertChannelMember(
          channelId: kGroup, userId: member, role: 'member', joinedAt: 1);
    }
  }
}

extension Altered on InboundEnvelope {
  InboundEnvelope withPayload(List<int> payload) => _with(payload, opId);
  InboundEnvelope as(String opId) => _with(payload, opId);

  InboundEnvelope _with(List<int> payload, String opId) => InboundEnvelope(
      opId: opId,
      channelId: channelId,
      senderUserId: senderUserId,
      senderDeviceId: senderDeviceId,
      peer: peer,
      payload: payload,
      flags: flags,
      ttlSec: ttlSec,
      serverTimestampMs: serverTimestampMs);
}

/// The rows of [got] and [want] ([Phone.tables]) that the other has not. Times
/// from [now] on are all one: which op the server took first is chance.
Map<String, Object> rowsApart(
    Map<String, List<String>> got, Map<String, List<String>> want, int now) {
  String timeless(String row) => row.replaceAllMapped(
      RegExp(r'\b18\d{11}\b'), (m) => int.parse(m[0]!) >= now ? 'now' : m[0]!);
  Map<String, List<String>> all(Map<String, List<String>> tables) => {
        for (final e in tables.entries)
          e.key: [for (final row in e.value) timeless(row)]..sort()
      };
  got = all(got);
  want = all(want);
  List<String> without(List<String>? rows, List<String>? others) {
    final left = [...?others];
    return [...?rows]..removeWhere(left.remove);
  }

  return {
    for (final table in {...got.keys, ...want.keys})
      if ((without(got[table], want[table]), without(want[table], got[table]))
          case (final more, final less) when more.length + less.length > 0)
        table: {'got': more, 'want': less}
  };
}

/// What the server does to an op it is given.
enum Fault {
  /// It never gets there.
  lost,

  /// It gets there; its answer does not.
  cut,

  /// "Later", for every op in it.
  busy,

  /// "Never", for every op in it.
  refused,

  /// 500, 401 and 426, before looking at it.
  broken,
  signedOut,
  tooOld,

  /// 200, with a body that is not what was asked for.
  nonsense,
}

/// Our server, as far as a push wake asks it: GET /v3.0/sync/pending, a group,
/// a person, and POST /wss/ops (SYNC_PROTOCOL §5.11, §6, §7.1, §10.6).
class Server {
  final FakeClock clock;

  /// Each person's timeline, by the server's time.
  final Map<String, List<pb.Envelope>> timeline;

  /// The answers to ops it has seen.
  final Map<String, pb.Ack> _seen;
  final Map<String, Map<String, dynamic>> groups;
  final Map<String, Map<String, dynamic>> people;
  final Map<String, String> devices;

  /// The most ops in one page, as the server's 500.
  int page = 500;

  /// From before it took a claim of all a person's phones (decision 401).
  bool old = false;

  /// How long each request takes, on [clock].
  Duration latency = Duration.zero;

  /// Taken one by one, for the next requests; null for none.
  final faults = <Fault?>[];

  int _last = 0;

  /// Every request, as "GET /…" or "POST <op count>".
  final asked = <String>[];

  Server(this.clock)
      : timeline = {},
        _seen = {},
        groups = {},
        people = {},
        devices = {};

  /// Another one that knows the same: what happens at one leaves the other.
  Server.copy(Server other)
      : clock = other.clock,
        timeline = {
          for (final e in other.timeline.entries) e.key: [...e.value]
        },
        _seen = {...other._seen},
        groups = {...other.groups},
        people = {...other.people},
        devices = {...other.devices},
        page = other.page,
        old = other.old,
        _last = other._last {
    faults.addAll(other.faults);
  }

  /// [handle], or a real server's (test/integration/real_keys_test.dart).
  Future<(int, List<int>)?> answer(
          String user, String method, String path, List<int> body) async =>
      handle(user, method, path, body);

  /// Null: no answer.
  (int, List<int>)? handle(
      String user, String method, String path, List<int> body) {
    final fault = faults.isEmpty ? null : faults.removeAt(0);
    clock.advance(latency);
    final get = method == 'GET';
    if (fault == Fault.lost) {
      asked.add('lost');
      return null;
    }
    if (fault == Fault.broken) return (500, utf8.encode('{}'));
    if (fault == Fault.signedOut) return (401, utf8.encode('{}'));
    if (fault == Fault.tooOld) return (426, utf8.encode('{}'));
    if (fault == Fault.nonsense) return (200, utf8.encode('<html>?</html>'));
    if (get) {
      asked.add('GET $path');
      final answer = _get(user, Uri.parse(path));
      return fault == Fault.cut ? null : answer;
    }
    if (path != '/wss/ops') {
      asked.add('POST $path');
      final claim = _claim(path, jsonDecode(utf8.decode(body)) as Map);
      return fault == Fault.cut ? null : claim;
    }
    final frame =
        base64Decode((jsonDecode(utf8.decode(body)) as Map)['frame'] as String);
    final envelopes = pb.WsEnvelope.fromBuffer(frame).ops.envelopes;
    asked.add('POST ${envelopes.length}');
    if (envelopes.length > 20) {
      throw StateError('the server takes 20 ops at most');
    }
    final acks = [
      for (final env in envelopes)
        switch (fault) {
          Fault.busy => pb.Ack(
              opId: env.opId,
              outcome: pb.AckOutcome.ACK_TRANSIENT,
              reason: 'rate_limited',
              retryAfterMs: Int64(700)),
          Fault.refused => pb.Ack(
              opId: env.opId,
              outcome: pb.AckOutcome.ACK_PERMANENT,
              reason: 'forbidden'),
          _ => _take(user, env),
        }
    ];
    if (fault == Fault.cut) return null;
    return (
      200,
      utf8.encode(jsonEncode({
        'frame': base64Encode(
            pb.WsEnvelope(type: pb.WsType.WS_ACK, acks: pb.AckBatch(acks: acks))
                .writeToBuffer())
      }))
    );
  }

  (int, List<int>) _get(String user, Uri uri) {
    if (uri.path == '/v3.0/sync/pending') {
      final since = int.parse(uri.queryParameters['since']!);
      final due = [
        for (final env in timeline[user] ?? const <pb.Envelope>[])
          if (env.serverTimestampMs.toInt() >= since) env
      ];
      return (
        200,
        pb.PendingPage(envelopes: due.take(page), more: due.length > page)
            .writeToBuffer()
      );
    }
    final [_, kind, id] = uri.pathSegments;
    final found = switch (kind) {
      'channels' => groups[id],
      'keys' => {
          'devices': [
            if (devices.containsKey(id)) _bundle(id, uri.queryParameters),
          ]
        },
      _ => people[id],
    };
    return found == null
        ? (404, utf8.encode('{}'))
        : (200, utf8.encode(jsonEncode(found)));
  }

  static const _generation = '7f1c2b3a-0000-4000-8000-000000000001';

  /// §17: a phone's published keys, without the one-time ones.
  /// The quantum-safe one is for who asks.
  static Map<String, Object?> _bundle(String user, Map<dynamic, dynamic> ask) {
    final (device, keys) = published[user]!;
    return {
      for (final k in [
        ...['identityKey', 'registrationId', 'signedPreKey'],
        if ('${ask['quantum']}' == 'true') 'quantumPreKey',
      ])
        k: keys[k],
      'deviceId': device,
      'generation': _generation,
    };
  }

  (int, List<int>) _claim(String path, Map<dynamic, dynamic> which) {
    final user = Uri.parse(path).pathSegments[2];
    final all = which['deviceId'] == null;
    if (all && old) return (400, utf8.encode('{}'));
    if (all && !devices.containsKey(user)) {
      return (200, utf8.encode('{"devices":[]}'));
    }
    final bundle = _bundle(user, which);
    if (!all &&
        (which['deviceId'] != bundle['deviceId'] ||
            which['generation'] != _generation)) {
      return (409, utf8.encode('{}'));
    }
    final preKeys = published[user]!.$2['preKeys'] as List;
    bundle['preKey'] = preKeys.isEmpty ? null : preKeys.removeAt(0);
    return (
      200,
      utf8.encode(jsonEncode(all
          ? {
              'devices': [bundle]
            }
          : bundle))
    );
  }

  pb.Ack _take(String user, pb.Envelope env) {
    final id = uuidText(env.opId);
    return _seen.putIfAbsent('$user $id', () {
      // no two ops at one time, as in practice
      _last = max(clock.nowMs(), _last + 1);
      final at = Int64(_last);
      final to = env.peer.isNotEmpty
          ? [_userText(env.peer)]
          : (groups[uuidText(env.channelId)]!['members'] as List)
              .cast<String>();
      for (final person in to) {
        if (person != user) {
          deliver(
              person,
              pb.Envelope.fromBuffer(env.writeToBuffer())
                ..serverTimestampMs = at
                ..senderDeviceId = uuidBytes(devices[user]!));
        }
      }
      return pb.Ack(
          opId: env.opId,
          outcome: pb.AckOutcome.ACK_SUCCESS,
          serverTimestampMs: at);
    });
  }

  void deliver(String user, pb.Envelope env) =>
      (timeline[user] ??= []).add(env);

  static String _userText(List<int> bytes) => [
        for (final b in bytes) b.toRadixString(16).padLeft(2, '0')
      ].join().substring(1);
}

/// What a wake put up: a chat's notification as the Rust code words it. After a
/// notification's button, [acted]: what became of it.
typedef Shown = ({
  List<Object?> chats,
  Object? invites,
  bool unexplained,
  List<Object?> acted,
});

/// How a wake ended: null when all was done, else why the app must go on
/// ([app]) or something is still to be sent ([later]).
typedef Wake = ({
  Shown shown,
  String? app,
  String? later,
  List<Object?> media,
  List<String> log
});

final kWake = Platform.environment['RUST_WAKE'] ??
    'packages/vartalap_core/rust/target/debug/examples/wake';

extension Wakes on Phone {
  /// A push wake by the Rust core (`vartalap_core::wake`), against [server].
  /// [killedAt]: at its [killedAt]th request or show, the process is gone. With
  /// a [channel], not a wake but a button of its notification: Mark as read, or
  /// [reply]. Other [job]s: `check` and `send`, the background's. [online]: how
  /// Rust asks a server itself (job.rs), in place of [server] by way of the phone.
  Future<Wake> wakeRust(Server server,
      {String? path,
      String shown = '{}',
      String assets = '/nowhere',
      bool readReceipts = true,
      String job = 'wake',
      String? channel,
      String? reply,
      Map<String, Object?> online = const {},
      int? killedAt}) async {
    final process = await Process.start(kWake, []);
    final errors = process.stderr.transform(utf8.decoder).join();
    void say(Map<String, Object?> line) =>
        process.stdin.writeln(jsonEncode({...line, 'now': clock.nowMs()}));
    say({
      'db': path ?? this.path,
      'user': user,
      'device': device,
      'key': base64Encode(key),
      'readReceipts': readReceipts,
      'shown': shown,
      'assets': assets,
      'job': channel == null ? job : 'act',
      'channel': channel,
      'reply': reply,
      ...online,
    });
    var chats = <Object?>[], unexplained = false;
    final acted = <Object?>[];
    Object? invites;
    Shown up() => (
          chats: chats,
          invites: invites,
          unexplained: unexplained,
          acted: acted
        );
    var steps = 0;
    final log = <String>[];
    await for (final line in process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())) {
      final m = jsonDecode(line) as Map<String, dynamic>;
      if (['done', 'app', 'later'].any(m.containsKey)) {
        expect(await process.exitCode, 0, reason: await errors);
        return (
          shown: up(),
          app: m['app'] as String?,
          later: m['later'] as String?,
          media: (m['done'] as List?) ?? [],
          log: log,
        );
      }
      if (!m.containsKey('log') && steps++ == killedAt) {
        process.kill(ProcessSignal.sigkill);
        await process.exitCode;
        return (
          shown: up(),
          app: 'killed',
          later: null,
          media: const [],
          log: log,
        );
      }
      if (m['log'] case final String text) {
        log.add(text);
        say({});
      } else if (m['wait'] case final int ms) {
        clock.advance(Duration(milliseconds: ms));
        say({});
      } else if (m['show'] case {'acted': final Object it}) {
        acted.add(it);
        say({});
      } else if (m['show'] case final Map<String, dynamic> it) {
        final unread = it['unread'] as Map;
        chats = unread['chats'] as List;
        invites = unread['invites'];
        unexplained = it['unexplained'] as bool;
        say({});
      } else {
        final get = m['get'] as String?;
        final answer = await server.answer(user, get == null ? 'POST' : 'GET',
            get ?? m['post'] as String, utf8.encode((m['body'] as String?) ?? ''));
        say(answer == null
            ? {}
            : {'status': answer.$1, 'body': base64Encode(answer.$2)});
      }
    }
    throw StateError('the wake died: ${await errors}');
  }

  /// The same by the app's own parts: what `initializeApp(background: true)`
  /// puts together for a push. With a [channel], a button of its notification
  /// (`_notificationAction`). Other [job]s: `_backgroundTask`'s.
  Future<Shown> wakeDart(Server server,
      {String shown = '{}',
      String assets = '/nowhere',
      String job = 'wake',
      String? channel,
      String? reply,
      bool readReceipts = true}) async {
    AssetCache.dirProvider = () async => Directory(assets);
    final client = MockClient((request) async {
      final url = request.url;
      final answer = server.handle(
          user,
          request.method,
          '${url.path}${url.hasQuery ? '?${url.query}' : ''}',
          request.bodyBytes);
      if (answer == null) throw http.ClientException('no answer', url);
      return http.Response.bytes(answer.$2, answer.$1,
          headers: {'content-type': 'application/json; charset=utf-8'});
    });
    final auth =
        AuthClient(baseUrl: Uri.parse('http://localhost'), httpClient: client)
          ..restoreSession(accesskey: 'a', userId: user);
    final rest = RestTransport(
        baseUrl: Uri.parse('http://localhost'),
        auth: auth,
        httpClient: client,
        connectivityStream: const Stream.empty());
    final ws = WsTransport(
        endpoint: Uri.parse('ws://example.invalid/wss'), auth: auth);
    final ops = OpsTransport(
        wsEndpoint: Uri.parse('ws://localhost/wss'),
        auth: auth,
        httpClient: client);
    wire.to = ops;
    final scheduler = SyncScheduler(
        store: store,
        wsTransport: ops,
        restTransport: rest,
        backoff: const FixedBackoff(Duration(milliseconds: 10)),
        clock: clock)
      ..selfUserId = user
      ..seal = crypto.seal;
    final service = ChatService(
        store: store,
        scheduler: scheduler,
        authClient: auth,
        wsTransport: ws,
        uuidGen: Uuid7Gen(userIdBits: Uuid7Gen.parseUserIdHex(user)),
        clock: clock);
    final receiver = InboundReceiver(
      store: store,
      pushes: ws.pushes,
      localUserId: user,
      clock: clock,
      resolveGroup: (id) async {
        final json = await auth.getChannel(id);
        return json == null ? null : groupRosterFromJson(json);
      },
      resolveProfile: (id) async {
        final json = await auth.getUser(id);
        return ContactProfile(
            username: json['username'] as String?,
            displayName: json['displayName'] as String?,
            avatarUrl: json['avatarUrl'] as String?);
      },
      open: crypto.open,
      applied: crypto.applied,
      undecryptable: crypto.requestResend,
      dmReadReceipts: () => readReceipts,
      liveLocation: LiveLocation(
              store: store, selfUserId: user, tick: () {}, clock: clock)
          .apply,
    );
    SharedPreferences.setMockInitialValues(
        {MessageNotifications.keyNotified: shown});
    final shade = Shade();
    final notifications = MessageNotifications(
      store: () => store,
      selfUserId: () => user,
      plugin: shade,
      onScreen: () => false,
    );
    if (channel != null) {
      service.readReceipts.value = readReceipts;
      service.onRead = notifications.cancelChat;
      await scheduler.start();
      await notifications.act(service,
          action: reply == null ? kReadAction : kReplyAction,
          channelId: channel,
          input: reply);
      scheduler.tickSoon();
      while (await store.hasUnsentOps()) {
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
      await scheduler.stop();
      wire.to = null;
      return shade.shown;
    }
    if (job == 'send') {
      await scheduler.start();
      while (await store.hasUnsentOps()) {
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
      await scheduler.stop();
      wire.to = null;
      return shade.shown;
    }
    await receiver.start();
    // told after the pull: on a busy machine the service's 100 ms are over
    // before it is, and it makes two receipts of one
    final stored = <String>{};
    final sub = receiver.peerMessagesStored.listen(stored.add);
    final told = StreamController<String>.broadcast(sync: true);
    service.bindDeliverySource(told.stream);
    await scheduler.start();
    final pulled = await pullPendingPages(rest, ws, receiver);
    await Future<void>.delayed(const Duration(milliseconds: 5));
    stored.forEach(told.add);
    await service.queueDeliveryReceiptsNow();
    await sub.cancel();
    await told.close();
    scheduler.tickSoon();
    while (await store.hasUnsentOps()) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    // names asked for on the side
    await Future<void>.delayed(const Duration(milliseconds: 20));
    job == 'check'
        ? await notifications.showUnread()
        : await notifications.afterWake(pulled);
    await receiver.stop();
    await scheduler.stop();
    wire.to = null;
    return shade.shown;
  }
}

/// The notifications the app would post, in the words of [Shown].
class Shade implements FlutterLocalNotificationsPlugin {
  final _chats = <Object?>[];
  Object? _invites;
  var _unexplained = false;
  final _acted = <Object?>[];
  Shown get shown => (
        chats: _chats,
        invites: _invites,
        unexplained: _unexplained,
        acted: _acted
      );

  @override
  Future<void> cancel({required int id, String? tag}) async {
    if (id == 3) _acted.add({'read': tag});
  }

  @override
  Future<List<ActiveNotification>> getActiveNotifications() async => const [];

  @override
  Future<void> show({
    required int id,
    String? title,
    String? body,
    NotificationDetails? notificationDetails,
    String? payload,
  }) async {
    switch (id) {
      case 1:
        _unexplained = true;
      case 3:
        final android = notificationDetails!.android!;
        final info = android.styleInformation;
        if (info is BigTextStyleInformation) {
          expect(info.bigText, body);
          _acted.add({'refused': payload, 'title': title, 'why': body});
          return;
        }
        final style = info as MessagingStyleInformation;
        final photo = android.largeIcon;
        final lines = [...style.messages!];
        final reply = lines.lastOrNull?.person == null && lines.isNotEmpty
            ? lines.removeLast().text
            : null;
        if (reply != null) {
          expect((android.silent, android.actions, body), (true, null, reply));
          expect(android.timeoutAfter, lessThanOrEqualTo(3000));
        }
        final chat = {
          'channel': payload,
          'title': title,
          'group': style.groupConversation,
          'photo': photo is FilePathAndroidBitmap ? photo.data : null,
          'timed': android.timeoutAfter != null,
          'lines': [
            for (final m in lines)
              [
                m.text,
                m.timestamp.millisecondsSinceEpoch,
                m.person!.key,
                m.person!.name,
              ]
          ],
        };
        reply == null ? _chats.add(chat) : _acted.add({'chat': chat, 'reply': reply});
      case 4:
        _invites = [title, body];
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Both wake [phone], Rust on a copy of its database and of the server; with a
/// [channel], both press a button of its notification.
Future<Wake> sameWake(Phone phone, Server server,
    {String shown = '{}',
    String job = 'wake',
    String? channel,
    String? reply,
    bool readReceipts = true}) async {
  final clock = phone.clock;
  final copy = '${phone.path}.wake';
  if (File(copy).existsSync()) File(copy).deleteSync();
  await phone.store.db.execute('VACUUM INTO ?', [copy]);
  final other = Server.copy(server);
  final now = clock.nowMs();
  final wake = await phone.wakeRust(other,
      path: copy,
      shown: shown,
      job: job,
      channel: channel,
      reply: reply,
      readReceipts: readReceipts);
  clock.advance(Duration(milliseconds: now - clock.nowMs()));
  final app = await phone.wakeDart(server,
      shown: shown,
      job: job,
      channel: channel,
      reply: reply,
      readReceipts: readReceipts);
  if (wake.app != null || wake.later != null) {
    // it left the rest to the app: nothing to compare yet
    return wake;
  }
  final db = await databaseFactoryFfi.openDatabase(copy,
      options: OpenDatabaseOptions(singleInstance: false));
  // a reply's id is chance
  Future<Map<String, List<String>>> tables(Database db) async {
    final all = await Phone.tables(db);
    final own = await db.query('messages',
        where: 'author_user_id = ?',
        whereArgs: [phone.user],
        orderBy: 'rowid DESC');
    if (reply == null || own.isEmpty) return all;
    final id = own.first['message_id'] as String;
    return {
      for (final e in all.entries)
        e.key: [for (final row in e.value) row.replaceAll(id, 'the reply')]
    };
  }

  final got = await tables(db);
  await db.close();
  expect(rowsApart(got, await tables(phone.store.db), now), isEmpty,
      reason: 'the database');
  expect(rowsApart(sentOf(other), sentOf(server), now), isEmpty,
      reason: 'what the server has');
  expect(wordsOf(wake.shown), wordsOf(app), reason: 'what is shown');
  return wake;
}

/// What is on each timeline, but for what is chance: op ids and the sealing.
Map<String, List<String>> sentOf(Server server) => {
      for (final e in server.timeline.entries)
        e.key: [
          for (final env in e.value)
            '${env.flags} ${env.ttlSec} ${env.peer} ${env.channelId} '
                '${env.payload.take(3).toList()}'
        ]..sort()
    };

/// A notification without what one of the two words otherwise: Rust says when
/// a timed line goes, the app how long that is.
Object wordsOf(Shown shown) => jsonDecode(jsonEncode({
      'chats': [for (final chat in shown.chats) _wordsOfChat(chat as Map)],
      'acted': [
        for (final it in shown.acted.cast<Map<String, dynamic>>())
          // a reply's goes in seconds, timed lines or not
          if (it['chat'] case final Map<dynamic, dynamic> chat)
            {...it, 'chat': _wordsOfChat(chat)..remove('timed')}
          else
            it
      ],
      'invites': shown.invites,
      'unexplained': shown.unexplained,
    })) as Object;

Map<String, Object?> _wordsOfChat(Map<dynamic, dynamic> chat) => {
      'channel': chat['channel'],
      'title': chat['title'],
      'group': chat['group'],
      'photo': chat['photo'],
      'timed': chat['timed'] ?? chat['until'] != null,
      'lines': [
        for (final line in chat['lines'] as List)
          (line as List).take(4).toList()
      ],
    };

/// The same chats on both phones, everything delivered, nothing waiting.
Future<void> expectSameChats(Phone a, Phone b) async {
  Future<Set<Object?>> chat(Phone phone) async => {
        for (final row in await phone.rows('messages'))
          '${row['channel_id']} ${row['message_id']} ${row['body']}'
      };
  final (onA, onB) = (await chat(a), await chat(b));
  expect(onA.difference(onB), isEmpty, reason: 'only on the first phone');
  expect(onB.difference(onA), isEmpty, reason: 'only on the second');
  Future<Set<Object?>> reactions(Phone phone) async => {
        for (final row in await phone.rows('reactions'))
          '${row['message_id']} ${row['user_id']} ${row['emoji']}'
      };
  expect(await reactions(b), await reactions(a));
  for (final phone in [a, b]) {
    expect(await phone.rows('outbound_ops'), isEmpty);
    expect(await phone.held('inbox'), isEmpty);
    final own = await phone.store.db.query('messages',
        where: 'author_user_id = ?', whereArgs: [phone.user]);
    expect({for (final row in own) row['message_state']}, {'delivered'});
  }
}
