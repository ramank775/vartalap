import 'dart:async';

import 'package:vartalap_proto/vartalap_proto.dart' as pb;
import 'package:vartalap_store/vartalap_store.dart';
import 'package:vartalap_transport/vartalap_transport.dart';

import 'backoff.dart';
import 'clock.dart';
import 'core_sender.dart';

/// Outbound-op scheduler per SPIKE_B_SYNC.md §5.
///
/// Three decoupled flows that coordinate only through the database:
///   A — Dispatcher: picks dispatchable ops, flips them to `in_flight`,
///       hands frames to the transport. No awaits on ACKs.
///   B — ACK handler: subscribes to [Transport.acks]; transitions ops
///       on success / transient reject / permanent reject / auth
///       failure.
///   C — Timeout sweep: periodic; `in_flight` rows whose
///       `dispatched_at + timeout` is in the past go back to `retrying`.
///
/// Coalescing (SPIKE_B §5a) is not yet applied — every frame is single
/// op until we have the wire transport to measure against.
class SyncScheduler {
  final ChatStore store;
  final Transport wsTransport;
  final Transport restTransport;
  final BackoffPolicy backoff;
  final Clock clock;

  /// Soft retry limit — SPIKE_B_SYNC.md §6.
  final int maxAttempts;

  /// Hard retry ceiling — SPIKE_B_SYNC.md §6.
  final Duration maxAge;

  /// In-flight ACK timeout — SPIKE_B_SYNC.md §5 Flow C.
  final Duration inFlightTimeout;

  /// Flow C sweep cadence.
  final Duration sweepInterval;

  /// Adapter for [OpTransport.asset] ops (media-ms uploads). Set after
  /// construction — `main.dart` builds the scheduler before the service
  /// that owns the asset client, so [ChatService] installs it once it
  /// exists. Null until then; asset ops simply stay `pending`, the same
  /// as any op whose transport is unavailable.
  Transport? get assetTransport => _assetTransport;
  Transport? _assetTransport;

  set assetTransport(Transport? t) {
    _assetAckSub?.cancel();
    _assetAckSub = null;
    _assetTransport = t;
    if (t != null && _running) {
      _assetAckSub = t.acks.listen((ack) => _track(_onAck(ack)), onError: (_) {});
    }
  }

  StreamSubscription<AckFrame>? _wsAckSub;
  StreamSubscription<AckFrame>? _restAckSub;
  StreamSubscription<AckFrame>? _assetAckSub;
  StreamSubscription<void>? _tickSub;
  final List<StreamSubscription<TransportState>> _stateSubs = [];
  Timer? _sweepTimer;

  final _tickSoon = StreamController<void>.broadcast();
  bool _running = false;

  /// Single-flight guard for Flow A (decision 59 / DECISIONS.md). Every
  /// `tickSoon()` (enqueue, ACK, timeout sweep, reconnect) pushed a
  /// fresh event onto [_tickSoon], and the listener below kicked off a
  /// brand-new [_dispatchOnce] for each one with no guard against a
  /// pass that was already running. Because [_dispatchOnce] awaits
  /// `store.selectDispatchable()` (a plain SELECT) before any row is
  /// flipped to `in_flight`, several wake-ups arriving close together
  /// could each see the same row as still `pending` and dispatch it —
  /// the same op sent more than once. `[_dispatching]` / `[_dispatchAgain]`
  /// serialize the pass: a wake-up that lands mid-pass just asks for one
  /// more pass after the current one finishes, instead of starting a
  /// second overlapping SELECT.
  bool _dispatching = false;
  bool _dispatchAgain = false;

  /// Paused on AUTH_FAILURE until the auth layer refreshes. Flow A
  /// checks this at the top of each tick.
  bool _authPaused = false;

  /// Trim 4 — the signed-in user's `user_id`. An op on a derived DM
  /// channel has to name the other participant on the wire
  /// (`Envelope.peer`), and "the other one" is only meaningful
  /// relative to us. Set by `ChatService.reseedForUser` on every login;
  /// null before the first one, when nothing is enqueued anyway.
  String? selfUserId;

  /// End-to-end encryption (decision 188): turns a WS op's payload into
  /// the bytes that go on the wire, storing them on the row in the same
  /// transaction as the ratchet step ([OutboundOpRow.sealedPayload]), so
  /// every retry resends the same ciphertext. Throws when it cannot yet
  /// (no peer keys): the op retries with backoff and, out of attempts,
  /// dead-letters; it never goes out in plaintext. Unset: as they are.
  Future<List<int>> Function(OutboundOpRow op, String? peer)? seal;

