import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:vartalap_proto/vartalap_proto.dart' as pb;

import 'ack.dart';
import 'auth_token_provider.dart';
import 'transport.dart';
import 'wire.dart';

/// REST adapter per SPIKE_B_SYNC.md §7a (REST side) and
/// SYNC_PROTOCOL.md §11.
///
/// - One HTTPS request per op (no batching — §11.5).
/// - Bearer auth; body is the op payload augmented with `op_id`
///   (SYNC_PROTOCOL.md §11.2; its UUIDv7 carries the client's clock,
///   decision 218).
/// - HTTP status → [AckOutcome] per §8.1:
///     2xx → [AckSuccess]
///     401 → [AckAuthFailure]
///     4xx → [AckPermanentReject]
///     5xx → [AckTransientReject] (502/503/504 retriable)
class RestTransport implements Transport {
  final Uri baseUrl;
  final AuthTokenProvider auth;
  final http.Client _client;
  final bool _ownsClient;

  final _ackCtrl = StreamController<AckFrame>.broadcast();
  final _stateCtrl = StreamController<TransportState>.broadcast();

  /// How long [pullPendingSync] waits with nothing arriving. Not for the
  /// whole page: a full one over 2G takes longer, and would never land.
  final Duration silence;

  /// A way that may be quicker to what [pullPendingSync] asks for, tried first:
  /// the page, or null. Given up once it let us down three times in a row where
  /// our own way did not. [again]: what it has is from before it was asked.
  Future<({Uint8List page, bool again})?> Function(
      int since, Map<String, String> headers)? quicker;
  int _letDown = 0;

  bool _disposed = false;
  StreamSubscription<bool>? _connectivitySub;

  // Connectivity-backed: `disconnected` when the injected stream reports
  // no network, `connected` otherwise (SPIKE_B §7). The stream's value is
  // a plain bool ("has some network path") rather than a `connectivity_plus`
  // type directly, so this pure-Dart package doesn't need a Flutter-only
  // dependency — the app wires `Connectivity().onConnectivityChanged` into
  // it at construction time (see main.dart). No stream injected → treated
  // as always connected, matching the previous hard-coded behavior; wire
  // failures still surface via the ACK stream (transient on IO error).
  TransportState _state = TransportState.connected;

  RestTransport({
    required this.baseUrl,
    required this.auth,
    http.Client? httpClient,
    Stream<bool>? connectivityStream,
    this.silence = const Duration(seconds: 10),
  })  : _client = httpClient ?? http.Client(),
        _ownsClient = httpClient == null {
    _connectivitySub = connectivityStream?.listen(_onConnectivityChanged);
  }

  void _onConnectivityChanged(bool hasConnectivity) {
    final next =
        hasConnectivity ? TransportState.connected : TransportState.disconnected;
    if (_disposed || _state == next) return;
    _state = next;
    if (!_stateCtrl.isClosed) _stateCtrl.add(next);
  }

  @override
  Stream<AckFrame> get acks => _ackCtrl.stream;

  @override
  Stream<TransportState> get state => _stateCtrl.stream;

  @override
  TransportState get currentState => _state;

  Future<void> dispose() async {
    _disposed = true;
    await _connectivitySub?.cancel();
    if (_ownsClient) _client.close();
    await _ackCtrl.close();
    await _stateCtrl.close();
  }

  // ---- Outbound -------------------------------------------------------

  @override
  Future<void> send(OutboundFrame frame) async {
    if (_disposed) {
      throw StateError('RestTransport.send after dispose');
    }
    if (frame.ops.length != 1) {
      // Per SYNC_PROTOCOL.md §11.5 REST is strictly single-op.
      throw StateError(
        'RestTransport.send: expected 1 op, got ${frame.ops.length}',
      );
    }
    final op = frame.ops.single;
    final method = op.restMethod;
    final path = op.restPath;
    if (method == null || path == null) {
      throw StateError(
        'RestTransport.send: FramedOp missing restMethod/restPath — '
        'scheduler must populate these for REST ops',
      );
    }

    final token = auth.currentAccesskey;
    if (token == null) {
      throw StateError('RestTransport.send: no accesskey');
    }

    // §11.2 — every REST write body carries op_id merged with the
    // endpoint-specific payload.
    // The scheduler persists payload as JSON bytes. Empty payload (e.g.
    // DELETE) is fine — we just send the standard fields.
    Map<String, dynamic> body;
    if (op.payload.isEmpty) {
      body = <String, dynamic>{};
    } else {
      try {
        final decoded = jsonDecode(utf8.decode(op.payload));
        if (decoded is Map<String, dynamic>) {
          body = Map<String, dynamic>.from(decoded);
        } else {
          throw StateError(
            'RestTransport.send: payload is not a JSON object '
            '(got ${decoded.runtimeType})',
          );
        }
      } catch (e) {
        throw StateError('RestTransport.send: payload not JSON: $e');
      }
    }
    body['op_id'] = op.opId;

    final uri = baseUrl.resolve(path);
    final headers = <String, String>{
      'Authorization': 'Bearer $token',
      'Content-Type': 'application/json',
      'Accept': 'application/json',
      ...attestationHeader(auth),
    };

    // Issue the request — failures are handed back via `acks`, not via
    // a throw. The only throw-path is "couldn't queue at all": no
    // network library, no auth token, no path. Wire errors become
    // AckTransientReject so the scheduler retries with backoff.
    unawaited(_issue(
      method: method,
      uri: uri,
      headers: headers,
      body: jsonEncode(body),
      opId: op.opId,
    ));
  }

