/// A push wake, and an app, that ask the server themselves (packages/vartalap_core/rust/vartalap/
/// src/online.rs), over TLS to a server here. That its first packet carries the
/// question is in rust/net/src/tests.rs: Dart's server takes no early data.
/// Needs `cargo build --examples` in packages/vartalap_core/rust, and openssl.
library vartalap.services.rust_online_test;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:vartalap_proto/vartalap_proto.dart' as pb;
import 'package:vartalap_sync/vartalap_sync.dart';

import '../core_process.dart';
import 'two_phones.dart';

const alice = '0a11ce001', bob = '0b0b00002';
final dm = dmChannelId(alice, bob);

void main() {
  sqfliteFfiInit();
  final skip = File(kWake).existsSync() || Platform.environment['CI'] == 'true'
      ? null
      : 'cargo build --examples in packages/vartalap_core/rust';

  late Directory dir;
  late FakeClock clock;
  late Phone a, b;
  late Server server;
  late HttpServer https;

  /// What came over TLS: the path, and whose it says it is.
  final came = <(String, String?)>[];
  Map<String, Object?> online({int? port}) => {
        'url': 'https://localhost:${port ?? https.port}',
        'headers': {'Authorization': 'Bearer a', 'x-app-build': '7'},
        'roots': '${dir.path}/cert.pem',
      };

  Future<void> certificate(String name) async {
    final made = await Process.run('openssl', [
      ...['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '2'],
      ...['-subj', '/CN=localhost', '-addext', 'subjectAltName=DNS:localhost'],
      ...['-keyout', '${dir.path}/$name.key', '-out', '${dir.path}/$name.pem'],
    ]);
    expect(made.exitCode, 0, reason: '${made.stderr}');
  }

  /// The server on [port], showing the certificate [name].
  Future<HttpServer> serve(int port, String name) async {
    final https = await HttpServer.bindSecure(
        'localhost',
        port,
        SecurityContext(withTrustedRoots: false)
          ..useCertificateChain('${dir.path}/$name.pem')
          ..usePrivateKey('${dir.path}/$name.key'));
    https.listen((request) async {
      came.add((request.uri.path, request.headers.value('authorization')));
      final body = [for (final part in await request.toList()) ...part];
      final answer =
          server.handle(bob, request.method, '${request.uri}', body)!;
      request.response.statusCode = answer.$1;
      request.response.add(answer.$2);
      await request.response.close();
    });
    return https;
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('rust_online');
    clock = FakeClock(kStart);
    published.clear();
    a = await Phone.on(
        dir, alice, '0190aaaa-0000-4000-8000-00000000000a', clock);
    b = await Phone.on(dir, bob, '0190aaaa-0000-4000-8000-00000000000b', clock);
    server = Server(clock)..devices.addAll({alice: a.device, bob: b.device});
    await a.dm(bob);
    await b.dm(alice);
    await certificate('cert');
    came.clear();
    https = await serve(0, 'cert');
  });
  tearDown(() async {
    await a.close();
    await b.close();
    await https.close(force: true);
    await dir.delete(recursive: true);
  });

  /// What [b]'s phone was asked to ask, as [Wakes.wakeRust] has it do.
  final nobody = Server(FakeClock(kStart));
  Future<List<String?>> texts() async => [
        for (final m in (await b.store.fetchChannelMessages(dm)).reversed)
          m.body
      ];

  test('the fetch and the receipts go over one connection, and it leaves '
      'something for the next', () async {
    await a.write(dm, 'are you there?');
    await a.wakeDart(server);
    nobody.asked.clear();
    var wake = await b.wakeRust(nobody, online: online());
    expect((wake.app, wake.later), (null, null));
    expect(await texts(), ['are you there?']);
    expect(came, [
      ('/v3.0/sync/pending', 'Bearer a'),
      ('/wss/ops', 'Bearer a'),
    ]);
    expect(nobody.asked, isEmpty);
    expect(wake.log.where((l) => l.startsWith('HTTPS: ')), hasLength(1));
    expect(await b.held('https'), ['https://localhost:${https.port}']);

    await a.write(dm, 'again');
    await a.wakeDart(server);
    wake = await b.wakeRust(nobody, online: online());
    expect(wake.app, isNull);
    expect(await texts(), ['are you there?', 'again']);
  }, skip: skip);

  test('nobody there, or a stranger: the phone asks its own way', () async {
    final port = https.port;
    HttpServer? stranger;
    for (final strange in [false, true]) {
      if (strange) https = await serve(port, 'cert');
      // it knows the server by now, and has something of it to start on
      expect((await b.wakeRust(nobody, online: online())).app, isNull);
      expect(await b.held('https'), ['https://localhost:$port']);
      await https.close(force: true);
      if (strange) {
        await certificate('other');
        stranger = await serve(port, 'other');
      }
      came.clear();
      await a.write(dm, 'hello');
      await a.wakeDart(server);
      server.asked.clear();
      final wake = await b.wakeRust(server, online: online(port: port));
      expect((wake.app, wake.later), (null, null));
      expect(server.asked, hasLength(2));
      expect(came, isEmpty, reason: 'nor is it told who we are');
      expect(await b.held('https'),
          strange ? isEmpty : ['https://localhost:$port'],
          reason: 'what was kept may be why, if someone is there');
    }
    await stranger!.close(force: true);
    expect(await texts(), ['hello', 'hello']);
  }, skip: skip);

  test('one that takes the call and says nothing: the app has to, in time',
      () async {
    final silent = await ServerSocket.bind('localhost', 0);
    final held = <Socket>[];
    silent.listen(held.add);
    final took = Stopwatch()..start();
    final wake = await b.wakeRust(server, online: online(port: silent.port));
    expect(wake.app, 'no answer');
    expect(server.asked, isEmpty, reason: 'no time for another way');
    expect(took.elapsed, lessThan(const Duration(seconds: 8)));
    for (final socket in held) {
      socket.destroy();
    }
    await silent.close();
  }, skip: skip);

  group('the app', () {
    late CoreProcess core;
    setUp(() async => core = await CoreProcess.open(
        db: b.path, user: bob, device: b.device, key: b.key));
    tearDown(() => core.close());

    /// What Android does as the app is opened, before Flutter.
    Future<void> opening({int? port}) => core.now({
          ...online(port: port),
          'job': 'fetch',
          'db': b.path,
          'user': bob,
          'device': b.device,
          'key': base64Encode(b.key),
        });

    /// How many ops came, if it was answered, and whether to ask again.
    Future<(int?, bool)> fetch({int since = 0, int? port}) async {
      final said = await core.fetch({...online(port: port), 'since': since});
      final page = said['page'] as String?;
      final ops = page == null
          ? null
          : pb.PendingPage.fromBuffer(base64Decode(page)).envelopes.length;
      return (ops, said['again'] as bool);
    }

    test('finds its first fetch answered, and asks on', () async {
      await a.write(dm, 'one');
      await a.wakeDart(server);
      await opening();
      expect(came, [('/v3.0/sync/pending', 'Bearer a')]);
      await a.write(dm, 'two');
      await a.wakeDart(server);
      expect(await fetch(), (1, true));
      expect(came, hasLength(1), reason: 'that was from before');
      expect(await fetch(), (2, false));
      expect(came, hasLength(2));
      expect(await b.held('https'), ['https://localhost:${https.port}']);
    });

    test('a fetch from elsewhere, or for someone else, is not its', () async {
      await opening();
      expect((await fetch(since: 5)).$2, isFalse);
      await opening();
      final said = await core.fetch({
        ...online(),
        'headers': {'Authorization': 'Bearer z'},
        'since': 0,
      });
      expect(said['again'], isFalse);
      expect(came.last.$2, 'Bearer z');
    });

    test('nobody there: it says so, and keeps what it had', () async {
      await fetch();
      await fetch();
      final port = https.port;
      await https.close(force: true);
      await opening(port: port);
      expect(await fetch(port: port), (null, false));
      expect(await b.held('https'), ['https://localhost:$port']);
      https = await serve(port, 'cert');
      expect(await fetch(), (0, false));
    });
  }, skip: skip ?? skipCore);
}