  /// Has the Rust core send what goes over the socket, once [core] has the
  /// account open: until then that waits. If it does not open, or breaks, the
  /// flows here send it as before. REST ops and uploads are theirs anyway. To
  /// be called before [start].
  void sendBy(Future<AskCore> core, AskServer server) {
    _coreOpening = true;
    unawaited(_track(() async {
      try {
        final ask = await core;
        _core = CoreSender(
          core: ask,
          server: server,
          store: store,
          wire: wsTransport,
          clock: clock,
          signedIn: () => !_authPaused,
          onAuthFailure: _signedOut,
          onBroken: () {
            print('SyncScheduler: going on without the core');
            _core = null;
            tickSoon();
          },
        );
      } catch (e) {
        print('SyncScheduler: the core did not open: $e');
      }
      _coreOpening = false;
      tickSoon();
    }()));
  }

  CoreSender? _core;
  bool _coreOpening = false;

  /// What an earlier run left in flight is found. Until then the core waits:
  /// what it sends would be taken for that, and go twice.
  bool _swept = false;

  /// Fires whenever an outbound op gets an ACK_AUTH_FAILURE. The auth
  /// layer subscribes and triggers a session refresh; on success it
  /// calls [resumeAfterAuthRefresh] which flips [_authPaused] back to
  /// false and re-runs Flow A. The signal is intentionally
  /// "something failed auth" rather than "with this op" — coalescing
  /// is the subscriber's job.
  final StreamController<void> _authFailures =
      StreamController<void>.broadcast();
  Stream<void> get authFailures => _authFailures.stream;

  /// Futures for every async work item kicked off by the flows
  /// (dispatch passes, ack-handler invocations, timeout sweeps). [stop]
  /// awaits them all so a caller that does
  /// `await scheduler.stop(); await store.close();` never races a
  /// dispatch mid-transaction against a closed DB.
  final Set<Future<void>> _inFlight = <Future<void>>{};

  SyncScheduler({
    required this.store,
    required this.wsTransport,
    required this.restTransport,
    required this.backoff,
    this.clock = Clock.system,
    this.maxAttempts = 10,
    this.maxAge = const Duration(hours: 48),
    this.inFlightTimeout = const Duration(seconds: 30),
    this.sweepInterval = const Duration(seconds: 10),
  });

  /// Wire the ACK handlers, start Flow C, and kick off an initial dispatch.
  Future<void> start() async {
    if (_running) return;
    _running = true;
    _wsAckSub = wsTransport.acks.listen(
      (ack) => switch (_core) {
        final core? => core.onAck(ack),
        null => _track(_onAck(ack)),
      },
      onError: (_) {},
    );
    _restAckSub = restTransport.acks.listen(
      (ack) => _track(_onAck(ack)),
      onError: (_) {},
    );
    _assetAckSub = _assetTransport?.acks
        .listen((ack) => _track(_onAck(ack)), onError: (_) {});
    _tickSub = _tickSoon.stream.listen((_) => _track(_dispatchOnce()));
    // Flow A skips an op whose transport is disconnected without
    // charging it an attempt, on the promise that "the next tickSoon()
    // on transport reconnect will re-select this op" (see
    // [_dispatchOne]). Nobody was making that call. Flow C only ticks
    // when it finds a stuck `in_flight` row, and an op that never left
    // the device is `pending` — so a queue written entirely offline
    // could sit there after reconnect until some unrelated enqueue or
    // ACK happened to wake the dispatcher, which for an idle chat is
    // never. This is that call, in the one place every transport
    // passes through.
    for (final t in [wsTransport, restTransport]) {
      _stateSubs.add(t.state.listen(
        (s) {
          // the core has to know of a lost connection too
          if (s == TransportState.connected || _core != null) tickSoon();
        },
        onError: (_) {},
      ));
    }
    _sweepTimer = Timer.periodic(
      sweepInterval,
      (_) => _track(_sweepTimeouts()),
    );
    // In flight before we started: sent by a process that is gone, whose
    // connection took the ack with it. Again now, not after Flow C's
    // timeout, which outlives a push wake or the send job; the server's
    // dedup window answers a repeat with the stored ack. No attempt
    // charged (Flow A charged it).
    final now = clock.nowMs();
    for (final op in await store.selectInFlightOlderThan(cutoffMs: now + 1)) {
      await store.markOpRetrying(
          opId: op.opId, nextRetryAt: now, reason: 'orphaned_in_flight');
    }
    _swept = true;
    // Not waited for: it may ask the server for keys, and the app's first
    // screen waits for this start.
    unawaited(_track(_dispatchOnce()));
  }

