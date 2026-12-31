/// A push wake's connection: opened early, used by the first request, and
/// repeated at once when it breaks.
library vartalap.services.wake_client_test;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:vartalap/services/wake_client.dart';

void main() {
  // the test's own HttpClient answers 400 to everything
  setUp(() => HttpOverrides.global = null);

  /// Answers requests with `ok`, but hangs up on the first [cut] of them.
  Future<({Uri url, List<Socket> connections, List<int> requests})> server(
      {int cut = 0}) async {
    final connections = <Socket>[];
    final requests = <int>[];
    final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(listener.close);
    listener.listen((socket) {
      connections.add(socket);
      final n = connections.length;
      socket.listen((_) {
        requests.add(n);
        if (requests.length <= cut) return socket.destroy();
        socket.write('HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok');
      }, onError: (Object _) {});
    });
    return (
      url: Uri.parse('http://127.0.0.1:${listener.port}/'),
      connections: connections,
      requests: requests,
    );
  }

  test('the connection is there before the first request, which uses it',
      () async {
    final s = await server();
    final client = connectingClient(s.url);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(s.connections, hasLength(1));
    expect(s.requests, isEmpty);
    expect((await client.get(s.url)).body, 'ok');
    expect(s.requests, [1]);
    expect(s.connections, hasLength(1));
    client.close();
  });

  test('a request that is cut off goes out again at once', () async {
    final s = await server(cut: 1);
    final client = repeatingClient(connectingClient(s.url));
    final took = Stopwatch()..start();
    expect((await client.post(s.url, body: 'receipt')).body, 'ok');
    expect(s.requests, [1, 2], reason: 'the second on a new connection');
    expect(took.elapsedMilliseconds, lessThan(500));
    client.close();
  });

  test('once: a server that keeps hanging up is an error', () async {
    final s = await server(cut: 9);
    final client = repeatingClient(connectingClient(s.url));
    await expectLater(
        client.get(s.url), throwsA(isA<http.ClientException>()));
    expect(s.requests, hasLength(2));
    client.close();
  });

  test('no server: the early try fails quietly, the request says so',
      () async {
    final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final url = Uri.parse('http://127.0.0.1:${s.port}/');
    await s.close();
    final client = connectingClient(url);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await expectLater(client.get(url), throwsA(isA<http.ClientException>()));
    client.close();
  });
}
