import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vartalap/screens/chats/connection_banner.dart';

void main() {
  test('each way the socket fails reads as its cause', () {
    String title(Object e) => describeConnectError(e).title;
    expect(
        title(const WebSocketException(
            "Connection to 'https://x/wss#' was not upgraded to websocket",
            403)),
        'Vartalap is blocked on this network');
    expect(title(const WebSocketException('', 522)),
        "Vartalap's server isn't answering");
    expect(title(const WebSocketException('', 404)), "Vartalap can't connect");
    expect(title(const HandshakeException('CERTIFICATE_VERIFY_FAILED')),
        'Secure connection blocked');
    expect(title(const SocketException("Failed host lookup: 'x'")),
        "Can't find Vartalap's server");
    expect(title(const SocketException('Connection refused')),
        "Can't reach Vartalap's server");
    expect(title(TimeoutException('20 s')), "Can't reach Vartalap's server");
    expect(title(StateError('?')), "Vartalap can't connect");

    final technical =
        describeConnectError(StateError('accesskey.eyJhbGc secret')).technical;
    expect(technical, isNot(contains('eyJhbGc')));
  });
}