  /// Stops the scheduler and waits for every work item kicked off by
  /// any flow to finish. After this completes the caller can safely
  /// close the [ChatStore] without racing a mid-transaction dispatch.
  Future<void> stop() async {
    _running = false;
    _sweepTimer?.cancel();
    _sweepTimer = null;
    await _tickSub?.cancel();
    _tickSub = null;
    await _wsAckSub?.cancel();
    await _restAckSub?.cancel();
    await _assetAckSub?.cancel();
    _wsAckSub = null;
    _restAckSub = null;
    _assetAckSub = null;
    for (final s in _stateSubs) {
      await s.cancel();
    }
    _stateSubs.clear();
    await _core?.stop();
    // Drain whatever was in flight when the flip happened. We snapshot
    // because a completing item removes itself from [_inFlight] via
    // the whenComplete in [_track], so the set mutates as we await.
    while (_inFlight.isNotEmpty) {
      await Future.wait(_inFlight.toList());
    }
    if (!_authFailures.isClosed) await _authFailures.close();
  }

  /// Adds [future] to [_inFlight] and removes it on completion. The
  /// returned Future is the same as the argument — callers usually
  /// ignore the return value (fire-and-forget pattern used by the
  /// tickSoon listener and the sweep timer).
  Future<void> _track(Future<void> future) {
    _inFlight.add(future);
    future.whenComplete(() => _inFlight.remove(future));
    return future;
  }

  /// Debounced signal that the dispatchable set may have changed.
  /// Called on enqueue, on ACK, on timeout sweep.
  void tickSoon() {
    if (!_tickSoon.isClosed) _tickSoon.add(null);
  }

  /// Called by the auth layer after it has refreshed the accesskey.
  /// Unpauses Flow A so paused ops can re-dispatch.
  void resumeAfterAuthRefresh() {
    _authPaused = false;
    tickSoon();
  }

  // ---------------------------------------------------------------------
  // Flow A — Dispatcher
  // ---------------------------------------------------------------------

  Future<void> _dispatchOnce() async {
    if (_running && _swept) unawaited(_core?.run());
    // Single-flight: if a pass is already selecting/sending, don't
    // start a second overlapping SELECT — it would see the same rows
    // the running pass hasn't flipped to `in_flight` yet. Just ask the
    // running pass to loop once more after it finishes.
    if (_dispatching) {
      _dispatchAgain = true;
      return;
    }
    _dispatching = true;
    try {
      do {
        _dispatchAgain = false;
        if (!_running || _authPaused) return;
        final dispatchable =
            await store.selectDispatchable(now: clock.nowMs());
        // Re-check after the await — stop() may have fired while we
        // were suspended on the DB read. Hitting the store below with
        // `_running == false` can still succeed if it hasn't been
        // closed yet, but the guard keeps intent crisp: once stopped,
        // do no more work.
        if (!_running) return;
        for (final op in dispatchable) {
          if (!_running) return;
          if (op.transport == OpTransport.ws &&
              (_coreOpening || _core != null)) {
            continue;
          }
          await _dispatchOne(op);
        }
      } while (_dispatchAgain);
    } finally {
      _dispatching = false;
    }
  }

