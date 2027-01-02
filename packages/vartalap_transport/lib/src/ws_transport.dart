import 'dart:async';
import 'dart:io' show WebSocketException;
import 'dart:math';
import 'dart:typed_data';

import 'package:vartalap_proto/vartalap_proto.dart' as pb;
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'ack.dart';
import 'app_build.dart';
import 'auth_token_provider.dart';
import 'transport.dart';
import 'wire.dart';

/// WS adapter per SPIKE_B_SYNC.md §7a (WS side) and SYNC_PROTOCOL.md
/// §5.
///
/// - `wss://<host>/wss`, `Sec-WebSocket-Protocol: accesskey.<token>`
///   subprotocol auth.
/// - Frames carry `WsEnvelope` protos; `WS_OP` up (batched up to 20
///   envelopes per frame, §5a), `WS_ACK` / `WS_PUSH` / `WS_ERROR` /
///   `WS_REAUTH_REQUIRED` down.
/// - Only `chat_payload` ops ride this transport. Server never parses
///   `Envelope.payload` (§6a).
///
/// Reconnect is automatic with exponential backoff (1s → 30s, jittered)
/// on unintended disconnects. In-flight ops are NOT re-issued — that's
/// the scheduler's job (SPIKE_B §5 Flow C).
class WsTransport implements Transport {
  final Uri endpoint;
  final AuthTokenProvider auth;

  final _ackCtrl = StreamController<AckFrame>.broadcast();
  final _stateCtrl = StreamController<TransportState>.broadcast();
  final _pushCtrl = StreamController<InboundEnvelope>.broadcast();

  /// Fires when the server sends a WS_REAUTH_REQUIRED frame. The auth
  /// layer subscribes and runs a session refresh; the WS will reconnect
  /// on its existing schedule and pick up the freshened accesskey
  /// during the next handshake. Race-tolerant: if reconnect fires
  /// before refresh completes the server will WS_REAUTH_REQUIRED again
  /// and the cycle continues until the new key is in place. AUTH_CONTRACT
  /// §6.3/4.
  final StreamController<void> _reauthCtrl =
      StreamController<void>.broadcast();
  Stream<void> get reauthRequired => _reauthCtrl.stream;

  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _wsSub;
  TransportState _state = TransportState.disconnected;

  bool _disposed = false;

  /// While true, inbound WS_PUSH and WS_ACK frames are buffered instead
  /// of being emitted onto [pushes] / [acks]. The client flips this on
  /// at every [TransportState.connected] transition and flips it off
  /// (flushing the buffer in arrival order) after [pullPendingSync]
  /// has injected all server-queued envelopes. This keeps the apply
  /// order correct: a server-queued ChannelCreated must land before
  /// any live message that depends on it. ACKs for the client's own
  /// in-flight ops are buffered too — the scheduler can't act on them
  /// until the projection catches up either.
  bool _buffering = false;
  final List<InboundEnvelope> _pushBuffer = [];
  final List<AckFrame> _ackBuffer = [];

  /// Monotonic reconnect-attempt counter used for backoff pacing. Reset
  /// on every successful `connected` transition.
  int _reconnectAttempt = 0;
  Timer? _reconnectTimer;

  /// The connect in flight, by number: one that finishes after a newer
  /// one began, or after [stop], is closed instead of used.
  int _attempt = 0;
  final _connectingFor = Stopwatch();

  /// Why the upgrade keeps failing: the last error (the cause, unwrapped
  /// from web_socket_channel's exception), how many failed in a row and
  /// since when. Set before the `disconnected` it causes, so a
  /// listener of [state] reads it; cleared once one succeeds or on
  /// [stop]. The chat list says why from it (decision 269).
  ({Object error, int count, DateTime since})? failure;

  /// Random source for backoff jitter. Seedable for deterministic tests
  /// (though the transport tests don't currently exercise backoff).
  final Random _rng;

  WsTransport({
    required this.endpoint,
    required this.auth,
    this.appBuild,
    Random? random,
    this.ackSilence = const Duration(seconds: 10),
    this.pongWithin = const Duration(seconds: 3),
  }) : _rng = random ?? Random();

