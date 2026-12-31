/// Every kind of op, from anyone, in any order, late, twice, on messages and
/// groups that may not be here: the Rust receiver (vartalap_core) must do with it
/// what the Dart one does, and tell the app the same.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:fixnum/fixnum.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:test/test.dart';
import 'package:vartalap_proto/vartalap_proto.dart' as pb;
import 'package:vartalap_store/vartalap_store.dart';
import 'package:vartalap_sync/vartalap_sync.dart';
import 'package:vartalap_transport/vartalap_transport.dart'
    show InboundEnvelope, dmChannelId, uuidBytes;

import 'rust_check.dart';

const _me = '0abcdef12';
const _others = ['0aabbccdd', '0a1b2c3d4', '0a9f8e7d6'];
const _groups = [
  '0190aaaa-bbbb-7ccc-8ddd-000000000001',
  '0190aaaa-bbbb-7ccc-8ddd-000000000002',
  '0190aaaa-bbbb-7ccc-8ddd-000000000003',
];
const _start = 1800000000000;
const _minute = 60000;

void main() {
  checkRust();
  // more of them: RUST_SEEDS=100 dart test test/rust_random_test.dart
  final seeds = int.parse(Platform.environment['RUST_SEEDS'] ?? '10');
  for (var seed = 0; seed < seeds; seed++) {
    test('any ops in any order, seed $seed', () => _run(seed, 90),
        timeout: const Timeout(Duration(minutes: 3)));
  }
  test('what chance seldom brings together', _rare);
}

Future<void> _rare() async {
  final store =
      await ChatStore.open(path: inMemoryDatabasePath, selfUserId: _me);
  final pushes = StreamController<InboundEnvelope>.broadcast();
  final r = InboundReceiver(
      store: store,
      pushes: pushes.stream,
      localUserId: _me,
      clock: FakeClock(_start));
  await r.start();
  addTearDown(() async {
    await r.stop();
    await pushes.close();
    await store.close();
  });
  final [peer, third, _] = _others;
  final group = _groups[0];
  var ops = 0;
  Future<void> push(String from, int at, List<int> payload) async {
    pushes.add(InboundEnvelope(
        opId: '0190aaaa-0000-4000-8000-${'${ops++}'.padLeft(12, '0')}',
        channelId: group,
        senderUserId: from,
        payload: payload,
        serverTimestampMs: at));
    await r.drainPending();
  }

  Future<void> say(String from, int at, pb.ChatPayloadType type, int message,
          {String? body, pb.EventRsvp? answer, int? marker}) =>
      push(
          from,
          at,
          pb.ChatPayload(
            version: 1,
            type: type,
            messageId: List.filled(16, message),
            body: body,
            contentType: 'text/calendar',
            emoji: 'x',
            eventRsvp: answer,
            markerServerTimestampMs: marker == null ? null : Int64(marker),
          ).writeToBuffer());

  await store.insertChannel(
      channelId: group, kind: 'group', ownerUserId: _me, createdAt: 1);
  for (final user in [_me, peer, third]) {
    await store.insertChannelMember(
        channelId: group, userId: user, role: 'member', joinedAt: 1);
  }
  const create = pb.ChatPayloadType.TYPE_MESSAGE_CREATE;
  const rsvp = pb.ChatPayloadType.TYPE_EVENT_RSVP;
  Future<Object?> of(int message, String column) async => (await store.db.query(
          'messages',
          where: 'message_id LIKE ?',
          whereArgs: ['0$message%']))
      .single[column];

  // a reaction taken back and given again, before its message and the last
  // one first
  await say(peer, 30, pb.ChatPayloadType.TYPE_REACTION_ADD, 1);
  await say(peer, 20, pb.ChatPayloadType.TYPE_REACTION_REMOVE, 1);
  await say(peer, 10, create, 1, body: 'text');
  expect(await store.db.query('reactions'), hasLength(1));

  // an older answer after a newer one
  await say(third, 50, rsvp, 1, answer: pb.EventRsvp.EVENT_RSVP_GOING);
  await say(third, 40, rsvp, 1, answer: pb.EventRsvp.EVENT_RSVP_NOT_GOING);
  expect((await store.db.query('event_rsvps')).single['going'], 1);

  // someone gone does not hold up a message's ticks
  await say(_me, 60, create, 2, body: 'ours');
  await push(third, 70, [
    0x53,
    ...pb.ServerEventPayload(
            memberRemoved: pb.ChannelMemberRemoved(
                channelId: group, member: third, removedAtMs: Int64(70)))
        .writeToBuffer()
  ]);
  await say(peer, 80, pb.ChatPayloadType.TYPE_DELIVERY_RECEIPT, 0, marker: 60);
  expect(await of(2, 'message_state'), 'delivered');
}

