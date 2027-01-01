/// A phone on the Rust crypto (vartalap_core) and a phone on ours in Dart: each
/// opens what the other seals, and a phone can move from one to the other and
/// back with its stored sessions. Needs
/// `cargo build --manifest-path packages/vartalap_core/rust/Cargo.toml --example phone`.
library vartalap.services.rust_crypto_test;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:vartalap_crypto/vartalap_crypto.dart';
import 'package:vartalap_proto/vartalap_proto.dart' as pb;
import 'package:vartalap_transport/vartalap_transport.dart';

const _binary = 'packages/vartalap_core/rust/target/debug/examples/phone';
const _group = '0190aaaa-bbbb-7ccc-8ddd-eeeeffff0001';
const _dm = 'd-alice-bob';

String _hex(List<int> b) =>
    b.isEmpty ? '-' : b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
Uint8List _bytes(String hex) => hex == '-'
    ? Uint8List(0)
    : Uint8List.fromList([
        for (var i = 0; i < hex.length; i += 2)
          int.parse(hex.substring(i, i + 2), radix: 16)
      ]);

int _ops = 0;
String _op() =>
    '0190aaaa-0000-7000-8000-${(_ops++).toRadixString(16).padLeft(12, '0')}';

/// A user's phone, whichever code runs it. [key]: its wrapping key.
abstract class _Phone {
  final String user;
  final String device;
  final Uint8List key;
  _Phone(this.user, this.device, this.key);

  Future<Uint8List> seal(String to, InboundEnvelope env, {String retryOf = ''});
  Future<Uint8List> sealGroup(InboundEnvelope env);
  Future<({Uint8List payload, String retryOf})> open(InboundEnvelope env);

  /// The stored records as they lie on the disk.
  Future<List<(String, String, Uint8List)>> records();
  Future<void> close();

  InboundEnvelope env(String text,
          {String to = '',
          String? channel,
          bool ephemeral = false,
          int ttl = 0,
          List<int>? payload}) =>
      InboundEnvelope(
        opId: _op(),
        channelId: channel ?? (to.isEmpty ? _group : _dm),
        senderUserId: user,
        senderDeviceId: device,
        peer: to,
        ephemeral: ephemeral,
        ttlSec: ttl,
        payload: Uint8List.fromList(payload ?? utf8.encode(text)),
        serverTimestampMs: 1,
      );
}

InboundEnvelope _with(InboundEnvelope e, List<int> payload, {String? opId}) =>
    InboundEnvelope(
      opId: opId ?? e.opId,
      channelId: e.channelId,
      senderUserId: e.senderUserId,
      senderDeviceId: e.senderDeviceId,
      peer: e.peer,
      ephemeral: e.ephemeral,
      ttlSec: e.ttlSec,
      payload: Uint8List.fromList(payload),
      serverTimestampMs: 1,
    );

/// What the server knows of each phone's keys.
final _published = <String, (String, Map<String, dynamic>)>{};

E2eeKeyClaim _claim(String user, {bool take = true}) {
  final (device, keys) = _published[user]!;
  final preKeys = keys['preKeys'] as List;
  return E2eeKeyClaim.fromJson({
    for (final k in ['identityKey', 'registrationId', 'signedPreKey'])
      k: keys[k],
    'deviceId': device,
    'generation': '7f1c2b3a-0000-4000-8000-000000000001',
    'preKey': preKeys.isEmpty || !take ? null : preKeys.removeAt(0),
  });
}

class _Dart extends _Phone {
  final Database db;
  late final records_ = E2eeRecordStore(db, accountId: user, wrappingKey: key);
  late final crypto = E2eeCrypto(
    db: db,
    records: records_,
    selfUserId: user,
    selfDeviceId: device,
    directory: (u) async => [_claim(u, take: false).bundle],
    claim: (u, _, __) async => _claim(u),
  );
  _Dart(super.user, super.device, super.key, this.db);

