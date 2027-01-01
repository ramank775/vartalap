/// The rest of the encryption in Rust: a phone's own keys, the safety number, what
/// was sent and is forgotten, and attachments (packages/vartalap_core/rust). Each
/// is held against the Dart code. Needs `cargo build --examples` there.
library vartalap.services.rust_keys_test;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:vartalap_crypto/vartalap_crypto.dart';
import 'package:vartalap_sync/vartalap_sync.dart';
import 'package:vartalap_transport/vartalap_transport.dart';

import '../core_process.dart';
import 'two_phones.dart';

const alice = '0a11ce001', bob = '0b0b00002';
final dm = dmChannelId(alice, bob);
const day = 24 * 3600 * 1000;

void main() {
  sqfliteFfiInit();

  late Directory dir;
  late Server server;
  late Phone a, b;
  late CoreProcess core;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('rust_keys');
    final clock = FakeClock(kStart);
    published.clear();
    a = await Phone.on(
        dir, alice, '0190aaaa-0000-4000-8000-00000000000a', clock);
    b = await Phone.on(dir, bob, '0190aaaa-0000-4000-8000-00000000000b', clock);
    server = Server(clock)..devices.addAll({alice: a.device, bob: b.device});
    await a.dm(bob);
    await b.dm(alice);
    core = await CoreProcess.open(
        db: a.path, user: alice, device: a.device, key: a.key);
  });
  tearDown(() async {
    await core.close();
    await a.close();
    await b.close();
    await dir.delete(recursive: true);
  });

  /// What the core has [a]'s phone publish.
  Future<Map<String, dynamic>> keys(int now, {bool more = false}) async =>
      (await core.ask({
        'keys': {'now': now, 'more': more}
      }))['upload'] as Map<String, dynamic>;
  /// But for the one that Dart has no use for.
  Map<String, dynamic> asDart(Map<String, dynamic> upload) =>
      {...upload}..remove('quantumPreKey');
  List<Object?> ids(Map<String, dynamic> upload) =>
      [for (final key in upload['preKeys'] as List) (key as Map)['id']];
  List<int> upTo(int from, int to) => [for (var i = from; i <= to; i++) i];

  /// As a phone that never had any.
  Future<void> noKeys() async {
    for (final of in ['self', 'prekey', 'signed_prekey']) {
      await a.lose(of);
    }
  }

  group('own keys', () {
    test('a new phone\'s, and people write to it on them', () async {
      await noKeys();
      final upload = await keys(kStart);
      E2eeKeyUpload.fromJson(upload); // as the server would check it
      expect(ids(upload), upTo(1, 100));
      expect(asDart(upload), await a.upload(), reason: 'as Dart reads them');
      final quantum = upload['quantumPreKey'] as Map;
      expect(base64Decode(quantum['publicKey'] as String), hasLength(1569));
      expect(E2eeKeyUpload.fromJson(upload).toJson(), upload);
      final signed = upload['signedPreKey'] as Map;
      expect(
          Curve.verifySignature(
              Curve.decodePoint(
                  base64Decode(upload['identityKey'] as String), 0),
              base64Decode(signed['publicKey'] as String),
              base64Decode(signed['signature'] as String)),
          isTrue);

      published[alice] = (a.device, upload);
      await b.write(dm, 'welcome');
      await b.wakeDart(server);
      await sameWake(a, server);
      expect((await a.store.fetchChannelMessages(dm)).single.body, 'welcome');
      // one key is used up, and no other takes its number
      expect(ids(await keys(kStart)), hasLength(99));
      expect(ids(await keys(kStart, more: true)), upTo(101, 200));
      expect(asDart(await keys(kStart)), await a.upload());
    });

    test('those Dart made are kept: the same ones, and further ones', () async {
      final before = await a.upload();
      expect(asDart(await keys(DateTime.now().millisecondsSinceEpoch)), before);
      final more =
          await keys(DateTime.now().millisecondsSinceEpoch, more: true);
      expect(more['identityKey'], before['identityKey']);
      expect(ids(more), upTo(21, 120));
      expect(asDart(more), await a.upload());
    });

    test('the signed key is another one each month; the last is kept', () async {
      await noKeys();
      int signed(Map<String, dynamic> upload) =>
          (upload['signedPreKey'] as Map)['id'] as int;
      final first = await keys(kStart);
      expect(signed(await keys(kStart + 30 * day - 1000)), 1);
      final second = await keys(kStart + 30 * day);
      expect(signed(second), 2);
      expect(second['identityKey'], first['identityKey']);
      expect(await a.held('signed_prekey'), ['1', '2']);
      expect(signed(await keys(kStart + 60 * day)), 3);
      expect(await a.held('signed_prekey'), unorderedEquals(['2', '3']));
      expect(signed(await a.upload()), 3);
    });
  }, skip: skipCore);

  test('the safety number: what Dart says, on both phones, and another one for '
      'another phone', () async {
    Future<Object?> number() async =>
        (await core.ask({'safetyNumber': bob}))['number'];
    expect(await number(), isNull);
    await b.write(dm, 'hi');
    await b.wakeDart(server);
    await a.wakeDart(server);
    final mine = await number();
    expect(mine, matches(RegExp(r'^\d{60}$')));
    expect(await a.keys.safetyNumber(bob), mine);
    expect(await b.keys.safetyNumber(alice), mine);
    await a.store.db.transaction((t) => a.records
        .forTransaction(t)
        .write('identity_pin', bob, generateIdentityKeyPair().getPublicKey().serialize()));
    expect(await number(), isNot(mine));
    expect(await number(), await a.keys.safetyNumber(bob));
  }, skip: skipCore);

  test('what was sent is forgotten as Dart forgets it', () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final sent = {
      'old': {'at': now - 31 * day},
      'just': {'at': now - 30 * day + 5000},
      'new': {'at': now, 'payload': 'AAAA'},
      'timed out': {'at': now - 9000, 'ttl': 5},
      'timed': {'at': now - 9000, 'ttl': 500},
      'no time': {'payload': 'AAAA'},
    };
    Future<void> log() => a.store.db.transaction((t) async {
          for (final MapEntry(:key, :value) in sent.entries) {
            await a.records
                .forTransaction(t)
                .write('sent', key, utf8.encode(jsonEncode(value)));
          }
        });
    await log();
    await a.keys.forgetSentBefore(now - 30 * day);
    final dart = await a.held('sent');
    expect(dart, unorderedEquals(['just', 'new', 'timed']));
    await a.lose('sent');
    await log();
    await core.ask({
      'forgetSent': {'before': now - 30 * day, 'now': now}
    });
    expect(await a.held('sent'), unorderedEquals(dart));
  }, skip: skipCore);

  group('attachments', () {
    String at(String name) => '${dir.path}/$name';
    Future<Map<String, dynamic>> seal(String name) => core.now({
          'seal': {'from': at(name), 'to': at('$name.rust')}
        });
    Future<void> unseal(List<int> key, String from, String to) => core.now({
          'unseal': {'key': base64Encode(key), 'from': at(from), 'to': at(to)}
        });

    test('the same bytes as from Dart, and each opens the other\'s', () async {
      for (final size in [0, 1, 63, 64, 65, 65536, 65537, 5000001]) {
        final plain = Uint8List.fromList(List.generate(size, (i) => i % 253));
        File(at('$size')).writeAsBytesSync(plain);
        final (:key, :md5) = sealAttachmentFile(at('$size'), at('$size.dart'));
        final said = await seal('$size');
        expect(said, {'key': base64Encode(key), 'md5': base64Encode(md5)},
            reason: '$size bytes');
        final sealed = File(at('$size.rust')).readAsBytesSync();
        expect(sealed, File(at('$size.dart')).readAsBytesSync());
        expect(await core.now({'keyOf': at('$size')}),
            {'key': base64Encode(attachmentFileKey(at('$size')))});
        await unseal(key, '$size.dart', '$size.opened');
        expect(File(at('$size.opened')).readAsBytesSync(), plain);
      }
      // one from before decision 190 differs in its first byte only
      final old = File(at('65.dart')).readAsBytesSync()..[0] = 1;
      File(at('old')).writeAsBytesSync(old);
      await unseal(attachmentFileKey(at('65')), 'old', 'old.opened');
      expect(File(at('old.opened')).lengthSync(), 65);
    });

    test('changed, cut short, of another kind or with another key: not opened, '
        'and nothing is left behind', () async {
      File(at('plain')).writeAsBytesSync(List.generate(200001, (i) => i % 253));
      final key = base64Decode((await seal('plain'))['key'] as String);
      final sealed = File(at('plain.rust')).readAsBytesSync();
      for (final (name, k, bytes) in [
        ('changed', key, Uint8List.fromList(sealed)..[100000] ^= 1),
        ('its end', key, Uint8List.fromList(sealed)..last ^= 1),
        ('its nonce', key, Uint8List.fromList(sealed)..[5] ^= 1),
        ('cut', key, sealed.sublist(0, sealed.length - 1)),
        ('short', key, sealed.sublist(0, 28)),
        ('empty', key, Uint8List(0)),
        ('version', key, Uint8List.fromList(sealed)..[0] = 3),
        ('key', Uint8List.fromList(key)..[0] ^= 1, sealed),
        ('short key', key.sublist(1), sealed),
        ('no key', Uint8List(0), sealed),
      ]) {
        File(at('bad')).writeAsBytesSync(bytes);
        await expectLater(unseal(k, 'bad', 'out'), throwsStateError,
            reason: name);
        expect([File(at('out')).existsSync(), File(at('out.part')).existsSync()],
            [false, false], reason: name);
      }
      await expectLater(unseal(key, 'nowhere', 'out'), throwsStateError);
      await expectLater(seal('nowhere'), throwsStateError);
      expect(File(at('nowhere.rust')).existsSync(), isFalse);
      // nowhere to put it: the disk is full, say
      await expectLater(
          unseal(key, 'plain.rust', 'no such folder/out'), throwsStateError);
    });
  }, skip: skipCore);
}
