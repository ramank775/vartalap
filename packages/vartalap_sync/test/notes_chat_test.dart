/// "Message yourself": a DM with ourselves never goes on the wire (one
/// phone per account, decision 183); its ops finish locally, offline too,
/// and its messages read as read.
library vartalap_sync.notes_chat_test;

import 'dart:async';

import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:test/test.dart';
import 'package:vartalap_store/vartalap_store.dart';
import 'package:vartalap_sync/vartalap_sync.dart';
import 'package:vartalap_transport/vartalap_transport.dart';

import 'rust_check.dart';

void main() {
  checkRust();
  const self = 'u-self';
  final notes = dmChannelId(self, self);

  test('a note is done at once, offline, read, and titled (You)', () async {
    final store =
        await ChatStore.open(path: inMemoryDatabasePath, selfUserId: self);
    final clock = FakeClock(1000000);
    final ws = _Offline();
    final scheduler = SyncScheduler(
      store: store,
      wsTransport: ws,
      restTransport: _Offline(),
      backoff: const FixedBackoff(Duration(milliseconds: 10)),
      clock: clock,
    )..selfUserId = self;
    await store.insertChannel(
        channelId: notes,
        kind: 'one_to_one',
        ownerUserId: self,
        createdAt: 1,
        name: 'Raman');
    for (final role in ['owner', 'member']) {
      await store.insertChannelMember(
          channelId: notes, userId: self, role: role, joinedAt: 1);
    }
    await store.enqueueLocalMessage(
      message: MessageRow(
        messageId: 'm-1',
        channelId: notes,
        authorUserId: self,
        body: 'milk, eggs',
        contentType: null,
        replyToMessageId: null,
        clientTimestampMs: 1000,
        serverTimestampMs: null,
        state: MessageState.pending,
        stateUpdatedAt: 1000,
        isEdited: false,
        lastEditMs: null,
        tombstoned: false,
        tombstonePendingUntil: null,
      ),
      op: OutboundOpRow(
        opId: 'op-1',
        transport: OpTransport.ws,
        kind: OpKind.chatPayload,
        restMethod: null,
        restPath: null,
        resourceId: notes,
        payload: const [8, 1],
        status: OpStatus.pending,
        attempts: 0,
        nextRetryAt: 0,
        dispatchedAt: null,
        lastError: null,
        acknowledgedAt: null,
        createdAt: 1000,
        targetMessageId: 'm-1',
        targetChannelId: notes,
      ),
      nowMs: 1000,
    );

    await scheduler.start();
    scheduler.tickSoon();
    for (var i = 0; i < 20; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }

    expect(ws.sent, 0);
    expect(await store.fetchOutboundOp('op-1'), isNull);
    final m = (await store.fetchMessage('m-1'))!;
    expect([m.state, m.serverTimestampMs], [MessageState.read, 1000000]);
    final chat = (await store.fetchChannel(notes))!;
    expect([chat.notes, chat.title], [true, 'Raman (You)']);

    await scheduler.stop();
    await store.close();
  });
}

class _Offline implements Transport {
  var sent = 0;

  @override
  Future<void> send(OutboundFrame frame) async => sent++;

  @override
  Stream<AckFrame> get acks => const Stream.empty();

  @override
  Stream<TransportState> get state => const Stream.empty();

  @override
  TransportState get currentState => TransportState.disconnected;
}
