import 'dart:async';
import 'dart:io';

import 'package:fixnum/fixnum.dart' as fixnum;
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:vartalap/main.dart' show pullPendingPages;
import 'package:vartalap_proto/vartalap_proto.dart' as pb;
import 'package:vartalap_store/vartalap_store.dart';
import 'package:vartalap_sync/vartalap_sync.dart';
import 'package:vartalap_transport/vartalap_transport.dart';

/// The pull after a connect, and the live frames held behind it.
void main() {
  late HttpServer server;
  late WsTransport ws;
  late RestTransport rest;
  late ChatStore store;
  late InboundReceiver receiver;
  WebSocket? socket;
  var live = 0;

  /// Answers `sync/pending`; unset, it is never answered.
  void Function(HttpRequest)? onPending;

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    onPending = null;
    live = 0;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      if (WebSocketTransformer.isUpgradeRequest(req)) {
        socket = await WebSocketTransformer.upgrade(req,
            protocolSelector: (protocols) => protocols.first);
      } else {
        onPending?.call(req);
      }
    });
    final base = Uri.parse('http://127.0.0.1:${server.port}');
    final auth = AuthClient(baseUrl: base)
      ..restoreSession(accesskey: 'k', userId: '000000001', deviceId: 'd');
    ws = WsTransport(endpoint: base.replace(scheme: 'ws'), auth: auth);
    rest = RestTransport(
        baseUrl: base, auth: auth, silence: const Duration(milliseconds: 300));
    store = await ChatStore.open(path: inMemoryDatabasePath);
    receiver = InboundReceiver(
        store: store, pushes: ws.pushes, localUserId: '000000001');
    await receiver.start();
    ws.pushes.listen((_) => live++);
  });

  tearDown(() async {
    await receiver.stop();
    await ws.dispose();
    await rest.dispose();
    await store.close();
    await server.close(force: true);
  });

  Future<void> sendLive() async {
    while (socket == null) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    final id = List<int>.filled(16, 0)
      ..[6] = 0x70
      ..[8] = 0x80
      ..[15] = 1;
    socket!.add(pb.WsEnvelope(
      type: pb.WsType.WS_PUSH,
      push: pb.Envelope(
          opId: id, channelId: id, serverTimestampMs: fixnum.Int64(1)),
    ).writeToBuffer());
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }

  test('a pull the server never answers lets the live messages go', () async {
    await ws.start();
    var unanswered = false;
    final pull = pullPendingPages(rest, ws, receiver,
        onUnanswered: () => unanswered = true);
    await sendLive();
    expect(live, 0, reason: 'held while the pull may bring what is older');
    await pull.timeout(const Duration(seconds: 2));
    await pumpEventQueue();
    expect(unanswered, isTrue);
    expect(live, 1);
  });

  test('a page that keeps coming is waited for, however slow', () async {
    onPending = (req) async {
      final page = pb.PendingPage(more: false).writeToBuffer();
      req.response.headers.contentLength = page.length + 4;
      req.response.bufferOutput = false;
      req.response.add(page);
      // an unknown field, in pieces: 4 x 150 ms, past the 300 ms of silence
      for (final byte in [0xf8, 0x06, 0xf8, 0x06]) {
        await Future<void>.delayed(const Duration(milliseconds: 150));
        req.response.add([byte]);
      }
      await req.response.close();
    };
    final clock = Stopwatch()..start();
    var unanswered = false;
    await pullPendingPages(rest, ws, receiver,
        onUnanswered: () => unanswered = true);
    expect(clock.elapsedMilliseconds, greaterThan(500));
    expect(unanswered, isFalse);
  });

  test('a page from before the app was up is asked after once more, and only '
      'then the socket lets go', () async {
    // what came between that page and the socket is in neither
    final asked = Completer<HttpRequest>();
    onPending = asked.complete;
    var quick = 0;
    rest.quicker = (_, __) async => quick++ > 0
        ? null
        : (page: pb.PendingPage().writeToBuffer(), again: true);
    await ws.start();
    final pull = pullPendingPages(rest, ws, receiver);
    final request = await asked.future;
    await sendLive();
    expect(live, 0);
    await request.response.close();
    await pull;
    await pumpEventQueue();
    expect((live, quick), (1, 2));
  });

  test('a pull from before the socket leaves its frames to the next', () async {
    final asked = Completer<HttpRequest>();
    onPending = asked.complete;
    final early = pullPendingPages(rest, ws, receiver);
    final request = await asked.future;
    await ws.start();
    await sendLive();
    request.response.add(pb.PendingPage().writeToBuffer());
    await request.response.close();
    await early;
    await pumpEventQueue();
    expect(live, 0);

    onPending = (req) => req.response.close();
    await pullPendingPages(rest, ws, receiver);
    await pumpEventQueue();
    expect(live, 1);
  });
}