  static Future<_Dart> _on(String user, String device, Uint8List key) async {
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath,
        options: OpenDatabaseOptions(singleInstance: false));
    await E2eeRecordStore.createSchema(db);
    return _Dart(user, device, key, db);
  }

  static Future<_Dart> enrolled(String user, String device) async {
    final random = Random.secure();
    final p = await _on(user, device,
        Uint8List.fromList(List.generate(32, (_) => random.nextInt(256))));
    await p.db.transaction((t) async {
      final s = SignalStores(p.records_.forTransaction(t));
      await s.createIdentity();
      await s.addPreKeys(5);
    });
    _published[user] =
        (device, (await SignalStores(p.records_).upload()).toJson());
    return p;
  }

  /// [old]'s phone, its records now read by the Dart code.
  static Future<_Dart> from(_Phone old) async {
    final p = await _on(old.user, old.device, old.key);
    for (final (namespace, key, value) in await old.records()) {
      await p.db.insert('e2ee_records',
          {'namespace': namespace, 'record_key': key, 'value': value});
    }
    await old.close();
    return p;
  }

  @override
  Future<Uint8List> seal(String to, InboundEnvelope env,
          {String retryOf = ''}) async =>
      (await crypto.sealDm(
          opId: env.opId,
          channelId: env.channelId,
          peer: to,
          payload: Uint8List.fromList(env.payload),
          ephemeral: env.ephemeral,
          ttlSec: env.ttlSec,
          retryOf: retryOf))!;

  @override
  Future<Uint8List> sealGroup(InboundEnvelope env) async =>
      (await crypto.sealGroup(
          opId: env.opId,
          channelId: env.channelId,
          members: {},
          payload: Uint8List.fromList(env.payload),
          dmChannel: (_) => _dm,
          newOpId: _op,
          sendKey: (_, __, ___, ____) async {}))!;

  /// Seals for the group's [members], the key hand-outs first.
  Future<List<(String, InboundEnvelope)>> sealFor(
      Set<String> members, InboundEnvelope env) async {
    final out = <(String, InboundEnvelope)>[];
    final sealed = await crypto.sealGroup(
        opId: env.opId,
        channelId: env.channelId,
        members: members,
        payload: Uint8List.fromList(env.payload),
        dmChannel: (_) => _dm,
        newOpId: _op,
        sendKey: (member, channel, opId, sealed) async => out.add((
              member,
              _with(this.env('', to: member, channel: channel), sealed,
                  opId: opId)
            )));
    return [...out, for (final m in members) (m, _with(env, sealed!))];
  }

  @override
  Future<({Uint8List payload, String retryOf})> open(InboundEnvelope env) =>
      crypto.open(env);

  @override
  Future<List<(String, String, Uint8List)>> records() async => [
        for (final r in await db.query('e2ee_records'))
          (
            r['namespace'] as String,
            r['record_key'] as String,
            Uint8List.fromList(r['value'] as List<int>)
          )
      ];

  @override
  Future<void> close() => db.close();
}

class _Rust extends _Phone {
  final Process process;
  final StreamIterator<String> _out;
  _Rust(super.user, super.device, super.key, this.process)
      : _out = StreamIterator(process.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter()));

  /// [old]'s phone, its records now read by the Rust code.
  static Future<_Rust> from(_Phone old) async {
    final p = _Rust(old.user, old.device, old.key,
        await Process.start(_binary, [old.user, _hex(old.key), old.device]));
    unawaited(p.process.stderr.transform(utf8.decoder).forEach(print));
    for (final (namespace, key, value) in await old.records()) {
      await p.ask(['put', namespace, key, _hex(value)]);
    }
    await old.close();
    return p;
  }

  Future<String> ask(List<Object> words) async {
    process.stdin.writeln(words.join(' '));
    if (!await _out.moveNext()) throw StateError('the Rust phone is gone');
    final answer = _out.current;
    if (answer.startsWith('err ')) throw StateError(answer);
    return answer.substring(3);
  }

  List<Object> _context(InboundEnvelope e) => [
        e.opId, e.channelId, e.senderUserId, e.senderDeviceId, //
        e.peer.isEmpty ? '-' : e.peer, e.ephemeral ? 1 : 0, e.ttlSec,
      ];

  @override
  Future<Uint8List> seal(String to, InboundEnvelope env,
      {String retryOf = ''}) async {
    final claimed = <Object>[];
    if (await ask(['device', to]) == '-') {
      final c = _claim(to);
      String key(String b64) => _hex(base64.decode(b64));
      claimed.addAll([
        c.bundle.deviceId, c.bundle.registrationId,
        key(c.bundle.identityKey), //
        c.bundle.signedPreKey.id, key(c.bundle.signedPreKey.publicKey),
        key(c.bundle.signedPreKey.signature),
        c.preKey?.id ?? '-', c.preKey == null ? '-' : key(c.preKey!.publicKey),
      ]);
    }
    return _bytes(await ask([
      'seal', ..._context(env), _hex(env.payload), //
      retryOf.isEmpty ? '-' : retryOf, ...claimed,
    ]));
  }

  @override
  Future<Uint8List> sealGroup(InboundEnvelope env) async => _bytes(
      await ask(['seal_group', ..._context(env), _hex(env.payload), '-']));

  Future<Uint8List> groupKey() async =>
      _bytes(await ask(['group_key', _group, user, device]));

  @override
  Future<({Uint8List payload, String retryOf})> open(
      InboundEnvelope env) async {
    final a =
        (await ask(['open', ..._context(env), _hex(env.payload)])).split(' ');
    return (payload: _bytes(a[0]), retryOf: a[1] == '-' ? '' : a[1]);
  }

  @override
  Future<List<(String, String, Uint8List)>> records() async {
    final a = (await ask(['rows'])).split(' ');
    return [
      for (var i = 0; i < a.length; i += 3) (a[i], a[i + 1], _bytes(a[i + 2]))
    ];
  }

  @override
  Future<void> close() async {
    await process.stdin.close();
    await process.exitCode;
  }
}

