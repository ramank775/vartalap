/// Two phones on the Rust core and a REAL chat-server: their keys, a first
/// message and its answer, a group, in the new encryption (SYNC_PROTOCOL §6a.9).
/// With a server from before chat-server #136 the keys take two questions.
///
///   REAL_SERVER_URL=http://localhost:8086 \
///     flutter test test/integration/real_keys_test.dart
///
/// The server has to run with --expose-dev-otp. Needs `cargo build --examples`.
library vartalap.real_keys_test;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:vartalap/services/auth_service.dart';
import 'package:vartalap_crypto/vartalap_crypto.dart';
import 'package:vartalap_proto/vartalap_proto.dart' as pb;
import 'package:vartalap_store/vartalap_store.dart';
import 'package:vartalap_sync/vartalap_sync.dart';
import 'package:vartalap_transport/vartalap_transport.dart';

import '../core_process.dart';
import '../services/two_phones.dart';

final _url = Platform.environment['REAL_SERVER_URL'] ?? '';

class _Real extends Server {
  _Real(super.clock);
  final who = <String, AuthClient>{};

  @override
  Future<(int, List<int>)?> answer(
      String user, String method, String path, List<int> body) async {
    final answer =
        await who[user]!.ask(path, method == 'GET' ? null : utf8.decode(body));
    asked.add('$method ${path.split('?').first} ${answer.$1}');
    return answer;
  }

  /// What the server has for [user], by kind (the payload's third byte).
  Future<List<int>> kindsFor(String user) async {
    final (_, body) = (await who[user]!.ask('/v3.0/sync/pending?since=0', null));
    return [
      for (final env in pb.PendingPage.fromBuffer(body).envelopes)
        if (env.payload.first == 0x45) env.payload[2]
    ];
  }
}

void main() {
  sqfliteFfiInit();
  // the real network, not the test binding's
  HttpOverrides.global = null;
  final random = Random.secure();

  test('first message, answer and group, in the new encryption', () async {
    final dir = await Directory.systemTemp.createTemp('real_keys');
    final clock = FakeClock(DateTime.now().millisecondsSinceEpoch);
    final server = _Real(clock);
    Future<(Phone, AuthClient)> signUp() async {
      FlutterSecureStorage.setMockInitialValues({});
      final base = Uri.parse(_url);
      final client = AuthClient(baseUrl: base);
      final auth = AuthService(client: client);
      await auth.init();
      final number = '+1555${random.nextInt(9000000) + 1000000}';
      await auth.sendOtp(number);
      final said = await http.get(base.resolve(
          '/v3.0/auth/dev/otp?phone=${Uri.encodeQueryComponent(number)}'));
      await auth.verifyOtp(
          number, (jsonDecode(said.body) as Map)['code'] as String);
      await auth.setUsername('k${random.nextInt(1 << 30)}');
      final user = auth.currentUserId!;
      server.who[user] = client;
      final phone = await Phone.on(dir, user, client.deviceId!, clock);
      final core = await CoreProcess.open(
          db: phone.path, user: user, device: phone.device, key: phone.key);
      await ensureKeysPublished(phone.store.db, phone.records, client,
          core: ({required bool more}) async {
        final said = await core.ask({
          'keys': {'now': clock.nowMs(), 'more': more}
        });
        return E2eeKeyUpload.fromJson(said['upload'] as Map<String, dynamic>);
      });
      await core.close();
      return (phone, client);
    }

    final (a, clientA) = await signUp();
    final (b, clientB) = await signUp();
    final dm = dmChannelId(a.user, b.user);
    expect(await clientA.sendInvite(b.user), 'sent');
    await clientB.acceptInvite(dm);
    await a.dm(b.user);
    await b.dm(a.user);

    Future<void> both() async {
      for (final phone in [a, b, a]) {
        final wake = await phone.wakeRust(server);
        expect((wake.app, wake.later), (null, null), reason: '${wake.log}');
      }
    }

    final hi = await a.write(dm, 'hi');
    await both();
    final keys = [...server.asked.where((q) => q.contains('/keys/'))];
    print('asked for the keys: $keys');
    expect(keys.last, 'POST /v3.0/keys/${b.user}/claim 200');
    expect((await a.store.fetchMessage(hi))!.state, MessageState.delivered);
    await b.write(dm, 'hi too');
    await b.wakeRust(server);
    await both();
    await a.write(dm, 'so it works');
    await both();
    for (final phone in [a, b]) {
      expect([
        for (final m in (await phone.store.fetchChannelMessages(dm)).reversed)
          if (m.contentType != kGroupEventType) m.body
      ], ['hi', 'hi too', 'so it works']);
    }
    expect((await server.kindsFor(b.user)).toSet(), {7, 8});
    expect((await server.kindsFor(a.user)).toSet(), {8});
    expect(server.asked.where((q) => q.contains('/keys/')), hasLength(keys.length));
    await a.close();
    await b.close();
    await dir.delete(recursive: true);
  },
      skip: _url.isEmpty ? 'REAL_SERVER_URL is not set' : skipCore,
      timeout: const Timeout(Duration(minutes: 2)));
}