  /// How long a sent op may go unacked before the socket is taken for
  /// dead. A live server acks in well under a second. A socket the
  /// network dropped (WiFi to mobile, a handover) can still take our
  /// writes, and even keep delivering to us, while nothing we send
  /// arrives; the 30 s ping notices only after 30 to 60 s, and the
  /// scheduler's ack timeout after 30 to 40. That was the slow ✓✓: the
  /// peer's delivery receipt sat on such a socket.
  final Duration ackSilence;

  /// How long [checkAlive] gives the server to answer.
  final Duration pongWithin;

  /// Runs from a ping for [pongWithin], answered or not: no more than one
  /// ping in that time, and one after it for what came up meanwhile.
  Timer? _pongWait;
  final _pinged = Stopwatch();
  bool _ponged = false;
  bool _pingAgain = false;

  /// The last silence may have been a slow network, not a dead socket:
  /// the next answer gets three times as long, until one is quick again.
  /// Otherwise a weak signal, which reports changes all the time, would
  /// have us drop one working socket after another.
  bool _slowLink = false;

  /// Ops sent on this socket the server has not acked yet, and the
  /// timer that gives up on it ([ackSilence]).
  final Set<String> _unacked = {};
  Timer? _ackWatch;

  /// Sent on the upgrade; told when the server refuses this build.
  final AppBuild? appBuild;

  @override
  Stream<AckFrame> get acks => _ackCtrl.stream;

  @override
  Stream<TransportState> get state => _stateCtrl.stream;

  @override
  TransportState get currentState => _state;

  /// Inbound chat-content fanout. `WS_PUSH` frames are surfaced here for
  /// the future inbound-receiver layer (step 9+). Not part of the
  /// `Transport` contract — the scheduler only consumes [acks].
  Stream<InboundEnvelope> get pushes => _pushCtrl.stream;

  /// Inject an envelope onto the [pushes] stream. Used by the
  /// client-triggered sync pull (REST `GET /v3.0/sync/pending`) to
  /// deliver server-queued frames through the same fanout pipeline as
  /// live WS_PUSH frames — `InboundReceiver` doesn't care which path
  /// the envelope arrived on; dedup is keyed on `op_id`.
  void injectPush(InboundEnvelope env) {
    if (_pushCtrl.isClosed) return;
    _pushCtrl.add(env);
  }

  /// Open the WS connection. Idempotent; safe to call multiple times.
  /// Errors on the initial upgrade surface as a transition to
  /// `disconnected`, which triggers reconnect.
  Future<void> start() async {
    if (_disposed) {
      throw StateError('WsTransport.start called after dispose');
    }
    await _connect();
  }

  /// The app is back on screen: if the socket is down, connect now on a
  /// clean slate. Android cuts a backgrounded app's network a few
  /// seconds after it leaves, so the retries meanwhile all fail
  /// ("Failed host lookup") and back off to 30 s. Without this the user
  /// came back to "Can't find Vartalap's server" and waited out that
  /// timer. Those failures say nothing about this network, so they go.
  /// A connect stuck since before is begun again too: one takes 0.3 s.
  Future<void> retryNow() async {
    if (_state == TransportState.connecting &&
        _connectingFor.elapsed > const Duration(seconds: 3)) {
      return networkChanged();
    }
    if (_disposed || _state != TransportState.disconnected) return;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _reconnectAttempt = 0;
    failure = null;
    await _connect();
  }

  /// The phone is on another network (Wi-Fi to mobile data, back from
  /// none): a socket, or a connect, from before is dead even while it
  /// looks up. The ping would take 30 to 60 s to say so, a connect 10 s.
  Future<void> networkChanged() async {
    if (_disposed) return;
    unawaited(_closeChannel());
    _onDisconnected();
    await retryNow();
  }

  /// The phone reported its network, the same kind as before: one Wi-Fi to
  /// another reads like that. Ask the server to answer, and take the
  /// socket for dead if it does not. Only the answer counts: a socket can
  /// go on delivering to us while nothing we send arrives ([ackSilence]).
  void checkAlive() {
    final channel = _channel;
    if (channel == null || _state != TransportState.connected) return;
    if (_pongWait != null) {
      _pingAgain = true;
      return;
    }
    _ponged = _pingAgain = false;
    _pinged
      ..reset()
      ..start();
    channel.sink.add('ping');
    _pongWait = Timer(_slowLink ? pongWithin * 3 : pongWithin, () {
      _pongWait = null;
      if (!_ponged) {
        // ignore: avoid_print
        print('WsTransport: no pong in ${_pinged.elapsedMilliseconds} ms, '
            'reconnecting');
        _slowLink = true;
        unawaited(networkChanged());
      } else if (_pingAgain) {
        checkAlive();
      }
    });
  }