  Future<void> _dispatchOne(OutboundOpRow op) async {
    // Our notes chat ("Message yourself", a DM with ourselves): one phone
    // per account (decision 183) leaves no other device to send it to, so
    // the op is done here, offline too, and reads as read (WhatsApp).
    // ponytail: linked devices would seal it to our other devices instead.
    final self = selfUserId;
    if (op.transport == OpTransport.ws &&
        self != null &&
        op.resourceId == dmChannelId(self, self)) {
      final now = clock.nowMs();
      await _onAck(AckFrame(
          opId: op.opId, outcome: AckSuccess(serverTimestampMs: now)));
      if (op.targetMessageId case final id? when op.kind == OpKind.chatPayload) {
        await store.applyMessageStateChange(
            messageId: id, newState: MessageState.read, changedAtMs: now);
      }
      return;
    }
    final transport = switch (op.transport) {
      OpTransport.ws => wsTransport,
      OpTransport.rest => restTransport,
      OpTransport.asset => _assetTransport,
    };
    if (transport == null ||
        transport.currentState != TransportState.connected) {
      // Transport unavailable — wait for state change. Per SPIKE_B
      // §12a, "Transport unavailable is not an attempt": no backoff,
      // no attempt counter increment. The next tickSoon() on transport
      // reconnect will re-select this op.
      return;
    }

    await store.markOpInFlight(
      opId: op.opId,
      messageId: op.targetMessageId,
      nowMs: clock.nowMs(),
    );

    // Trim 4: a DM has no channel row on the server, so the derivation
    // check needs the peer on every envelope.
    // ponytail: one small indexed SELECT per dispatched DM op. Carry
    // the peer on the op row if dispatch ever gets hot enough to care.
    final peer = op.peer ??
        (isDmChannelId(op.resourceId) && selfUserId != null
            ? await store.dmPeer(op.resourceId, selfUserId!)
            : null);
    // Decision 218: a DM's id is never sent; the server derives it from
    // the sender and the peer, so the refusal it gave an id that does not
    // derive (Trim 4) is given here, before the peer gets an op sealed
    // for a channel it would never open it on.
    if (peer != null &&
        selfUserId != null &&
        isDmChannelId(op.resourceId) &&
        dmChannelId(selfUserId!, peer) != op.resourceId) {
      await _onAck(AckFrame(
          opId: op.opId,
          outcome: const AckPermanentReject(reason: 'forbidden')));
      return;
    }

    var payload = op.payload;
    final seal = this.seal;
    if (seal != null && op.transport == OpTransport.ws) {
      try {
        payload = op.sealedPayload ?? await seal(op, peer);
      } catch (e) {
        await _sealFailed(op, e);
        return;
      }
    }

    final live = liveLocationWire(op);
    final frame = OutboundFrame(
      kind: op.kind,
      resourceId: op.resourceId,
      peer: peer,
      ops: [
        FramedOp(
          opId: op.opId,
          payload: payload,
          restMethod: op.restMethod,
          restPath: op.restPath,
          frameClass: frameClassOf(op),
          wakes: live?.wakes,
          ttlSec: ttlSecOf(op),
          again: op.retryOf != null,
        ),
      ],
    );
    try {
      await transport.send(frame);
      print('SyncScheduler: sent op=${op.opId} kind=${op.kind} '
          'via=${op.transport.name} attempt=${op.attempts + 1}');
    } catch (e) {
      // Per SPIKE_B_SYNC.md §7: "Scheduler reverts in_flight → pending
      // on throw." The transport couldn't even queue the frame — treat
      // it like a transport outage and re-dispatch on the next tick
      // without counting it against the retry budget.
      await store.markOpRetrying(
        opId: op.opId,
        nextRetryAt: clock.nowMs(),
        reason: 'send_threw:${e.runtimeType}',
      );
      tickSoon();
    }
  }

  /// Like a transient reject, charged against the op's attempts.
  Future<void> _sealFailed(OutboundOpRow op, Object error) async {
    print('SyncScheduler: could not seal op=${op.opId}: $error');
    final current = await store.fetchOutboundOp(op.opId) ?? op;
    if (_exhausted(current)) {
      await _moveToDeadLetter(current, 'seal_failed');
      return;
    }
    await store.markOpRetrying(
      opId: op.opId,
      nextRetryAt:
          clock.nowMs() + backoff.delayFor(current.attempts).inMilliseconds,
      reason: 'seal_failed:${error.runtimeType}',
    );
  }

  // ---------------------------------------------------------------------
  // Flow B — ACK handler
  // ---------------------------------------------------------------------

  Future<void> _onAck(AckFrame ack) async {
    if (!_running) return;
    final op = await store.fetchOutboundOp(ack.opId);
    if (!_running) return;
    if (op == null) return; // Double-ack, or row GC'd. Safe to ignore.

    final outcome = ack.outcome;
    print('SyncScheduler: ack op=${op.opId} ${switch (outcome) {
      // the server's stamp: a delivery receipt's, less the message's, is
      // how long the double tick took
      AckSuccess(:final serverTimestampMs) => 'ok at $serverTimestampMs',
      AckTransientReject(:final reason) =>
        'retry later (${reason ?? 'transient'})',
      AckPermanentReject(:final reason) => 'rejected ($reason)',
      AckAuthFailure() => 'auth failure',
    }}');
    switch (outcome) {
      case AckSuccess():
        await _handleSuccess(op, outcome);
      case AckTransientReject():
        await _handleTransient(op, outcome);
      case AckPermanentReject():
        await _handlePermanent(op, outcome);
      case AckAuthFailure():
        await _handleAuthFailure(op);
    }