Future<void> _run(int seed, int ops) async {
  final random = Random(seed);
  T pick<T>(List<T> from) => from[random.nextInt(from.length)];
  bool once(int inHowMany) => random.nextInt(inHowMany) == 0;
  T? maybe<T>(T Function() value, [int inHowMany = 2]) =>
      once(inHowMany) ? value() : null;

  final store =
      await ChatStore.open(path: inMemoryDatabasePath, selfUserId: _me);
  final clock = FakeClock(_start);
  final pushes = StreamController<InboundEnvelope>.broadcast();
  final heard = told = <String>[];
  addTearDown(() => told = null);
  var receipts = true;
  // the first is announced here, the second only the server knows, the third
  // it does not show us
  final roster = (
    name: 'Trip "é"',
    avatarUrl: 'a/1',
    roles: {_others[0]: 'owner', _others[1]: 'admin', _me: 'member'},
    createdAt: _start - 50 * _minute,
  );
  final r = InboundReceiver(
    store: store,
    pushes: pushes.stream,
    localUserId: _me,
    clock: clock,
    resolveGroup: (id) async => id == _groups[1] ? roster : null,
    dmReadReceipts: () => receipts,
    contactJoined: (user) => heard.add('ContactJoined { user: "$user" }'),
    askOwnMessages: (channel, peer, since, upTo) =>
        heard.add('AskOwn { channel: "$channel", peer: "$peer", '
            'since_ms: $since, up_to_ms: $upTo }'),
    resendOwnMessages: (peer, channel, since, upTo) =>
        heard.add('SendBack { channel: "$channel", peer: "$peer", '
            'since_ms: $since, up_to_ms: $upTo }'),
    liveLocation: (_, chat) async =>
        heard.add('LiveLocation { payload: ${chat.writeToBuffer()} }'),
  );
  r.peerMessagesStored.listen((c) => heard.add('New { channel: "$c" }'));
  r.typingEvents.listen((t) => heard.add('Typing { '
      'channel: "${t.channelId}", user: "${t.userId}", on: ${t.isTyping}, '
      'at_ms: ${t.emittedAtMs} }'));
  await r.start();
  addTearDown(() async {
    await r.stop();
    await pushes.close();
    await store.close();
  });

  final ids = {
    for (final user in [_me, ..._others])
      user: Uuid7Gen(userIdBits: Uuid7Gen.parseUserIdHex(user))
  };
  int time() => _start - 20 * _minute + random.nextInt(25 * _minute);
  // few of each, so that ops meet; very few in every other run
  final few = seed.isOdd;
  final times = List.generate(few ? 5 : 12, (_) => time());
  final messages = [
    for (var i = 0; i < (few ? 3 : 10); i++)
      ids[pick([_me, ..._others])]!.next(nowMs: pick(times))
  ];
  List<String> some(List<String> from) =>
      from.where((_) => random.nextBool()).toList();
  final everyone = [_me, ..._others];
  final sent = <InboundEnvelope>[];

  /// [theirs]: messages its sender wrote, which only they may change.
  pb.ChatPayload chat(List<String> theirs, {bool ephemeral = false}) {
    final type = pick([
      for (var i = 0; i < 8; i++) pb.ChatPayloadType.TYPE_MESSAGE_CREATE,
      for (var i = 0; i < 3; i++) ...[
        pb.ChatPayloadType.TYPE_MESSAGE_UPDATE,
        pb.ChatPayloadType.TYPE_EVENT_RSVP,
        pb.ChatPayloadType.TYPE_DELIVERY_RECEIPT,
      ],
      if (ephemeral)
        for (var i = 0; i < 40; i++) pb.ChatPayloadType.TYPE_TYPING,
      ...pb.ChatPayloadType.values,
    ]);
    return pb.ChatPayload(
      version: 1,
      type: type,
      messageId: once(40)
          ? [1, 2]
          : uuidBytes(
              pick(theirs.isNotEmpty && once(2) ? theirs : messages)),
      groupId: maybe(() => uuidBytes(pick(_groups)), 8),
      body: maybe(() => pick(['', 'hello', 'é "quoted"\n']), 1),
      contentType: maybe(() => pick(['', 'text/calendar', 'text/calendar'])),
      attachments: [
        if (once(4))
          pb.Attachment(
              url: 'x/${random.nextInt(9)}',
              mimeType: 'image/jpeg',
              sizeBytes: Int64(random.nextInt(1 << 30)),
              thumbnail: [1, 2, 3]),
        if (once(8)) pb.Attachment(url: 'y'),
      ],
      replyToMessageId: maybe(() => uuidBytes(pick(messages)), 5),
      emoji: pick(['👍', '❤️']),
      forwardSource: maybe(() => pb.ForwardSource(forwardCount: 2), 5),
      isTyping: once(2),
      markerServerTimestampMs: Int64(once(9) ? 0 : pick(times)),
      sinceServerTimestampMs: Int64(pick(times)),
      timerSec: once(few ? 2 : 4) ? pick([1, 300, 900, 1200]) : 0,
      secureBox: maybe(() => [9, 9], 9),
      secureKey: maybe(() => [8, 8], 12),
      eventRsvp: pick(pb.EventRsvp.values),
      secureTitle: maybe(() => ' a \t title ${'long ' * random.nextInt(20)}'),
      linkPreview: maybe(
          () => pb.ChatLinkPreview(
              url: 'https://e.example',
              title: 't' * pick([3, 1024, 1025]),
              imageJpeg: List.filled(pick([0, 9]), 1)),
          6),
    );
  }

  pb.ServerEventPayload event() {
    final group = pick(_groups);
    final user = pick(_others);
    final at = Int64(pick(times));
    final e = pb.ServerEventPayload(version: 1);
    switch (random.nextInt(14)) {
      case 0:
        final members = some(everyone);
        e.channelCreated = pb.ChannelCreated(
            channelId: _groups[0],
            kind: 'group',
            name: pick(['', 'New "é"']),
            members: members,
            creator: user,
            createdAtMs: at);
      case 1 || 2 || 3:
        e.memberAdded = pb.ChannelMemberAdded(
            channelId: group,
            members: some(everyone),
            addedAtMs: at,
            role: pick(['', '', 'member', 'admin', 'owner']));
      case 4 || 5:
        e.memberRemoved = pb.ChannelMemberRemoved(
            channelId: group, member: pick(everyone), removedAtMs: at);
      case 6:
        e.channelEdited = pb.ChannelEdited(
            channelId: group,
            name: maybe(() => pick(['', 'Name'])),
            avatarUrl: maybe(() => pick(['', 'a/2'])));
      case 7:
        e.channelDeleted = pb.ChannelDeleted(channelId: group);
      case 8:
        e.profileEdited = pb.ProfileEdited(
            userId: user,
            displayName: maybe(() => pick(['', 'Asha'])),
            avatarUrl: maybe(() => pick(['', 'a/3'])),
            statusText: maybe(() => pick(['', 'busy'])));
      case 9:
        e.usernameChanged =
            pb.UsernameChanged(userId: user, newUsername: pick(['', 'asha']));
      case 10:
        e.messageStateChanged = pb.MessageStateChanged(
            messageId: pick(messages),
            newState: pick(pb.MessageStateValue.values),
            changedAtMs: at);
      case 11:
        e.inviteSent = pb.InviteSent(
            channelId: pick(['', group]),
            users: some(everyone),
            name: pick(['', 'Trip']),
            atMs: at);
      case 12:
        e.inviteAnswered = pb.InviteAnswered(
            channelId: pick(['', group]),
            user: pick(everyone),
            answer: pick(pb.InviteAnswer.values));
      case 13:
        if (once(2)) {
          e.contactJoined = pb.ContactJoined(userId: user);
        } else {
          e.typing = pb.Typing(isTyping: once(2));
        }
    }
    return e;
  }

  /// What this phone does itself between two ops.
  Future<void> meanwhile() async {
    final message = [pick(messages)];
    switch (random.nextInt(7)) {
      case 0:
        await store.db.rawUpdate(
            'UPDATE messages SET server_timestamp_ms = NULL, '
            "message_state = 'pending' WHERE message_id = ? "
            "AND author_user_id = '$_me'",
            message);
      case 1:
        await store.db.rawUpdate(
            "UPDATE messages SET message_state = 'imported' "
            'WHERE message_id = ?',
            message);
      case 2:
        await store.db.rawUpdate(
            'UPDATE channels SET deleted_locally = 1, local_cut_ms = ? '
            'WHERE channel_id = ?',
            [pick(times), dmChannelId(_me, pick(_others))]);
      case 3:
        await store.recordLookupMisses(['h'], 1);
      case 4:
        receipts = !receipts;
      case 5:
        await store.db.insert('outbound_ops', {
          'op_id': 'leave',
          'transport': 'rest',
          'kind': 'remove_member',
          'rest_path': '/v3.0/channels/${_groups[1]}/members/$_me',
          'target_channel_id': _groups[1],
          'resource_id': _groups[1],
          'payload': Uint8List(1),
          'status': pick(['pending', 'rejected']),
          'next_retry_at': 1,
          'created_at': 1,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      case 6:
        // the groups the server lists (§15.6)
        final id = pick(_groups);
        await against(r, {'adopt': id, 'group': rosterJson(roster)},
            () => r.adoptGroups({id: roster}));
    }
  }

  for (var i = 0; i < ops; i++) {
    clock.advance(Duration(milliseconds: random.nextInt(20000)));
    if (once(4)) await meanwhile();
    final from = pick([_me, _me, ..._others]);
    final theirs = [
      for (final row in await store.db.query('messages',
          where: "author_user_id = ? AND message_id NOT LIKE 'ge-%'",
          whereArgs: [from]))
        row['message_id'] as String
    ];
    final ephemeral = once(12);
    final said = once(ephemeral ? 9 : 3) ? event() : null;
    // a group's event comes on the group
    final about = said == null
        ? null
        : [
            said.channelCreated.channelId, said.memberAdded.channelId, //
            said.memberRemoved.channelId, said.channelEdited.channelId,
            said.channelDeleted.channelId, said.inviteSent.channelId,
            said.inviteAnswered.channelId,
          ].join();
    final channel = pick([
      dmChannelId(_me, from),
      dmChannelId(_me, from),
      _groups[0],
      ..._groups,
      dmChannelId(_others[0], _others[1]),
      '0190aaaa-bbbb-7ccc-8ddd-00000000000f',
    ]);
    final env = sent.isNotEmpty && once(12)
        ? pick(sent)
        : InboundEnvelope(
            opId: ids[from]!.next(nowMs: time()),
            channelId:
                (about ?? '').isEmpty || once(9) ? channel : about ?? '',
            senderUserId: from,
            payload: once(50)
                ? [0x08]
                : said != null
                    ? [0x53, ...said.writeToBuffer()]
                    : chat(theirs, ephemeral: ephemeral).writeToBuffer(),
            ephemeral: ephemeral,
            serverTimestampMs: once(20) ? 0 : pick(times),
          );
    sent.add(env);
    pushes.add(env);
    await r.drainPending();
  }
}