  /// Close the socket and stop reconnecting, leaving the transport
  /// reusable — [start] re-opens it and the `pushes` / `acks` streams
  /// stay live so a bound InboundReceiver survives. Models the app
  /// losing the network or being backgrounded, where [dispose] (which
  /// is terminal) would be wrong.
  Future<void> stop() async {
    _attempt++;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _reconnectAttempt = 0;
    failure = null;
    await _closeChannel();
    _buffering = false;
    _pushBuffer.clear();
    _ackBuffer.clear();
    _handBackUnacked();
    _setState(TransportState.disconnected);
  }

  /// Close the connection and stop reconnecting. After dispose the
  /// streams are closed and the transport cannot be restarted.
  Future<void> dispose() async {
    _disposed = true;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _ackWatch?.cancel();
    _pongWait?.cancel();
    await _closeChannel();
    await _ackCtrl.close();
    await _stateCtrl.close();
    await _pushCtrl.close();
    if (!_reauthCtrl.isClosed) await _reauthCtrl.close();
  }

  Future<void> _connect() async {
    if (_disposed) return;
    // Up or on its way: a second socket for this device would make the
    // server replace one with the other (one socket per device), and
    // the replaced one's reconnect would replace the new one back.
    if (_state != TransportState.disconnected) return;
    final token = auth.currentAccesskey;
    if (token == null) {
      // No session yet — don't even try. Stay disconnected; the UI will
      // kick us once auth lands (step 7 has the AuthClient wire).
      _setState(TransportState.disconnected);
      return;
    }

    _setState(TransportState.connecting);
    final attempt = ++_attempt;
    _connectingFor
      ..reset()
      ..start();

    try {
      // §5.10: the server pings every 30 s, which only tells the
      // server. Our own ping closes a socket that died without a close
      // (network change, lost coverage), so we reconnect and pull.
      final socket = await IOWebSocketChannel.connect(
        endpoint,
        protocols: ['accesskey.$token'],
        // the device's attestation JWT on the handshake too (decision 297)
        headers: {...?appBuild?.headers, ...attestationHeader(auth)},
        pingInterval: const Duration(seconds: 30),
        // A network that drops packets would otherwise hold "Connecting…"
        // for the OS's TCP timeout, about two minutes per attempt. Longer
        // from the third on, for a link that is only that slow.
        connectTimeout: Duration(seconds: _reconnectAttempt < 2 ? 10 : 20),
      );
      // web_socket_channel v3: `ready` completes once the upgrade succeeds.
      await socket.ready;
      if (_disposed || attempt != _attempt) {
        await socket.sink.close();
        return;
      }
      _channel = socket;
      _reconnectAttempt = 0;
      failure = null;
      // Arm the buffer BEFORE announcing `connected` so any frame the
      // server sends out the gate is captured rather than fanned out.
      // The state-stream listener will trigger a sync pull and call
      // [endSyncBuffer] to flush.
      _buffering = true;
      _setState(TransportState.connected);

      _wsSub = socket.stream.listen(
        _onFrame,
        onError: (Object e, StackTrace st) {
          // Stream error — treat as disconnect and schedule reconnect.
          // ignore: avoid_print
          print('WsTransport: stream error: $e');
          _onDisconnected();
        },
        onDone: _onDisconnected,
        cancelOnError: true,
      );
    } catch (e) {
      if (attempt != _attempt) return;
      // Upgrade failed (401, DNS, refused, etc.). Schedule reconnect.
      // ignore: avoid_print
      print('WsTransport: connect failed: $e');
      final f = failure;
      failure = (
        error: e is WebSocketChannelException ? (e.inner ?? e) : e,
        count: (f?.count ?? 0) + 1,
        since: f?.since ?? DateTime.now()
      );
      _setState(TransportState.disconnected);
      // Decision 192: this build is refused; retrying cannot change that.
      if (upgradeStatus(e) == 426) {
        appBuild?.observe(426, null);
        return;
      }
      // An expired key (30 days) is refused here, not with
      // WS_REAUTH_REQUIRED: ask for a refresh like that frame does, or
      // this retries the dead key forever and nothing arrives until a
      // send fails. The reconnect picks up the new key.
      if (upgradeStatus(e) == 401 && !_reauthCtrl.isClosed) {
        _reauthCtrl.add(null);
      }
      _scheduleReconnect();
    }
  }