    tickSoon();
  }

  Future<void> _handleSuccess(OutboundOpRow op, AckSuccess ack) async {
    final messageId = op.targetMessageId;
    if (messageId == null || op.kind != OpKind.chatPayload) {
      // Nothing to promote: either a non-message ACK (REST channel-
      // create / profile-patch) or an edit / delete / reaction on a row
      // that is already `sent`. The local projection was applied
      // optimistically at enqueue time; this just retires the op and
      // finalizes what the ACK makes permanent (decision 11).
      await store.applyMessageOpAck(
        opId: op.opId,
        kind: op.kind,
        messageId: messageId,
        nowMs: clock.nowMs(),
      );
      return;
    }
    await store.applyAckSuccess(
      opId: op.opId,
      messageId: messageId,
      serverTimestampMs: ack.serverTimestampMs ?? clock.nowMs(),
      nowMs: clock.nowMs(),
    );
  }

  Future<void> _handleTransient(
    OutboundOpRow op,
    AckTransientReject ack,
  ) async {
    // Both soft-attempt and hard-age limits apply — whichever hits
    // first. Attempts has already been incremented by Flow A's
    // markOpInFlight; we check against the post-increment value.
    if (_exhausted(op)) {
      await _moveToDeadLetter(op, ack.reason ?? 'retry_limit_exceeded');
      return;
    }
    final delay = ack.serverRetryAfter ?? backoff.delayFor(op.attempts);
    await store.markOpRetrying(
      opId: op.opId,
      nextRetryAt: clock.nowMs() + delay.inMilliseconds,
      reason: ack.reason ?? 'transient',
    );
    // On time, not at the next sweep: a wake that has a receipt to repeat
    // is over by then. A longer wait can be a sweep late.
    if (delay < sweepInterval) Timer(delay, tickSoon);
  }

  Future<void> _handlePermanent(
    OutboundOpRow op,
    AckPermanentReject ack,
  ) async {
    await store.applyPermanentReject(
      opId: op.opId,
      reason: ack.reason,
      messageId: op.targetMessageId,
      nowMs: clock.nowMs(),
    );
  }

  Future<void> _handleAuthFailure(OutboundOpRow op) async {
    // Pause Flow A so we don't burn attempts while the token is bad.
    // The op itself goes back to retrying — no attempt charged — and
    // will re-dispatch once the auth layer calls resumeAfterAuthRefresh().
    _authPaused = true;
    await store.markOpRetrying(
      opId: op.opId,
      nextRetryAt: clock.nowMs(),
      reason: 'auth_failure',
    );
    _signedOut();
  }

  void _signedOut() {
    _authPaused = true;
    if (!_authFailures.isClosed) _authFailures.add(null);
  }

  // ---------------------------------------------------------------------
  // Flow C — Timeout sweep
  // ---------------------------------------------------------------------

  Future<void> _sweepTimeouts() async {
    if (!_running) return;
    final now = clock.nowMs();
    final cutoff = now - inFlightTimeout.inMilliseconds;
    final stuck = await store.selectInFlightOlderThan(cutoffMs: cutoff);
    if (!_running) return;
    for (final op in stuck) {
      if (!_running) return;
      print('SyncScheduler: no ack for op=${op.opId} '
          'in ${inFlightTimeout.inSeconds} s');
      if (_exhausted(op)) {
        await _moveToDeadLetter(op, 'ack_timeout');
      } else {
        await store.markOpRetrying(
          opId: op.opId,
          nextRetryAt: now + backoff.delayFor(op.attempts).inMilliseconds,
          reason: 'ack_timeout',
        );
      }
    }
    // Always tick: a `retrying` op whose next_retry_at has come round has
    // nothing else to wake it (no enqueue, ACK or reconnect on an idle
    // chat), so a failed upload or a transient reject sat there forever.
    // ponytail: such a retry fires up to one sweepInterval (10 s) late,
    // but for a short transient one ([_handleTransient] times it).
    tickSoon();
  }

  // ---------------------------------------------------------------------
  // Retry-limit decision
  // ---------------------------------------------------------------------

  bool _exhausted(OutboundOpRow op) {
    if (op.attempts >= maxAttempts) return true;
    final ageMs = clock.nowMs() - op.createdAt;
    if (ageMs >= maxAge.inMilliseconds) return true;
    return false;
  }

  Future<void> _moveToDeadLetter(OutboundOpRow op, String reason) async {
    print('SyncScheduler: gave up on op=${op.opId} kind=${op.kind}: $reason');
    await store.markOpDeadLetter(
      opId: op.opId,
      reason: reason,
      messageId: op.targetMessageId,
      nowMs: clock.nowMs(),
    );
  }
}

