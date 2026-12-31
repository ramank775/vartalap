/// What makes a push wake's requests quick (docs/TICK_LATENCY.md).
library vartalap.services.wake_client;

import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:http/retry.dart';

/// A client whose connection to [server] is on its way from this call on, so
/// a wake opens it while it opens the chats, not after. Only the first
/// request takes it; the rest connect as usual.
/// ponytail: a proxy set in the environment is not used; phones have none.
http.Client connectingClient(Uri server) {
  Future<ConnectionTask<Socket>> open(Uri url) => url.scheme == 'https'
      ? SecureSocket.startConnect(url.host, url.port)
      : Socket.startConnect(url.host, url.port);
  Future<ConnectionTask<Socket>>? early = open(server);
  // failing before anyone asks for it is no uncaught error
  early.then((task) => task.socket.ignore(), onError: (Object _) {});
  return IOClient(HttpClient()
    ..connectionFactory = (url, _, __) {
      final ready = url.origin == server.origin ? early : null;
      if (ready != null) early = null;
      return ready ?? open(url);
    });
}

/// [inner], but a request whose connection breaks goes out again at once, on
/// a new one. Android cuts a sleeping app's connections, and the first
/// request after that finds out. Only for requests that may arrive twice: a
/// fetch, and ops, which the server knows by their op_id.
http.Client repeatingClient(http.Client inner) => RetryClient(
      inner,
      retries: 1,
      when: (_) => false,
      whenError: (e, _) => e is http.ClientException || e is IOException,
      delay: (_) => Duration.zero,
    );