  /// The HTTP status a refused upgrade answered with, if any.
  static int? upgradeStatus(Object e) {
    final cause = e is WebSocketChannelException ? e.inner : e;
    return cause is WebSocketException ? cause.httpStatusCode : null;
  }

  Future<void> _closeChannel() async {
    final ch = _channel;
    _channel = null;
    final sub = _wsSub;
    _wsSub = null;
    await sub?.cancel();
    if (ch != null) {
      try {
        await ch.sink.close();
      } catch (_) {
        // Already closed or broken — nothing to do.
      }
    }
  }

  void _onDisconnected() {
    // ignore pile-ons — multiple disconnect signals collapse into one
    // reconnect pass.
    if (_state == TransportState.disconnected) return;
    _setState(TransportState.disconnected);
    _wsSub?.cancel();
    _wsSub = null;
    _channel = null;
    // Drop any buffered frames captured during the prior connection —
    // they belonged to a session that's now gone. The reconnect will
    // arm a fresh buffer and the next pull will refetch whatever the
    // server still has queued.
    _buffering = false;
    _pushBuffer.clear();
    _ackBuffer.clear();
    _handBackUnacked();
    if (!_disposed) _scheduleReconnect();
  }

  /// The acks for what we sent would have come on the socket that is
  /// gone: the scheduler sends those ops again as soon as one is up.
  /// The server drops an op_id it already has and acks it again.
  void _handBackUnacked() {
    _ackWatch?.cancel();
    _ackWatch = null;
    for (final id in _unacked) {
      _emitAck(AckFrame(
          opId: id,
          outcome: const AckTransientReject(
              serverRetryAfter: Duration.zero, reason: 'connection_lost')));
    }
    _unacked.clear();
  }

  void _onAckSilence() {
    _ackWatch = null;
    // ignore: avoid_print
    print('WsTransport: no ack in ${ackSilence.inSeconds} s, reconnecting');
    _closeChannel();
    _onDisconnected();
  }

  void _scheduleReconnect() {
    if (_disposed) return;
    _reconnectTimer?.cancel();
    _reconnectAttempt++;
    final delay = _backoffDelay(_reconnectAttempt);
    _reconnectTimer = Timer(delay, () {
      _reconnectTimer = null;
      _connect();
    });
  }

  /// Exponential backoff, 1s baseline, cap 30s, ±25% jitter.
  Duration _backoffDelay(int attempt) {
    // attempt >= 1
    final exp = 1 << min(attempt - 1, 5); // 1,2,4,8,16,32 → clamp below
    final baseSeconds = min(exp, 30);
    final jitter = (_rng.nextDouble() * 0.5 - 0.25) * baseSeconds;
    final seconds = max(1, (baseSeconds + jitter).round());
    return Duration(seconds: min(seconds, 30));
  }

  void _setState(TransportState next) {
    if (_state == next) return;
    _state = next;
    if (next != TransportState.connected) {
      _pongWait?.cancel();
      _pongWait = null;
    }
    if (!_stateCtrl.isClosed) _stateCtrl.add(next);
  }

  // ---- Outbound -------------------------------------------------------

  @override
  Future<void> send(OutboundFrame frame) async {
    final ch = _channel;
    if (ch == null || _state != TransportState.connected) {
      throw StateError('WsTransport.send: not connected');
    }

    Uint8List bytes;
    try {
      bytes = opBytes(frame);
    } on FormatException {
      // An id the wire cannot carry (decision 218): what the server would
      // refuse, so the op fails rather than retrying forever.
      for (final op in frame.ops) {
        _emitAck(AckFrame(
            opId: op.opId,
            outcome: const AckPermanentReject(reason: 'validation_failed')));
      }
      return;
    }

    try {
      ch.sink.add(bytes);
    } catch (e) {
      // `WebSocketSink.add` throws synchronously if the sink is
      // closed/broken; surface as a "couldn't queue" error per the
      // Transport contract (SPIKE_B §7).
      throw StateError('WsTransport.send: sink rejected frame: $e');
    }
    _unacked.addAll([for (final op in frame.ops) op.opId]);
    _ackWatch ??= Timer(ackSilence, _onAckSilence);
  }