Future<InboundEnvelope> _send(_Phone from, _Phone to, String text,
    {String retryOf = '', bool ephemeral = false, int ttl = 0}) async {
  final env = from.env(text, to: to.user, ephemeral: ephemeral, ttl: ttl);
  return _with(env, await from.seal(to.user, env, retryOf: retryOf));
}

Future<String> _read(_Phone phone, InboundEnvelope env) async =>
    utf8.decode((await phone.open(env)).payload);

void main() {
  sqfliteFfiInit();
  final built = File(_binary).existsSync();
  // CI builds it; a silent skip there would hide a break
  final skip = built || Platform.environment['CI'] == 'true'
      ? null
      : 'cargo build --manifest-path packages/vartalap_core/rust/Cargo.toml --example phone';

  late _Phone alice, bob;
  setUp(() async {
    _published.clear();
    alice = await _Dart.enrolled('a11ce0001', 'phone-a');
    bob = await _Dart.enrolled('b0b000002', 'phone-b');
  });
  tearDown(() async {
    await alice.close();
    await bob.close();
  });

  /// A long talk: each side's messages arrive late, in any order, some never.
  Future<void> talk(int seed, {int turns = 40}) async {
    final random = Random(seed);
    final waiting = <(_Phone, InboundEnvelope, String)>[];
    for (var i = 0; i < turns; i++) {
      final fromAlice = random.nextBool();
      final (from, to) = fromAlice ? (alice, bob) : (bob, alice);
      final text = 'line $i ${'é' * random.nextInt(40)}';
      waiting.add((to, await _send(from, to, text), text));
      if (random.nextInt(10) == 0)
        waiting.removeAt(random.nextInt(waiting.length));
      while (waiting.length > 6) {
        final (phone, env, want) =
            waiting.removeAt(random.nextInt(waiting.length));
        expect(await _read(phone, env), want, reason: 'seed $seed, turn $i');
      }
    }
    for (final (phone, env, want) in waiting..shuffle(random)) {
      expect(await _read(phone, env), want, reason: 'seed $seed, the rest');
    }
  }

  test('Rust writes first, Dart answers, and they talk on', () async {
    alice = await _Rust.from(alice);
    expect(await _read(bob, await _send(alice, bob, 'hello')), 'hello');
    expect(await _read(alice, await _send(bob, alice, 'hi')), 'hi');
    for (var seed = 0; seed < 5; seed++) {
      await talk(seed);
    }
  }, skip: skip);

  test('Dart writes first, Rust answers, and they talk on', () async {
    alice = await _Rust.from(alice);
    expect(await _read(alice, await _send(bob, alice, 'hello')), 'hello');
    expect(await _read(bob, await _send(alice, bob, 'hi')), 'hi');
    for (var seed = 5; seed < 10; seed++) {
      await talk(seed);
    }
  }, skip: skip);

  test('a phone moves to Rust mid-talk and back, sessions and all', () async {
    final random = Random(1);
    for (var i = 0; i < 6; i++) {
      await talk(20 + i, turns: 12);
      // on their way while the phone changes over
      final late_ = [
        for (var n = 0; n < 3; n++) await _send(bob, alice, 'late $n')
      ];
      alice =
          alice is _Rust ? await _Dart.from(alice) : await _Rust.from(alice);
      if (random.nextBool()) {
        bob = bob is _Rust ? await _Dart.from(bob) : await _Rust.from(bob);
      }
      expect(await _read(alice, await _send(bob, alice, 'still here')),
          'still here');
      for (var n = 2; n >= 0; n--) {
        expect(await _read(alice, late_[n]), 'late $n');
      }
    }
  }, skip: skip);

  test(
      'the header is bound, a repeat opens from staging, a re-send says of '
      'what', () async {
    alice = await _Rust.from(alice);
    const original = '0190aaaa-1111-7000-8000-000000000001';
    for (final (from, to) in [(alice, bob), (bob, alice)]) {
      final env = await _send(from, to, 'once', retryOf: original, ttl: 60);
      await expectLater(
          to.open(_with(env, env.payload, opId: _op())), throwsA(anything),
          reason: 'moved onto another op');
      final bad = Uint8List.fromList(env.payload)
        ..[env.payload.length - 20] ^= 1;
      await expectLater(to.open(_with(env, bad)), throwsA(anything));
      for (var i = 0; i < 2; i++) {
        final opened = await to.open(env);
        expect(utf8.decode(opened.payload), 'once');
        expect(opened.retryOf, original);
      }
      final typing = await _send(from, to, 'typing', ephemeral: true);
      expect(await _read(to, typing), 'typing');
      await expectLater(to.open(typing), throwsA(anything),
          reason: 'not staged, and its key is used');
    }
  }, skip: skip);

  test('the Dart code reads a message of a phone that takes the new encryption',
      () async {
    final rust = alice = await _Rust.from(alice);
    await rust.ask(['quantum']);
    final sent = pb.ChatPayload(
        version: 1,
        type: pb.ChatPayloadType.TYPE_MESSAGE_CREATE,
        messageId: List.filled(16, 7),
        body: 'hello');
    // the flag after it, as the Vartalap package adds it (its own test holds
    // it to these bytes)
    final flagged = [...sent.writeToBuffer(), 0x80, 5, 1];
    for (final group in [false, true]) {
      if (group) {
        final key = rust.env('', to: bob.user, payload: await rust.groupKey());
        expect(
            (await bob.open(_with(key, await rust.seal(bob.user, key))))
                .payload,
            isEmpty);
      }
      final env = rust.env('', to: group ? '' : bob.user, payload: flagged);
      final sealed =
          group ? await rust.sealGroup(env) : await rust.seal(bob.user, env);
      final got = (await bob.open(_with(env, sealed))).payload;
      expect(got, flagged);
      final read = pb.ChatPayload.fromBuffer(got);
      expect(read.body, 'hello');
      expect(read.type, sent.type);
      expect(read.messageId, sent.messageId);
    }
  }, skip: skip);

  test('group messages, both ways, late and out of order', () async {
    final dart = bob as _Dart;
    final rust = alice = await _Rust.from(alice);
    final fromDart = [
      for (var i = 0; i < 8; i++)
        ...await dart.sealFor({rust.user}, dart.env('dart $i'))
    ];
    // the key comes first, then the messages in any order
    expect((await rust.open(fromDart.first.$2)).payload, isEmpty);
    final got = [
      for (final (_, env) in fromDart.skip(1).toList()..shuffle(Random(3)))
        await _read(rust, env)
    ];
    expect(got..sort(), [for (var i = 0; i < 8; i++) 'dart $i']);

    final keyEnv = rust.env('', to: dart.user, payload: await rust.groupKey());
    await dart.open(_with(keyEnv, await rust.seal(dart.user, keyEnv)));
    final fromRust = [
      for (var i = 0; i < 8; i++)
        await () async {
          final env = rust.env('rust $i');
          return _with(env, await rust.sealGroup(env));
        }()
    ]..shuffle(Random(4));
    expect([for (final env in fromRust) await _read(dart, env)]..sort(),
        [for (var i = 0; i < 8; i++) 'rust $i']);

    // and the Rust phone's own group key works on after a move back
    alice = await _Dart.from(rust);
    final env = alice.env('dart again');
    expect(await _read(dart, _with(env, await alice.sealGroup(env))),
        'dart again');
  }, skip: skip);
}