/// Decision 218: the `Envelope.flags` class of a queued op. Only a new
/// message (or forward) and a resend request wake an offline phone
/// (decision 212); a receipt is kept 7 days, not 30. Group-key hand-outs
/// skip the queue and set [FrameClass.key] themselves.
FrameClass frameClassOf(OutboundOpRow op) {
  if (op.kind != OpKind.chatPayload) return FrameClass.mutation;
  // Queued already sealed (0x45, decision 188): a resend request, which
  // needs its sender awake to answer. A ChatPayload starts 0x08.
  if (op.payload.isNotEmpty && op.payload[0] == 0x45) return FrameClass.resend;
  try {
    return switch (pb.ChatPayload.fromBuffer(op.payload).type) {
      pb.ChatPayloadType.TYPE_READ_RECEIPT ||
      pb.ChatPayloadType.TYPE_DELIVERY_RECEIPT =>
        FrameClass.receipt,
      pb.ChatPayloadType.TYPE_MESSAGE_UPDATE ||
      pb.ChatPayloadType.TYPE_MESSAGE_DELETE ||
      pb.ChatPayloadType.TYPE_REACTION_ADD ||
      pb.ChatPayloadType.TYPE_REACTION_REMOVE =>
        FrameClass.mutation,
      pb.ChatPayloadType.TYPE_LIVE_LOCATION_UPDATE ||
      pb.ChatPayloadType.TYPE_LIVE_LOCATION_STOP ||
      pb.ChatPayloadType.TYPE_LIVE_LOCATION_CONTROL ||
      pb.ChatPayloadType.TYPE_LIVE_LOCATION_PERMISSION =>
        FrameClass.location,
      _ => FrameClass.message,
    };
  } catch (_) {
    return FrameClass.message;
  }
}

/// SYNC_PROTOCOL §21: what a live-location op's envelope adds to its
/// class. A remote on/off wakes the phone it goes to (the rest of the
/// class is SILENT), and the server keeps each kind only while it is
/// worth anything: a position 15 minutes, so a phone that was away gets
/// the latest few rather than hours of them; a stop as long as the
/// longest share (8 hours); an on/off an hour. Null for any other op.
/// ponytail: parses the payload a second time after [frameClassOf].
({bool wakes, int ttlSec})? liveLocationWire(OutboundOpRow op) {
  if (op.kind != OpKind.chatPayload ||
      op.payload.isEmpty ||
      op.payload[0] == 0x45) {
    return null;
  }
  try {
    return switch (pb.ChatPayload.fromBuffer(op.payload).type) {
      pb.ChatPayloadType.TYPE_LIVE_LOCATION_UPDATE =>
        (wakes: false, ttlSec: 15 * 60),
      pb.ChatPayloadType.TYPE_LIVE_LOCATION_STOP =>
        (wakes: false, ttlSec: 8 * 60 * 60),
      pb.ChatPayloadType.TYPE_LIVE_LOCATION_CONTROL =>
        (wakes: true, ttlSec: 60 * 60),
      pb.ChatPayloadType.TYPE_LIVE_LOCATION_PERMISSION =>
        (wakes: false, ttlSec: 0),
      _ => null,
    };
  } catch (_) {
    return null;
  }
}

/// The `Envelope.ttl_sec` of a queued op (0: the server's 30 days); the
/// seal binds the same value, so the two must agree. A timed message's
/// timer (decision 222), a live-location op's keep time (§21).
int ttlSecOf(OutboundOpRow op) {
  final live = liveLocationWire(op);
  if (live != null) return live.ttlSec;
  if (op.kind != OpKind.chatPayload ||
      op.payload.isEmpty ||
      op.payload[0] == 0x45) {
    return 0;
  }
  try {
    final p = pb.ChatPayload.fromBuffer(op.payload);
    return p.type == pb.ChatPayloadType.TYPE_MESSAGE_CREATE ? p.timerSec : 0;
  } catch (_) {
    return 0;
  }
}