  /// Fire-and-forget ephemeral envelope (typing, presence). Bypasses the
  /// outbound queue entirely — there's no scheduler, no retries, no ACK
  /// expected. If the WS isn't connected the envelope is silently
  /// dropped; that's the correct semantics for the kind of events that
  /// would only confuse a recipient if they arrived stale.
  ///
  /// `opId` should be a fresh UUIDv7 (the server still uses it for
  /// fanout deduplication within a single delivery wave) but the client
  /// does NOT track it locally — there's no row to settle when the
  /// implicit "ack" never comes back.
  bool sendEphemeral({
    required String opId,
    required String channelId,
    required Uint8List payload,
    String? peer,
    int flags = 0,
  }) {
    final ch = _channel;
    if (ch == null || _state != TransportState.connected) return false;

    try {
      final wsEnv = pb.WsEnvelope(
        type: pb.WsType.WS_OP,
        ops: pb.EnvelopeBatch(envelopes: [
          // Trim 4: a DM has no channel row to check the sender against,
          // so even a typing frame names its peer.
          wireEnvelope(
              opId: opId,
              channelId: channelId,
              peer: peer,
              payload: payload,
              ephemeral: true,
              flags: flags),
        ]),
      );
      ch.sink.add(wsEnv.writeToBuffer());
      return true;
    } catch (_) {
      return false;
    }
  }

  // ---- Inbound --------------------------------------------------------

  void _onFrame(dynamic frame) {
    if (frame == 'pong') {
      _ponged = true;
      if (_pinged.elapsed < pongWithin) _slowLink = false;
      return;
    }
    final bytes = _coerceBinary(frame);
    if (bytes == null) {
      // ignore: avoid_print
      print('WsTransport: ignoring non-binary frame ${frame.runtimeType}');
      return;
    }

    pb.WsEnvelope wsEnv;
    try {
      wsEnv = pb.WsEnvelope.fromBuffer(bytes);
    } catch (e) {
      // ignore: avoid_print
      print('WsTransport: malformed WsEnvelope: $e');
      return;
    }

    switch (wsEnv.type) {
      case pb.WsType.WS_ACK:
        _handleAckBatch(wsEnv.acks);
      case pb.WsType.WS_PUSH:
        final env = inboundOrNull(wsEnv.push);
        if (env != null) _emitPush(env);
      case pb.WsType.WS_REAUTH_REQUIRED:
        // Tell the auth layer to refresh, then close. The reconnect
        // schedule races with the refresh — if reconnect wins, the
        // server WS_REAUTH_REQUIREDs us again and we loop until the
        // refreshed key is in `auth.currentAccesskey`.
        if (!_reauthCtrl.isClosed) _reauthCtrl.add(null);
        _closeChannel();
        _onDisconnected();
      case pb.WsType.WS_ERROR:
        // ignore: avoid_print
        print(
          'WsTransport: WS_ERROR code=${wsEnv.error.code} '
          'message=${wsEnv.error.message}',
        );
        _closeChannel();
        _onDisconnected();
      default:
        // WS_OP client→server only; WS_TYPE_UNSPECIFIED is illegal on
        // wire. Either is a server bug — log and ignore.
        // ignore: avoid_print
        print('WsTransport: unexpected inbound WsType=${wsEnv.type}');
    }
  }

  void _handleAckBatch(pb.AckBatch batch) {
    for (final frame in ackFrames(batch)) {
      _unacked.remove(frame.opId);
      _emitAck(frame);
    }
    // The server answers: whatever is still out gets a fresh wait.
    _ackWatch?.cancel();
    _ackWatch = _unacked.isEmpty ? null : Timer(ackSilence, _onAckSilence);
  }