  Future<void> _issue({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    required String body,
    required String opId,
  }) async {
    http.Response resp;
    try {
      resp = await _send(method, uri, headers, body);
    } catch (e) {
      // Network failure before we got an HTTP status. Treat as transient
      // per SPIKE_B §7 (ACK taxonomy); scheduler backs off and retries.
      _emit(AckFrame(
        opId: opId,
        outcome: AckTransientReject(reason: 'network_error:${e.runtimeType}'),
      ));
      return;
    }

    final reason = _parseErrorCode(resp);
    if (resp.statusCode >= 300) {
      print('RestTransport: $method ${uri.path} answered ${resp.statusCode}'
          '${reason == null ? '' : ' $reason'}');
    }
    final outcome = classifyHttpStatus(resp.statusCode, reason: reason);
    _emit(AckFrame(opId: opId, outcome: outcome));
  }

  Future<http.Response> _send(
    String method,
    Uri uri,
    Map<String, String> headers,
    String body,
  ) {
    switch (method.toUpperCase()) {
      case 'GET':
        return _client.get(uri, headers: headers);
      case 'POST':
        return _client.post(uri, headers: headers, body: body);
      case 'PATCH':
        return _client.patch(uri, headers: headers, body: body);
      case 'PUT':
        return _client.put(uri, headers: headers, body: body);
      case 'DELETE':
        return _client.delete(uri, headers: headers, body: body);
      default:
        throw ArgumentError('RestTransport: unsupported method $method');
    }
  }

  /// Pull `error.code` off an AUTH_CONTRACT §11 error envelope for
  /// non-2xx responses. Returns null if the body is empty, not JSON, or
  /// doesn't carry the expected shape.
  String? _parseErrorCode(http.Response resp) {
    if (resp.statusCode >= 200 && resp.statusCode < 300) return null;
    if (resp.body.isEmpty) return null;
    try {
      final decoded = jsonDecode(resp.body);
      if (decoded is Map<String, dynamic>) {
        final err = decoded['error'];
        if (err is Map<String, dynamic>) {
          final code = err['code'];
          if (code is String && code.isNotEmpty) return code;
        }
      }
    } catch (_) {
      // Non-JSON body (HTML from a reverse proxy, plain text) — no
      // code to extract. The transport's status-code classification
      // still stands.
    }
    return null;
  }

  void _emit(AckFrame frame) {
    if (!_ackCtrl.isClosed) _ackCtrl.add(frame);
  }

  /// Client-triggered sync pull (§10.6). Hits `GET
  /// /v3.0/sync/pending?since=` and returns one page of the envelopes
  /// for us stamped at or after [since] (inclusive: several can share a
  /// millisecond), oldest first, plus the server's `more` (frames past
  /// this page). The body is a protobuf `PendingPage` (decision 218);
  /// the envelopes come back in text form, a malformed one dropped. Reading removes nothing; the caller keeps
  /// [since]. Caller is responsible
  /// for feeding each returned envelope into the inbound apply pipeline
  /// (typically via [WsTransport.injectPush]). Returns null on transport
  /// failure or non-2xx so callers can fail open and retry on next tick
  /// — and so they never mistake "could not ask" for "nothing new". With
  /// `again` there may be more by now ([quicker]).
  Future<({List<InboundEnvelope> envelopes, bool more, bool again})?>
      pullPendingSync({
    int since = 0,
  }) async {
    if (_disposed) return null;
    final token = auth.currentAccesskey;
    if (token == null) return null;
    final headers = {
      'Authorization': 'Bearer $token',
      ...attestationHeader(auth),
    };
    final quicker = _letDown < 3 ? this.quicker : null;
    if (quicker != null) {
      try {
        final quick = await quicker(since, headers);
        if (quick != null) {
          _letDown = 0;
          return _pageOf(quick.page, again: quick.again);
        }
      } catch (e) {
        print('RestTransport: asking myself: $e');
      }
    }
    final uri = baseUrl.resolve('/v3.0/sync/pending?since=$since');
    final http.Response resp;
    try {
      final request = http.Request('GET', uri)
        ..headers.addAll({...headers, 'Accept': 'application/x-protobuf'});
      final answer = await _client.send(request).timeout(silence);
      resp = http.Response.bytes(
          await http.ByteStream(answer.stream.timeout(silence)).toBytes(),
          answer.statusCode);
    } catch (_) {
      return null;
    }
    if (resp.statusCode != 200) {
      print('RestTransport: GET ${uri.path} answered ${resp.statusCode}');
      return null;
    }
    if (quicker != null) _letDown++;
    return _pageOf(resp.bodyBytes);
  }

  ({List<InboundEnvelope> envelopes, bool more, bool again})? _pageOf(
      Uint8List body,
      {bool again = false}) {
    final pb.PendingPage page;
    try {
      page = pb.PendingPage.fromBuffer(body);
    } catch (_) {
      return null;
    }
    return (
      envelopes: [
        for (final env in page.envelopes)
          if (inboundOrNull(env) case final inbound?) inbound,
      ],
      more: page.more,
      again: again,
    );
  }
}

/// Map an HTTP response to the internal ACK taxonomy per §8.1.
///
/// Pure function so the sync package can reuse the mapping in tests
/// without a live HTTP client.
AckOutcome classifyHttpStatus(int status, {String? reason}) {
  if (status >= 200 && status < 300) {
    return const AckSuccess();
  }
  if (status == 401) return const AckAuthFailure();
  // 426: this build is refused (decision 192). The op waits for the
  // updated app instead of failing.
  if (status == 426 || status == 502 || status == 503 || status == 504) {
    return AckTransientReject(reason: reason);
  }
  if (status >= 400 && status < 500) {
    return AckPermanentReject(reason: reason ?? 'http_$status');
  }
  // All other 5xx — treat as transient.
  return AckTransientReject(reason: reason ?? 'http_$status');
}
