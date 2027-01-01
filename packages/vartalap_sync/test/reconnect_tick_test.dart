import 'dart:async';

import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:test/test.dart';
import 'package:vartalap_store/vartalap_store.dart';
import 'package:vartalap_sync/vartalap_sync.dart';
import 'package:vartalap_transport/vartalap_transport.dart';

/// Flow A skips an op whose transport is disconnected without charging
/// it an attempt (SPIKE_B_SYNC §12a) and relies on "the next tickSoon()
/// on transport reconnect" to pick it up again. Nothing made that call:
/// Flow C only ticks when it finds a stuck `in_flight` row, and an op
/// that never left the device is `pending`. A whole queue written while
/// offline could therefore stay put after the network came back.
///
/// The sweep here is deliberately far outside the test's patience, so a
/// pass can only mean the reconnect itself woke the dispatcher.
void main() {
  Future<ChatStore> storeWithPendingOp(String opId, String channelId) async {
    final store = await ChatStore.open(path: inMemoryDatabasePath);
    await store.insertChannel(
      channelId: channelId,
      kind: 'one_to_one',
      ownerUserId: 'u-self',
      createdAt: 1000,
    );
    await store.enqueueOutboundOp(OutboundOpRow(
      opId: opId,
      transport: OpTransport.ws,
      kind: OpKind.chatPayload,
      restMethod: null,
      restPath: null,
      resourceId: channelId,
      payload: const [0x01],
      status: OpStatus.pending,
      attempts: 0,
      nextRetryAt: 0,
      dispatchedAt: null,
      lastError: null,
      acknowledgedAt: null,
      createdAt: 1000,
      targetMessageId: null,
      targetChannelId: channelId,
    ));
    return store;
  }

  SyncScheduler schedulerFor(
    ChatStore store,
    Transport ws,
    Transport rest,
  ) =>
      SyncScheduler(
        store: store,
        wsTransport: ws,
        restTransport: rest,
        backoff: const FixedBackoff(Duration(milliseconds: 10)),
        // Long enough that Flow C cannot be what rescues the op.
        sweepInterval: const Duration(minutes: 10),
      );

  Future<bool> dispatchedWithin(
    ChatStore store,
    String opId, {
    Duration timeout = const Duration(seconds: 3),
  }) async {
    final sw = Stopwatch()..start();
    while (sw.elapsed < timeout) {
      final op = await store.fetchOutboundOp(opId);
      if (op != null && op.status != OpStatus.pending) return true;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    return false;
  }

  test('an op queued while offline dispatches when the WS reconnects',
      timeout: const Timeout(Duration(seconds: 15)), () async {
    final store = await storeWithPendingOp('op-ws', 'c-ws');
    final ws = _ScriptedTransport(connected: false);
    final rest = _ScriptedTransport(connected: false);
    final scheduler = schedulerFor(store, ws, rest);
    addTearDown(() async {
      await scheduler.stop();
      await store.close();
    });

    await scheduler.start();
    expect(
      (await store.fetchOutboundOp('op-ws'))?.status,
      OpStatus.pending,
      reason: 'no transport, no dispatch — and no attempt charged.',
    );

    ws.goConnected();

    expect(
      await dispatchedWithin(store, 'op-ws'),
      isTrue,
      reason: 'reconnecting must wake Flow A. Without a tick on the '
          "transport's state stream this op waits for the next unrelated "
          'enqueue or ACK, which on an idle chat never comes.',
    );
  });

  test('starting does not wait for the first send: the app\'s first screen '
      'waits for the start', timeout: const Timeout(Duration(seconds: 15)),
      () async {
    final store = await storeWithPendingOp('op-keys', 'c-keys');
    final scheduler = schedulerFor(store, _ScriptedTransport(connected: true),
        _ScriptedTransport(connected: true));
    // The peer's keys, asked of a server that does not answer.
    final asked = Completer<void>();
    final keys = Completer<List<int>>();
    scheduler.seal = (op, peer) {
      asked.complete();
      return keys.future;
    };
    addTearDown(() async {
      keys.complete(const [0x01]);
      await scheduler.stop();
      await store.close();
    });

    await scheduler.start().timeout(const Duration(seconds: 5));
    await asked.future; // the send is under way all the same
  });

  test('the REST transport reconnecting wakes the dispatcher too',
      timeout: const Timeout(Duration(seconds: 15)), () async {
    final store = await ChatStore.open(path: inMemoryDatabasePath);
    await store.insertChannel(
      channelId: 'c-rest',
      kind: 'one_to_one',
      ownerUserId: 'u-self',
      createdAt: 1000,
    );
    await store.enqueueOutboundOp(OutboundOpRow(
      opId: 'op-rest',
      transport: OpTransport.rest,
      kind: OpKind.createChannel,
      restMethod: 'POST',
      restPath: '/v3.0/channels',
      resourceId: 'c-rest',
      payload: const [0x7b, 0x7d],
      status: OpStatus.pending,
      attempts: 0,
      nextRetryAt: 0,
      dispatchedAt: null,
      lastError: null,
      acknowledgedAt: null,
      createdAt: 1000,
      targetMessageId: null,
      targetChannelId: 'c-rest',
    ));
    final ws = _ScriptedTransport(connected: false);
    final rest = _ScriptedTransport(connected: false);
    final scheduler = schedulerFor(store, ws, rest);
    addTearDown(() async {
      await scheduler.stop();
      await store.close();
    });

    await scheduler.start();
    expect((await store.fetchOutboundOp('op-rest'))?.status, OpStatus.pending);

    rest.goConnected();

    expect(
      await dispatchedWithin(store, 'op-rest'),
      isTrue,
      reason: 'the connectivity-backed REST transport is the one a phone '
          'flips most often; it has to wake the queue as well.',
    );
  });

  test('a retrying op is re-dispatched once its retry time comes round, '
      'with nothing else happening', timeout: const Timeout(Duration(seconds: 15)),
      () async {
    final store = await ChatStore.open(path: inMemoryDatabasePath);
    await store.insertChannel(
      channelId: 'c-retry',
      kind: 'one_to_one',
      ownerUserId: 'u-self',
      createdAt: 1000,
    );
    final dueAt = DateTime.now().millisecondsSinceEpoch + 300;
    await store.enqueueOutboundOp(OutboundOpRow(
      opId: 'op-retry',
      transport: OpTransport.ws,
      kind: OpKind.chatPayload,
      restMethod: null,
      restPath: null,
      resourceId: 'c-retry',
      payload: const [0x01],
      status: OpStatus.retrying,
      attempts: 1,
      nextRetryAt: dueAt, // not due when the scheduler starts
      dispatchedAt: null,
      lastError: 'upload_error',
      acknowledgedAt: null,
      createdAt: 1000,
      targetMessageId: null,
      targetChannelId: 'c-retry',
    ));
    final scheduler = SyncScheduler(
      store: store,
      wsTransport: _ScriptedTransport(),
      restTransport: _ScriptedTransport(),
      backoff: const FixedBackoff(Duration(milliseconds: 10)),
      sweepInterval: const Duration(milliseconds: 100),
    );
    addTearDown(() async {
      await scheduler.stop();
      await store.close();
    });

    await scheduler.start();
    expect((await store.fetchOutboundOp('op-retry'))?.attempts, 1);

    final sw = Stopwatch()..start();
    var attempts = 1;
    while (sw.elapsed < const Duration(seconds: 3) && attempts == 1) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      attempts = (await store.fetchOutboundOp('op-retry'))?.attempts ?? 1;
    }
    expect(attempts, 2,
        reason: 'the sweep must wake the dispatcher for a due retry; '
            'otherwise it waits for an unrelated enqueue that may never come');
  });

  test('stop() releases the transport state subscriptions',
      timeout: const Timeout(Duration(seconds: 15)), () async {
    final store = await storeWithPendingOp('op-stopped', 'c-stopped');
    final ws = _ScriptedTransport(connected: false);
    final rest = _ScriptedTransport(connected: false);
    final scheduler = schedulerFor(store, ws, rest);
    addTearDown(store.close);

    await scheduler.start();
    await scheduler.stop();
    ws.goConnected();

    expect(
      await dispatchedWithin(
        store,
        'op-stopped',
        timeout: const Duration(milliseconds: 500),
      ),
      isFalse,
      reason: 'a stopped scheduler must not be revived by a reconnect — '
          'the caller may already be closing the store.',
    );
  });

  test('an op a dead process left in flight goes again when a scheduler '
      'starts, not after the in-flight timeout',
      timeout: const Timeout(Duration(seconds: 15)), () async {
    final store = await storeWithPendingOp('op-orphan', 'c-orphan');
    // sent on a socket that died with its app: that ack is never coming
    await store.markOpInFlight(
        opId: 'op-orphan',
        messageId: null,
        nowMs: DateTime.now().millisecondsSinceEpoch);
    final ws = _ScriptedTransport();
    final scheduler = schedulerFor(store, ws, _ScriptedTransport());
    addTearDown(() async {
      await scheduler.stop();
      await store.close();
    });

    await scheduler.start();
    while (ws.sent.isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }

    expect(ws.sent, ['op-orphan'],
        reason: 'a push wake or the send job lives seconds; the 30 s '
            'in-flight timeout would outlive it');
  });

  test('the core sends only once what an earlier run left is marked: else what '
      'it sends is taken for that, and goes again', () async {
    final store = await storeWithPendingOp('op-left', 'c-left');
    await store.markOpInFlight(
        opId: 'op-left',
        messageId: null,
        nowMs: DateTime.now().millisecondsSinceEpoch);
    final scheduler =
        schedulerFor(store, _ScriptedTransport(), _ScriptedTransport());
    addTearDown(() async {
      await scheduler.stop();
      await store.close();
    });
    final found = Completer<OpStatus>();
    scheduler.sendBy(Future.value((what) async {
      final op = await store.fetchOutboundOp('op-left');
      if (!found.isCompleted) found.complete(op!.status);
      return {
        for (final list in ['ops', 'questions', 'changed', 'log'])
          list: const <Object>[],
        'signedOut': false,
      };
    }), (path, body) async => (404, const <int>[]));
    await scheduler.start();
    expect(await found.future, OpStatus.retrying);
  });
}

class _ScriptedTransport implements Transport {
  final _ackCtrl = StreamController<AckFrame>.broadcast();
  final _stateCtrl = StreamController<TransportState>.broadcast();
  TransportState _state;

  _ScriptedTransport({bool connected = true})
      : _state = connected
            ? TransportState.connected
            : TransportState.disconnected;

  /// What a real transport does on reconnect: flip `currentState`, then
  /// announce it.
  void goConnected() {
    _state = TransportState.connected;
    _stateCtrl.add(_state);
  }

  final sent = <String>[];

  @override
  Future<void> send(OutboundFrame frame) async =>
      sent.addAll(frame.ops.map((op) => op.opId));

  @override
  Stream<AckFrame> get acks => _ackCtrl.stream;

  @override
  Stream<TransportState> get state => _stateCtrl.stream;

  @override
  TransportState get currentState => _state;
}