  void _emitPush(InboundEnvelope env) {
    if (_pushCtrl.isClosed) return;
    if (_buffering) {
      _pushBuffer.add(env);
      return;
    }
    _pushCtrl.add(env);
  }

  void _emitAck(AckFrame frame) {
    if (_ackCtrl.isClosed) return;
    if (_buffering) {
      _ackBuffer.add(frame);
      return;
    }
    _ackCtrl.add(frame);
  }

  /// Release the post-connect buffer. Called by the client after it has
  /// pulled and applied all server-queued envelopes. Live WS_PUSH and
  /// WS_ACK frames captured during the buffer window are flushed in
  /// arrival order; afterwards new frames go straight to the streams.
  /// Idempotent and safe to call when not buffering.
  void endSyncBuffer() {
    if (!_buffering) return;
    _buffering = false;
    final pushes = List<InboundEnvelope>.from(_pushBuffer);
    final acks = List<AckFrame>.from(_ackBuffer);
    _pushBuffer.clear();
    _ackBuffer.clear();
    for (final env in pushes) {
      if (_pushCtrl.isClosed) break;
      _pushCtrl.add(env);
    }
    for (final ack in acks) {
      if (_ackCtrl.isClosed) break;
      _ackCtrl.add(ack);
    }
  }

  /// WS frames arrive as `List<int>` / `Uint8List` (binary) or `String`
  /// (text). We only speak binary per SYNC_PROTOCOL.md §5.3.
  Uint8List? _coerceBinary(dynamic frame) {
    if (frame is Uint8List) return frame;
    if (frame is List<int>) return Uint8List.fromList(frame);
    return null;
  }
}

/// The `WS_OP` for [frame]'s ops, on the socket or over https
/// ([OpsTransport]). Per SYNC_PROTOCOL.md §5.4 a client envelope carries
/// op_id, the group's channel_id or the DM's peer, payload and flags; the
/// server derives the sender from the op id and stamps the rest on
/// fanout (decision 218). Throws [FormatException] for an id the wire
/// cannot carry.
Uint8List opBytes(OutboundFrame frame) =>
    frame.whole ?? opFrame(frame).writeToBuffer();

pb.WsEnvelope opFrame(OutboundFrame frame) => pb.WsEnvelope(
      type: pb.WsType.WS_OP,
      ops: pb.EnvelopeBatch(envelopes: [
        for (final op in frame.ops)
          wireEnvelope(
            opId: op.opId,
            channelId: frame.resourceId,
            peer: frame.peer,
            payload: op.payload,
            flags: op.flags,
            ttlSec: op.ttlSec,
          ),
      ]),
    );

/// [batch]'s acks for the scheduler, op ids in text form. One whose op id
/// is not 16 bytes answers nothing this phone sent: dropped.
Iterable<AckFrame> ackFrames(pb.AckBatch batch) sync* {
  for (final ack in batch.acks) {
    if (ack.opId.length != 16) continue;
    yield AckFrame(opId: uuidText(ack.opId), outcome: ackOutcomeOf(ack));
  }
}

/// A server [pb.Ack] as the scheduler's [AckOutcome].
AckOutcome ackOutcomeOf(pb.Ack ack) {
  switch (ack.outcome) {
    case pb.AckOutcome.ACK_SUCCESS:
      return AckSuccess(
        serverTimestampMs: ack.hasServerTimestampMs()
            ? ack.serverTimestampMs.toInt()
            : null,
      );
    case pb.AckOutcome.ACK_TRANSIENT:
      return AckTransientReject(
        serverRetryAfter: ack.hasRetryAfterMs()
            ? Duration(milliseconds: ack.retryAfterMs.toInt())
            : null,
        reason: ack.hasReason() ? ack.reason : null,
      );
    case pb.AckOutcome.ACK_PERMANENT:
      return AckPermanentReject(
        reason: ack.hasReason() ? ack.reason : 'permanent',
      );
    case pb.AckOutcome.ACK_AUTH_FAILURE:
      return const AckAuthFailure();
    default:
      // ACK_OUTCOME_UNSPECIFIED — server bug. Surface as permanent so
      // the op lands in dead_letter rather than spinning forever.
      return const AckPermanentReject(reason: 'unknown_outcome');
  }
}
