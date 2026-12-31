/// SYNC_PROTOCOL §28, decision 305: a phone that lost some of its own
/// messages (a power cut took its newest writes) learns so from a receipt
/// and gets them back from the other phone.
library;

import 'dart:async';

import 'package:fixnum/fixnum.dart' as fixnum;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:test/test.dart';
import 'package:vartalap_proto/vartalap_proto.dart' as pb;
import 'package:vartalap_store/vartalap_store.dart';
import 'package:vartalap_sync/vartalap_sync.dart';
import 'package:vartalap_transport/vartalap_transport.dart'
    show InboundEnvelope, uuidBytes;

import 'rust_check.dart';

const _channel = 'c-own-1';
const _me = '0abcdef12';
const _peer = '0aabbccdd';

void main() {
  checkRust();
  late ChatStore store;
  late StreamController<InboundEnvelope> pushes;
  late InboundReceiver receiver;
  late List<String> asks, answers;
  var op = 0;
  final mine = Uuid7Gen(userIdBits: Uuid7Gen.parseUserIdHex(_me));
  final theirs = Uuid7Gen(userIdBits: Uuid7Gen.parseUserIdHex(_peer));

  setUp(() async {
    asks = [];
    answers = [];
    store = await ChatStore.open(path: inMemoryDatabasePath);
    await store.insertChannel(
        channelId: _channel, kind: 'group', ownerUserId: _me, createdAt: 1);
    pushes = StreamController<InboundEnvelope>.broadcast();
    receiver = InboundReceiver(
      store: store,
      pushes: pushes.stream,
      localUserId: _me,
      clock: FakeClock(1000),
      askOwnMessages: (c, p, since, upTo) => asks.add('$c $p $since..$upTo'),
      resendOwnMessages: (r, c, since, upTo) =>
          answers.add('$r $c $since..$upTo'),
    );
    await receiver.start();
  });

  tearDown(() async {
    await receiver.stop();
    await pushes.close();
    await store.close();
  });

  Future<void> push(pb.ChatPayload chat, {String from = _peer}) async {
    pushes.add(InboundEnvelope(
      opId: theirs.next(nowMs: 9000 + op++),
      channelId: _channel,
      payload: chat.writeToBuffer(),
      senderUserId: from,
      serverTimestampMs: 9000 + op,
    ));
    for (var i = 0; i < 10; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  Future<String> ownAt(int at) async {
    final id = mine.next(nowMs: at - 3);
    await store.applyInboundMessage(
      localUserId: _me,
      channelId: _channel,
      opId: 'seed-$at',
      messageId: id,
      senderUserId: _me,
      body: 'mine $at',
      contentType: null,
      attachments: null,
      forwardSource: null,
      replyToMessageId: null,
      clientTimestampMs: at - 3,
      serverTimestampMs: at,
      nowMs: at,
    );
    return id;
  }

  pb.ChatPayload delivered(int marker) => pb.ChatPayload(
      version: 1,
      type: pb.ChatPayloadType.TYPE_DELIVERY_RECEIPT,
      markerServerTimestampMs: fixnum.Int64(marker));

  pb.ChatPayload resent(String id, int at, String body) => pb.ChatPayload(
      version: 1,
      type: pb.ChatPayloadType.TYPE_MESSAGE_RESENT,
      messageId: uuidBytes(id),
      markerServerTimestampMs: fixnum.Int64(at),
      body: body);

  test(
      'a receipt past our newest message asks its sender, once; one we hold, '
      'or a chat with none of ours, asks nothing', () async {
    await push(delivered(7000));
    expect(asks, isEmpty, reason: 'none of ours here: a new phone');

    await ownAt(5000);
    await push(delivered(5000));
    expect(asks, isEmpty, reason: 'we hold the message it names');

    await push(delivered(7000));
    await push(delivered(7000));
    expect(asks, ['$_channel $_peer 5000..7000']);
  });

  test('a message we deleted here is never asked back', () async {
    await ownAt(5000);
    final gone = await ownAt(7000);
    await store.deleteMessagesLocal([gone]);
    await push(delivered(7000));
    expect(asks, isEmpty);
  });

  test(
      'a copy comes back as ours, at its own time, only inside what we asked '
      'and only with our id in it', () async {
    await ownAt(5000);
    await push(delivered(7000));
    final lost = mine.next(nowMs: 6900);
    await push(resent(lost, 7000, 'the lost photo'));
    final row = await store.fetchMessage(lost);
    expect(
        (row?.authorUserId, row?.body, row?.serverTimestampMs, row?.state),
        (_me, 'the lost photo', 7000, MessageState.delivered));

    final outside = mine.next(nowMs: 7100);
    await push(resent(outside, 7200, 'not asked for'));
    final forged = theirs.next(nowMs: 6950);
    await push(resent(forged, 6990, 'not ours'));
    expect(await store.fetchMessage(outside), isNull);
    expect(await store.fetchMessage(forged), isNull);
  });

  test("the other phone's ask goes to resendOwnMessages", () async {
    await push(pb.ChatPayload(
        version: 1,
        type: pb.ChatPayloadType.TYPE_MESSAGE_RESEND_REQUEST,
        sinceServerTimestampMs: fixnum.Int64(5000),
        markerServerTimestampMs: fixnum.Int64(7000)));
    expect(answers, ['$_peer $_channel 5000..7000']);
  });
}
