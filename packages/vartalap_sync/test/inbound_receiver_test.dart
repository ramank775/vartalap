import 'dart:async';
import 'dart:typed_data';

import 'package:fixnum/fixnum.dart' as fixnum;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:test/test.dart';
import 'package:vartalap_proto/vartalap_proto.dart' as pb;
import 'package:vartalap_store/vartalap_store.dart';
import 'package:vartalap_sync/vartalap_sync.dart';
import 'package:vartalap_transport/vartalap_transport.dart'
    show InboundEnvelope, uuidBytes, uuidText;

import 'rust_check.dart';

const _channelId = 'c-inbound-1';
const _selfUserId = '0abcdef12';
const _peerUserId = '0aabbccdd';
const _thirdUserId = '0a1b2c3d4';

void main() {
  checkRust();
  late ChatStore store;
  late StreamController<InboundEnvelope> pushes;
  late InboundReceiver receiver;
  late FakeClock clock;
  late List<pb.ChatPayload> peerChats;

  setUp(() async {
    peerChats = [];
    store = await ChatStore.open(path: inMemoryDatabasePath);
    await store.insertChannel(
      channelId: _channelId,
      kind: 'one_to_one',
      ownerUserId: _selfUserId,
      createdAt: 1,
    );
    pushes = StreamController<InboundEnvelope>.broadcast();
    clock = FakeClock(1000);
    receiver = InboundReceiver(
      store: store,
      pushes: pushes.stream,
      localUserId: _selfUserId,
      clock: clock,
      peerMessage: (channelId, chat) {
        expect(channelId, _channelId);
        peerChats.add(chat);
      },
    );
    await receiver.start();
  });

  tearDown(() async {
    await receiver.stop();
    await pushes.close();
    await store.close();
  });

  test('TYPE_MESSAGE_CREATE applies and chat list re-emits preview', () async {
    final listStream =
        store.watchChannelList().asBroadcastStream();
    // First emission: the channel has no last message yet, so the chat
    // list (which only surfaces channels with a last message, since
    // fac0ce2) starts empty.
    final first = await listStream.first;
    expect(first, isEmpty);

    final nextEmit = listStream.firstWhere(
      (entries) => entries.single.lastMessagePreview == 'hi there',
    );

    pushes.add(_makeEnvelope(
      opId: 'op-create-1',
      senderUserId: _peerUserId,
      payload: _chatPayload(
        type: pb.ChatPayloadType.TYPE_MESSAGE_CREATE,
        messageId: _mid('m-1'),
        body: 'hi there',
      ),
      serverTimestampMs: 5000,
    ));

    final entries = await nextEmit.timeout(const Duration(seconds: 2));
    expect(entries.single.lastMessagePreview, 'hi there');
    expect(entries.single.lastMessageAuthor, _peerUserId);
    expect(entries.single.unreadCount, 1);

    final row = await store.fetchMessage(_mid('m-1'));
    expect(row, isNotNull);
    expect(row!.body, 'hi there');
    expect(row.state, MessageState.sent);
    expect(row.serverTimestampMs, 5000);
    expect(peerChats.single.body, 'hi there',
        reason: 'the app hears of it, for the gallery');
  });

  // A push wake and the hourly check pull the same message at once: the
  // slower one cannot open it any more, and it showed "Waiting for this
  // message" and asked for a re-send of a message already in the chat.
  test('an op another engine stored meanwhile is not waited for', () async {
    await receiver.stop();
    final asked = <String>[];
    receiver = InboundReceiver(
      store: store,
      pushes: pushes.stream,
      localUserId: _selfUserId,
      clock: clock,
      open: (env) async {
        await store.applyInboundMessage(
          localUserId: _selfUserId,
          channelId: _channelId,
          opId: env.opId,
          messageId: 'm-raced',
          senderUserId: _peerUserId,
          body: 'hello',
          contentType: null,
          attachments: null,
          forwardSource: null,
          replyToMessageId: null,
          clientTimestampMs: 1,
          serverTimestampMs: env.serverTimestampMs,
          nowMs: 2,
        );
        return null;
      },
      undecryptable: (env) async => asked.add(env.opId),
    );
    await receiver.start();

    pushes.add(_makeEnvelope(
      opId: 'op-raced',
      senderUserId: _peerUserId,
      payload: const [1],
      serverTimestampMs: 5000,
    ));
    await receiver.drainPending();

    final rows = await store.db.query('messages');
    expect(rows.map((r) => r['message_id']), ['m-raced']);
    expect(asked, isEmpty);
  });

  test('duplicate op_id is deduped (§7.2)', () async {
    final env = _makeEnvelope(
      opId: 'op-dup',
      senderUserId: _peerUserId,
      payload: _chatPayload(
        type: pb.ChatPayloadType.TYPE_MESSAGE_CREATE,
        messageId: _mid('m-dup'),
        body: 'once',
      ),
      serverTimestampMs: 6000,
    );
    pushes.add(env);
    await _settle(store, _mid('m-dup'), present: true);

    pushes.add(env);
    await _pumpQueue();

    // Still exactly one row, exactly one op_id_seen record, unread_count
    // still 1 (not bumped twice).
    final rows = await store.db.rawQuery(
      'SELECT COUNT(*) c FROM messages WHERE message_id = ?',
      [_mid('m-dup')],
    );
    expect(rows.single['c'], 1);
    final seen = await store.db.rawQuery(
      'SELECT COUNT(*) c FROM op_id_seen WHERE channel_id = ? AND op_id = ?',
      [_channelId, 'op-dup'],
    );
    expect(seen.single['c'], 1);
    final chan = await store.db.query(
      'channels',
      columns: const ['unread_count'],
      where: 'channel_id = ?',
      whereArgs: [_channelId],
    );
    expect(chan.single['unread_count'], 1);
    expect(peerChats, hasLength(1), reason: 'a repeat is not news');
  });

  test(
    'TYPE_MESSAGE_UPDATE from non-author is silently dropped '
    'but op_id_seen is recorded (§6a.4)',
    () async {
      // Seed a message authored by _peerUserId.
      pushes.add(_makeEnvelope(
        opId: 'op-seed',
        senderUserId: _peerUserId,
        payload: _chatPayload(
          type: pb.ChatPayloadType.TYPE_MESSAGE_CREATE,
          messageId: _mid('m-gate'),
          body: 'original',
        ),
        serverTimestampMs: 7000,
      ));
      await _settle(store, _mid('m-gate'), present: true);

      // Attempt an update from _thirdUserId — gate should reject.
      pushes.add(_makeEnvelope(
        opId: 'op-bad-update',
        senderUserId: _thirdUserId,
        payload: _chatPayload(
          type: pb.ChatPayloadType.TYPE_MESSAGE_UPDATE,
          messageId: _mid('m-gate'),
          body: 'hijacked',
        ),
        serverTimestampMs: 7100,
      ));
      await _pumpQueue();

      final row = await store.fetchMessage(_mid('m-gate'));
      expect(row!.body, 'original',
          reason: 'non-author update must be silently dropped');
      expect(row.isEdited, isFalse);

      final seen = await store.db.rawQuery(
        'SELECT COUNT(*) c FROM op_id_seen '
        'WHERE channel_id = ? AND op_id = ?',
        [_channelId, 'op-bad-update'],
      );
      expect(seen.single['c'], 1,
          reason:
              'op_id_seen must record even on gate drop so re-fanout is a no-op');
    },
  );

  test('TYPE_MESSAGE_DELETE with matching authorship tombstones', () async {
    pushes.add(_makeEnvelope(
      opId: 'op-seed-del',
      senderUserId: _peerUserId,
      payload: _chatPayload(
        type: pb.ChatPayloadType.TYPE_MESSAGE_CREATE,
        messageId: _mid('m-del'),
        body: 'soon to die',
      ),
      serverTimestampMs: 8000,
    ));
    await _settle(store, _mid('m-del'), present: true);

    pushes.add(_makeEnvelope(
      opId: 'op-del',
      senderUserId: _peerUserId,
      payload: _chatPayload(
        type: pb.ChatPayloadType.TYPE_MESSAGE_DELETE,
        messageId: _mid('m-del'),
      ),
      serverTimestampMs: 8100,
    ));

    // Poll for tombstone flip.
    for (var i = 0; i < 50; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
      final r = await store.db.query(
        'messages',
        columns: const ['tombstoned', 'body'],
        where: 'message_id = ?',
        whereArgs: [_mid('m-del')],
      );
      if ((r.single['tombstoned'] as int) == 1) {
        expect(r.single['body'], isNull);
        return;
      }
    }
    fail('message was not tombstoned within timeout');
  });

  test('decision 222: a delete counts only if its op id was minted within '
      '5 minutes (plus grace) of the message, however late it arrives',
      () async {
    const sent = 1700000000000;
    String op7(int ms) {
      final h = ms.toRadixString(16).padLeft(12, '0');
      return '${h.substring(0, 8)}-${h.substring(8)}-7000-8000-000000000001';
    }

    for (final id in ['m-young', 'm-old']) {
      pushes.add(_makeEnvelope(
        opId: 'op-seed-$id',
        senderUserId: _peerUserId,
        payload: _chatPayload(
          type: pb.ChatPayloadType.TYPE_MESSAGE_CREATE,
          messageId: _mid(id),
          body: id,
        ),
        serverTimestampMs: sent,
      ));
      await _settle(store, _mid(id), present: true);
    }
    // Pressed at 4:59 while offline, delivered two hours later.
    pushes.add(_makeEnvelope(
      opId: op7(sent + 299000),
      senderUserId: _peerUserId,
      payload: _chatPayload(
        type: pb.ChatPayloadType.TYPE_MESSAGE_DELETE,
        messageId: _mid('m-young'),
      ),
      serverTimestampMs: sent + 7200000,
    ));
    // Pressed at 10:00, delivered at once.
    pushes.add(_makeEnvelope(
      opId: op7(sent + 600000),
      senderUserId: _peerUserId,
      payload: _chatPayload(
        type: pb.ChatPayloadType.TYPE_MESSAGE_DELETE,
        messageId: _mid('m-old'),
      ),
      serverTimestampMs: sent + 600000,
    ));
    await _pumpQueue();

    expect((await store.fetchMessage(_mid('m-young')))!.tombstoned, isTrue);
    expect((await store.fetchMessage(_mid('m-old')))!.tombstoned, isFalse);
  });

  test('decision 222: a secure message keeps its box and key apart from '
      'the body; a timed one keeps its timer', () async {
    pushes.add(_makeEnvelope(
      opId: 'op-secure',
      senderUserId: _peerUserId,
      payload: pb.ChatPayload(
        version: 1,
        type: pb.ChatPayloadType.TYPE_MESSAGE_CREATE,
        messageId: uuidBytes(_mid('m-secure')),
        contentType: kSecureType,
        secureBox: [1, 1, 9, 9],
        secureKey: List.filled(32, 7),
        timerSec: 300,
      ).writeToBuffer(),
      serverTimestampMs: 5000,
    ));
    await _settle(store, _mid('m-secure'), present: true);
    final m = (await store.fetchMessage(_mid('m-secure')))!;
    expect([m.body, m.contentType, m.timerSec], [null, kSecureType, 300]);
    final secure = pb.ChatPayload.fromBuffer(m.secure!);
    expect(secure.secureBox, [1, 1, 9, 9]);
    expect(secure.secureKey, List.filled(32, 7));
  });

  test('SYNC_PROTOCOL 20.4: a secure message\'s title is kept as its body, '
      'on one line and cut to 60 characters; a body beside the box is not '
      'kept', () async {
    for (final (id, title) in [
      ('m-titled', 'Netflix\npassword'),
      ('m-long', 'x' * 70),
    ]) {
      pushes.add(_makeEnvelope(
        opId: 'op-$id',
        senderUserId: _peerUserId,
        payload: pb.ChatPayload(
          version: 1,
          type: pb.ChatPayloadType.TYPE_MESSAGE_CREATE,
          messageId: uuidBytes(_mid(id)),
          contentType: kSecureType,
          body: 'not a secure message body',
          secureBox: [1, 1, 9, 9],
          secureKey: List.filled(32, 7),
          secureTitle: title,
        ).writeToBuffer(),
        serverTimestampMs: 5000,
      ));
      await _settle(store, _mid(id), present: true);
    }
    expect((await store.fetchMessage(_mid('m-titled')))!.body,
        'Netflix password');
    expect((await store.fetchMessage(_mid('m-long')))!.body, 'x' * 60);
  });

  test('SYNC_PROTOCOL 27: a link preview is stored with its message; one '
      'over the limits is dropped and the text kept', () async {
    for (final (id, image) in [
      ('m-preview', List.filled(1000, 1)),
      ('m-preview-big', List.filled(64 * 1024 + 1, 1)),
    ]) {
      pushes.add(_makeEnvelope(
        opId: 'op-$id',
        senderUserId: _peerUserId,
        payload: pb.ChatPayload(
          version: 1,
          type: pb.ChatPayloadType.TYPE_MESSAGE_CREATE,
          messageId: uuidBytes(_mid(id)),
          body: 'see https://example.com/a',
          linkPreview: pb.ChatLinkPreview(
            url: 'https://example.com/a',
            title: 'A page',
            imageJpeg: image,
          ),
        ).writeToBuffer(),
        serverTimestampMs: 5500,
      ));
      await _settle(store, _mid(id), present: true);
    }
    final kept = (await store.fetchMessage(_mid('m-preview')))!;
    final p = pb.ChatLinkPreview.fromBuffer(kept.linkPreview!);
    expect([p.url, p.title, p.imageJpeg.length],
        ['https://example.com/a', 'A page', 1000]);
    final big = (await store.fetchMessage(_mid('m-preview-big')))!;
    expect(big.body, 'see https://example.com/a');
    expect(big.linkPreview, isNull);
  });

  test('SYNC_PROTOCOL 25.1: a forward is stored as one, with or without '
      'its source; a create never is', () async {
    for (final (id, type, source) in [
      ('m-fwd', pb.ChatPayloadType.TYPE_MESSAGE_FORWARD,
          pb.ForwardSource(forwardCount: 3)),
      ('m-fwd-bare', pb.ChatPayloadType.TYPE_MESSAGE_FORWARD, null),
      ('m-plain', pb.ChatPayloadType.TYPE_MESSAGE_CREATE,
          pb.ForwardSource(forwardCount: 2)),
    ]) {
      pushes.add(_makeEnvelope(
        opId: 'op-$id',
        senderUserId: _peerUserId,
        payload: pb.ChatPayload(
          version: 1,
          type: type,
          messageId: uuidBytes(_mid(id)),
          body: id,
          forwardSource: source,
        ).writeToBuffer(),
        serverTimestampMs: 6000,
      ));
      await _settle(store, _mid(id), present: true);
    }
    final fwd = (await store.fetchMessage(_mid('m-fwd')))!;
    expect(pb.ForwardSource.fromBuffer(fwd.forwardSource!).forwardCount, 3);
    expect((await store.fetchMessage(_mid('m-fwd-bare')))!.forwardSource,
        isNotNull);
    expect((await store.fetchMessage(_mid('m-plain')))!.forwardSource, isNull);
  });

  test('decision 134: an event reply lands on the event, the newest one '
      'counting', () async {
    pushes.add(_makeEnvelope(
      opId: 'op-event',
      senderUserId: _peerUserId,
      payload: pb.ChatPayload(
        version: 1,
        type: pb.ChatPayloadType.TYPE_MESSAGE_CREATE,
        messageId: uuidBytes(_mid('m-event')),
        body: 'BEGIN:VCALENDAR',
        contentType: 'text/calendar',
      ).writeToBuffer(),
      serverTimestampMs: 7000,
    ));
    await _settle(store, _mid('m-event'), present: true);
    for (final (n, answer) in [
      (1, pb.EventRsvp.EVENT_RSVP_GOING),
      (2, pb.EventRsvp.EVENT_RSVP_NOT_GOING),
    ]) {
      pushes.add(_makeEnvelope(
        opId: 'op-rsvp-$n',
        senderUserId: _peerUserId,
        payload: pb.ChatPayload(
          version: 1,
          type: pb.ChatPayloadType.TYPE_EVENT_RSVP,
          messageId: uuidBytes(_mid('m-event')),
          eventRsvp: answer,
        ).writeToBuffer(),
        serverTimestampMs: 7000 + n,
      ));
      await _pumpQueue();
    }
    final event = (await store.fetchChannelMessages(_channelId))
        .firstWhere((m) => m.messageId == _mid('m-event'));
    expect(event.rsvps, {_peerUserId: false});
  });

  test('decision 218: a message id that is not 16 bytes is malformed, '
      'dropped', () async {
    pushes.add(_makeEnvelope(
      opId: 'op-short-id',
      senderUserId: _peerUserId,
      payload: pb.ChatPayload(
        version: 1,
        type: pb.ChatPayloadType.TYPE_MESSAGE_CREATE,
        messageId: List.filled(15, 7),
        body: 'short id',
      ).writeToBuffer(),
      serverTimestampMs: 500,
    ));
    await _pumpQueue();
    expect(await store.db.query('messages', where: "body = 'short id'"),
        isEmpty);
  });

  test(
    'decision 218: a group receipt over 1:1 ticks our messages in that group '
    'once every member is past them (decision 202), and makes no chat',
    () async {
      const group = '0190aaaa-bbbb-7ccc-8ddd-eeeeffff0218';
      await store.insertChannel(
          channelId: group, kind: 'group', ownerUserId: _selfUserId,
          createdAt: 1);
      for (final u in [_selfUserId, _peerUserId, _thirdUserId]) {
        await store.insertChannelMember(
            channelId: group, userId: u, role: 'member', joinedAt: 1);
      }
      await store.db.insert('messages', {
        'message_id': 'own-100',
        'channel_id': group,
        'author_user_id': _selfUserId,
        'client_timestamp_ms': 100,
        'server_timestamp_ms': 100,
        'message_state': MessageState.sent.wire,
        'state_updated_at': 1,
      });
      var n = 0;
      Future<MessageState> receipt(String from, pb.ChatPayloadType type) async {
        n++;
        pushes.add(_makeEnvelope(
          channelId: dmChannelId(_selfUserId, from),
          opId: 'op-g$n',
          senderUserId: from,
          payload: pb.ChatPayload(
            version: 1,
            type: type,
            markerServerTimestampMs: fixnum.Int64(150),
            groupId: uuidBytes(group),
          ).writeToBuffer(),
          serverTimestampMs: 400 + n,
        ));
        await _pumpQueue();
        return (await store.fetchMessage('own-100'))!.state;
      }

      expect(await receipt(_peerUserId, pb.ChatPayloadType.TYPE_READ_RECEIPT),
          MessageState.sent,
          reason: 'the third member has not got it yet');
      expect(
          await receipt(
              _thirdUserId, pb.ChatPayloadType.TYPE_DELIVERY_RECEIPT),
          MessageState.delivered);
      expect(
          await receipt(_thirdUserId, pb.ChatPayloadType.TYPE_READ_RECEIPT),
          MessageState.read);
      for (final peer in [_peerUserId, _thirdUserId]) {
        expect(await store.channelExists(dmChannelId(_selfUserId, peer)),
            isFalse,
            reason: 'a group receipt rides the 1:1 channel, it is no chat');
      }
      // Message info (SYNC_PROTOCOL §25.2): each at its receipt's time.
      expect({
        for (final r in await store.fetchMessageReceipts('own-100', _selfUserId))
          r.userId: (r.deliveredAtMs, r.readAtMs),
      }, {
        _peerUserId: (401, 401),
        _thirdUserId: (402, 403),
      });
    },
  );

  // --- Out-of-order arrival (SYNC_PROTOCOL §6b) --------------------------

  Future<String?> bodyOf(String id) async =>
      (await store.fetchMessage(_mid(id)))?.body;
  Future<int> parked() async => (await store.db
          .rawQuery('SELECT COUNT(*) c FROM pending_ops'))
      .single['c'] as int;
  InboundEnvelope create(String id, String body, int ts,
          {String sender = _peerUserId}) =>
      _makeEnvelope(
        opId: 'op-create-$id',
        senderUserId: sender,
        payload: _chatPayload(
          type: pb.ChatPayloadType.TYPE_MESSAGE_CREATE,
          messageId: id,
          body: body,
        ),
        serverTimestampMs: ts,
      );

  test('an edit that beats its create is applied when the create lands',
      () async {
    pushes.add(_makeEnvelope(
      opId: 'op-early-edit',
      senderUserId: _peerUserId,
      payload: _chatPayload(
        type: pb.ChatPayloadType.TYPE_MESSAGE_UPDATE,
        messageId: _mid('m-late'),
        body: 'edited',
      ),
      serverTimestampMs: 9100,
    ));
    await _pumpQueue();
    expect(await store.fetchMessage(_mid('m-late')), isNull);
    expect(await parked(), 1, reason: 'kept, not dropped');
    expect(await store.hasSeenOpId(_channelId, 'op-early-edit'), isTrue);

    pushes.add(create(_mid('m-late'), 'original', 9000));
    await _settle(store, _mid('m-late'), present: true);
    final row = await store.fetchMessage(_mid('m-late'));
    expect(row!.body, 'edited');
    expect(row.isEdited, isTrue);
    expect(row.lastEditMs, 9100);
    expect(await parked(), 0);
  });

  test('a delete that beats its create stores the message tombstoned',
      () async {
    final bodiesSeen = <String?>[];
    final sub = store
        .watchChannelMessages(_channelId)
        .listen((rows) => bodiesSeen.addAll(rows.map((m) => m.body)));
    addTearDown(sub.cancel);

    pushes.add(_makeEnvelope(
      opId: 'op-early-delete',
      senderUserId: _peerUserId,
      payload: _chatPayload(
        type: pb.ChatPayloadType.TYPE_MESSAGE_DELETE,
        messageId: _mid('m-gone'),
      ),
      serverTimestampMs: 9100,
    ));
    await _pumpQueue();
    pushes.add(create(_mid('m-gone'), 'never shown', 9000));
    await _settle(store, _mid('m-gone'), present: true);
    await _pumpQueue();

    final row = await store.fetchMessage(_mid('m-gone'));
    expect(row!.tombstoned, isTrue);
    expect(row.body, isNull);
    expect(bodiesSeen, isNot(contains('never shown')),
        reason: 'create and parked delete apply in one transaction');
  });

  test('a reaction that beats its create is applied when the create lands',
      () async {
    pushes.add(_makeEnvelope(
      opId: 'op-early-react',
      senderUserId: _thirdUserId,
      payload: _chatPayload(
        type: pb.ChatPayloadType.TYPE_REACTION_ADD,
        messageId: _mid('m-react'),
        emoji: 'thumbsup',
      ),
      serverTimestampMs: 9100,
    ));
    await _pumpQueue();
    pushes.add(create(_mid('m-react'), 'react to me', 9000));
    await _settle(store, _mid('m-react'), present: true);

    final reactions = await store.db.query('reactions',
        where: 'message_id = ?', whereArgs: [_mid('m-react')]);
    expect(reactions.map((r) => '${r['user_id']}:${r['emoji']}'),
        ['$_thirdUserId:thumbsup'],
        reason: 'anyone may react, so no authorship gate here');
  });

  test('an early edit from a non-author is still dropped once the author '
      'is known', () async {
    pushes.add(_makeEnvelope(
      opId: 'op-early-hijack',
      senderUserId: _thirdUserId,
      payload: _chatPayload(
        type: pb.ChatPayloadType.TYPE_MESSAGE_UPDATE,
        messageId: _mid('m-guarded'),
        body: 'hijacked',
      ),
      serverTimestampMs: 9100,
    ));
    pushes.add(_makeEnvelope(
      opId: 'op-early-hijack-delete',
      senderUserId: _thirdUserId,
      payload: _chatPayload(
        type: pb.ChatPayloadType.TYPE_MESSAGE_DELETE,
        messageId: _mid('m-guarded'),
      ),
      serverTimestampMs: 9200,
    ));
    await _pumpQueue();
    pushes.add(create(_mid('m-guarded'), 'original', 9000));
    await _settle(store, _mid('m-guarded'), present: true);

    final row = await store.fetchMessage(_mid('m-guarded'));
    expect(row!.body, 'original', reason: '§6a.3 authorship gate');
    expect(row.isEdited, isFalse);
    expect(row.tombstoned, isFalse);
    expect(await parked(), 0, reason: 'judged once, then discarded');
  });

  test('early ops replay in server-timestamp order, not arrival order',
      () async {
    // Arrives first, but stamped after the edit.
    pushes.add(_makeEnvelope(
      opId: 'op-second',
      senderUserId: _peerUserId,
      payload: _chatPayload(
        type: pb.ChatPayloadType.TYPE_MESSAGE_UPDATE,
        messageId: _mid('m-twice'),
        body: 'final',
      ),
      serverTimestampMs: 9300,
    ));
    pushes.add(_makeEnvelope(
      opId: 'op-first',
      senderUserId: _peerUserId,
      payload: _chatPayload(
        type: pb.ChatPayloadType.TYPE_MESSAGE_UPDATE,
        messageId: _mid('m-twice'),
        body: 'intermediate',
      ),
      serverTimestampMs: 9200,
    ));
    await _pumpQueue();
    pushes.add(create(_mid('m-twice'), 'original', 9000));
    await _settle(store, _mid('m-twice'), present: true);
    expect(await bodyOf(_mid('m-twice')), 'final');
  });

  test(
    'a receipt flips our messages up to its timestamp marker, even when '
    'the marker message is not held here',
    () async {
      Future<void> seed(String id, String author, int? serverTs) =>
          store.db.insert('messages', {
            'message_id': id,
            'channel_id': _channelId,
            'author_user_id': author,
            'client_timestamp_ms': serverTs ?? 999,
            'server_timestamp_ms': serverTs,
            'message_state':
                (serverTs == null ? MessageState.pending : MessageState.sent)
                    .wire,
            'state_updated_at': 1,
          });
      await seed('own-100', _selfUserId, 100);
      await seed('own-200', _selfUserId, 200);
      await seed('own-300', _selfUserId, 300);
      await seed('own-unacked', _selfUserId, null);
      await seed('peer-150', _peerUserId, 150);
      Future<MessageState> stateOf(String id) async =>
          (await store.fetchMessage(id))!.state;

      // The peer read up to a message stamped 250 that never reached us
      // (in a group: a third member's, or one still in transit).
      pushes.add(_makeEnvelope(
        opId: 'op-read',
        senderUserId: _peerUserId,
        payload: _chatPayload(
          type: pb.ChatPayloadType.TYPE_READ_RECEIPT,
          messageId: _mid('m-not-here'),
          markerServerTimestampMs: 250,
        ),
        serverTimestampMs: 400,
      ));
      await _pumpQueue();
      expect(await stateOf('own-100'), MessageState.read);
      expect(await stateOf('own-200'), MessageState.read);
      expect(await stateOf('own-300'), MessageState.sent,
          reason: 'stamped after the marker');
      expect(await stateOf('own-unacked'), MessageState.pending,
          reason: 'no stamp yet, so nobody can have read it');
      expect(await stateOf('peer-150'), MessageState.sent,
          reason: '§6a.3: a receipt only touches our own messages');

      pushes.add(_makeEnvelope(
        opId: 'op-delivered',
        senderUserId: _peerUserId,
        payload: _chatPayload(
          type: pb.ChatPayloadType.TYPE_DELIVERY_RECEIPT,
          messageId: _mid('m-not-here-either'),
          markerServerTimestampMs: 300,
        ),
        serverTimestampMs: 410,
      ));
      await _pumpQueue();
      expect(await stateOf('own-300'), MessageState.delivered);
      expect(await stateOf('own-100'), MessageState.read,
          reason: 'a late delivery receipt never undoes read');
    },
  );

  test(
    'in a group, a message turns delivered or read only once every member '
    'it went to has, and a member out of the group when it was sent is '
    'not waited for',
    () async {
      const group = 'c-grp-ticks';
      const fourth = '0a9a9a9a9';
      await store.insertChannel(
          channelId: group, kind: 'group', ownerUserId: _selfUserId,
          createdAt: 1);
      for (final u in [_selfUserId, _peerUserId, _thirdUserId, fourth]) {
        await store.insertChannelMember(
            channelId: group, userId: u, role: 'member', joinedAt: 1);
      }
      // The fourth member was out between 160 and 180.
      await store.removeChannelMember(
          channelId: group, userId: fourth, removedAtMs: 160);
      await store.upsertChannelMember(
          channelId: group, userId: fourth, role: '', joinedAt: 180);
      for (final ts in [100, 170, 200]) {
        await store.db.insert('messages', {
          'message_id': 'own-$ts',
          'channel_id': group,
          'author_user_id': _selfUserId,
          'client_timestamp_ms': ts,
          'server_timestamp_ms': ts,
          'message_state': MessageState.sent.wire,
          'state_updated_at': 1,
        });
      }
      var n = 0;
      Future<void> receipt(String from, pb.ChatPayloadType type) async {
        n++;
        pushes.add(_makeEnvelope(
          channelId: group,
          opId: 'op-r$n',
          senderUserId: from,
          payload: _chatPayload(
              type: type, messageId: _mid('m-x'), markerServerTimestampMs: 250),
          serverTimestampMs: 400 + n,
        ));
        await _pumpQueue();
      }

      Future<List<MessageState>> states() async => [
            for (final ts in [100, 170, 200])
              (await store.fetchMessage('own-$ts'))!.state,
          ];

      await receipt(_peerUserId, pb.ChatPayloadType.TYPE_READ_RECEIPT);
      expect(await states(), List.filled(3, MessageState.sent),
          reason: 'the third member has not got them');

      await receipt(_thirdUserId, pb.ChatPayloadType.TYPE_DELIVERY_RECEIPT);
      expect(await states(), [
        MessageState.delivered,
        MessageState.delivered,
        MessageState.sent, // the fourth member was back by 200
      ]);

      await receipt(_thirdUserId, pb.ChatPayloadType.TYPE_READ_RECEIPT);
      expect(await states(),
          [MessageState.read, MessageState.read, MessageState.sent]);

      await receipt(fourth, pb.ChatPayloadType.TYPE_READ_RECEIPT);
      expect(await states(), List.filled(3, MessageState.read));
    },
  );

  // --- ServerEventPayload (§10.2) -----------------------------------------

  test(
    'TYPE_CHANNEL_CREATED inserts channel + members, marks creator as owner',
    () async {
      const newChannel = 'c-grp-1';
      pushes.add(_makeEnvelope(
        channelId: newChannel,
        opId: 'op-cc-1',
        senderUserId: _peerUserId,
        payload: _serverEventChannelCreated(
          channelId: newChannel,
          kind: 'group',
          name: 'Trip',
          members: [_peerUserId, _selfUserId, _thirdUserId],
          creator: _peerUserId,
          createdAtMs: 1000,
        ),
        serverTimestampMs: 1000,
      ));
      await _settleChannel(store, newChannel, present: true);
      // The channel row lands before the member rows do, so "channel
      // exists" is not "apply finished" — wait for the apply itself.
      await receiver.drainPending();

      final chans = await store.db.query(
        'channels',
        where: 'channel_id = ?',
        whereArgs: [newChannel],
      );
      expect(chans.single['kind'], 'group');
      expect(chans.single['name'], 'Trip');
      expect(chans.single['owner_user_id'], _peerUserId);
      expect(chans.single['tombstoned'], 0);

      final members = await store.db.query(
        'channel_members',
        where: 'channel_id = ?',
        whereArgs: [newChannel],
        orderBy: 'user_id',
      );
      expect(members.length, 3);
      final byUser = {for (final m in members) m['user_id']: m};
      expect(byUser[_peerUserId]!['role'], 'owner');
      expect(byUser[_selfUserId]!['role'], 'member');
      expect(byUser[_thirdUserId]!['role'], 'member');
      for (final m in members) {
        expect(m['removed_at'], isNull);
        expect(m['joined_at'], 1000);
      }

      final seen = await store.db.rawQuery(
        'SELECT COUNT(*) c FROM op_id_seen '
        'WHERE channel_id = ? AND op_id = ?',
        [newChannel, 'op-cc-1'],
      );
      expect(seen.single['c'], 1);
    },
  );

  test('TYPE_CHANNEL_CREATED is idempotent — duplicate op_id is deduped',
      () async {
    const newChannel = 'c-grp-dup';
    final env = _makeEnvelope(
      channelId: newChannel,
      opId: 'op-cc-dup',
      senderUserId: _peerUserId,
      payload: _serverEventChannelCreated(
        channelId: newChannel,
        kind: 'group',
        name: 'Once',
        members: [_peerUserId, _selfUserId],
        creator: _peerUserId,
        createdAtMs: 1500,
      ),
      serverTimestampMs: 1500,
    );
    pushes.add(env);
    await _settleChannel(store, newChannel, present: true);

    pushes.add(env);
    await _pumpQueue();

    final chans = await store.db.rawQuery(
      'SELECT COUNT(*) c FROM channels WHERE channel_id = ?',
      [newChannel],
    );
    expect(chans.single['c'], 1);
    final members = await store.db.rawQuery(
      'SELECT COUNT(*) c FROM channel_members WHERE channel_id = ?',
      [newChannel],
    );
    expect(members.single['c'], 2);
    final seen = await store.db.rawQuery(
      'SELECT COUNT(*) c FROM op_id_seen '
      'WHERE channel_id = ? AND op_id = ?',
      [newChannel, 'op-cc-dup'],
    );
    expect(seen.single['c'], 1);
  });

  test(
    'TYPE_CHANNEL_CREATED for already-existing channel skips insert '
    'but records op_id_seen',
    () async {
      const newChannel = 'c-grp-pre';
      // Pre-insert the channel as if the local optimistic creator path had
      // already materialized it. The fanout echo must not duplicate rows.
      await store.insertChannel(
        channelId: newChannel,
        kind: 'group',
        ownerUserId: _selfUserId,
        createdAt: 100,
        name: 'Pre',
      );
      await store.insertChannelMember(
        channelId: newChannel,
        userId: _selfUserId,
        role: 'owner',
        joinedAt: 100,
      );

      pushes.add(_makeEnvelope(
        channelId: newChannel,
        opId: 'op-cc-echo',
        senderUserId: _selfUserId,
        payload: _serverEventChannelCreated(
          channelId: newChannel,
          kind: 'group',
          name: 'Pre',
          members: [_selfUserId, _peerUserId],
          creator: _selfUserId,
          createdAtMs: 100,
        ),
        serverTimestampMs: 100,
      ));
      await _settleOpSeen(store, newChannel, 'op-cc-echo');

      final chans = await store.db.rawQuery(
        'SELECT COUNT(*) c FROM channels WHERE channel_id = ?',
        [newChannel],
      );
      expect(chans.single['c'], 1);
      // Members were NOT touched — only the local user is present, not
      // the peer from the echo's roster.
      final members = await store.db.query(
        'channel_members',
        where: 'channel_id = ?',
        whereArgs: [newChannel],
      );
      expect(members.length, 1);
      expect(members.single['user_id'], _selfUserId);
    },
  );

  test(
    'TYPE_CHANNEL_MEMBER_ADDED appends rows; '
    'INSERT OR IGNORE makes re-add a no-op',
    () async {
      // Existing group with self as a member.
      const grp = 'c-grp-add';
      await store.insertChannel(
        channelId: grp,
        kind: 'group',
        ownerUserId: _selfUserId,
        createdAt: 200,
      );
      await store.insertChannelMember(
        channelId: grp,
        userId: _selfUserId,
        role: 'owner',
        joinedAt: 200,
      );

      pushes.add(_makeEnvelope(
        channelId: grp,
        opId: 'op-add-1',
        senderUserId: _selfUserId,
        payload: _serverEventMemberAdded(
          channelId: grp,
          members: [_peerUserId, _selfUserId],
          addedAtMs: 250,
        ),
        serverTimestampMs: 250,
      ));
      await _settleMember(store, grp, _peerUserId, present: true);

      // INSERT OR IGNORE on the already-present self row leaves
      // joined_at=200 (the original), not 250.
      final selfRow = await store.db.query(
        'channel_members',
        where: 'channel_id = ? AND user_id = ?',
        whereArgs: [grp, _selfUserId],
      );
      expect(selfRow.single['role'], 'owner');
      expect(selfRow.single['joined_at'], 200);

      final peerRow = await store.db.query(
        'channel_members',
        where: 'channel_id = ? AND user_id = ?',
        whereArgs: [grp, _peerUserId],
      );
      expect(peerRow.single['role'], 'member');
      expect(peerRow.single['joined_at'], 250);
    },
  );

  test(
    'decision 80: a re-announced member UPSERTS the role',
    () async {
      const grp = 'c-grp-role';
      await store.insertChannel(
        channelId: grp,
        kind: 'group',
        ownerUserId: _selfUserId,
        createdAt: 200,
      );
      await store.insertChannelMember(
        channelId: grp,
        userId: _selfUserId,
        role: 'owner',
        joinedAt: 200,
      );
      await store.insertChannelMember(
        channelId: grp,
        userId: _peerUserId,
        role: 'member',
        joinedAt: 210,
      );

      pushes.add(_makeEnvelope(
        channelId: grp,
        opId: 'op-role-1',
        senderUserId: _selfUserId,
        payload: _serverEventMemberAdded(
          channelId: grp,
          members: [_peerUserId],
          addedAtMs: 300,
          role: 'admin',
        ),
        serverTimestampMs: 300,
      ));
      await _settleMemberRole(store, grp, _peerUserId, 'admin');

      final peer = await store.db.query(
        'channel_members',
        where: 'channel_id = ? AND user_id = ?',
        whereArgs: [grp, _peerUserId],
      );
      expect(peer.single['role'], 'admin');
      expect(
        peer.single['joined_at'],
        210,
        reason: 'a re-announce is not a re-join — the clock does not reset.',
      );
    },
  );

  test(
    'decision 80: a role="owner" announce moves owner_user_id and demotes '
    'the outgoing owner',
    () async {
      const grp = 'c-grp-succession';
      await store.insertChannel(
        channelId: grp,
        kind: 'group',
        ownerUserId: _peerUserId,
        createdAt: 200,
      );
      await store.insertChannelMember(
        channelId: grp,
        userId: _peerUserId,
        role: 'owner',
        joinedAt: 200,
      );
      await store.insertChannelMember(
        channelId: grp,
        userId: _selfUserId,
        role: 'member',
        joinedAt: 210,
      );

      pushes.add(_makeEnvelope(
        channelId: grp,
        opId: 'op-succession-1',
        senderUserId: _peerUserId,
        payload: _serverEventMemberAdded(
          channelId: grp,
          members: [_selfUserId],
          addedAtMs: 400,
          role: 'owner',
        ),
        serverTimestampMs: 400,
      ));
      await _settleMemberRole(store, grp, _selfUserId, 'owner');

      final channel = await store.db.query(
        'channels',
        where: 'channel_id = ?',
        whereArgs: [grp],
      );
      expect(
        channel.single['owner_user_id'],
        _selfUserId,
        reason: 'decision 80: the promoted user owns the channel row too.',
      );
      final old = await store.db.query(
        'channel_members',
        where: 'channel_id = ? AND user_id = ?',
        whereArgs: [grp, _peerUserId],
      );
      expect(
        old.single['role'],
        'member',
        reason: 'exactly one owner — the previous one falls back.',
      );
    },
  );

  test(
    'decision 80: an announce with no role leaves an existing role alone',
    () async {
      const grp = 'c-grp-roleless';
      await store.insertChannel(
        channelId: grp,
        kind: 'group',
        ownerUserId: _selfUserId,
        createdAt: 200,
      );
      await store.insertChannelMember(
        channelId: grp,
        userId: _peerUserId,
        role: 'admin',
        joinedAt: 210,
      );

      pushes.add(_makeEnvelope(
        channelId: grp,
        opId: 'op-roleless-1',
        senderUserId: _selfUserId,
        payload: _serverEventMemberAdded(
          channelId: grp,
          members: [_peerUserId, _thirdUserId],
          addedAtMs: 300,
        ),
        serverTimestampMs: 300,
      ));
      await _settleMember(store, grp, _thirdUserId, present: true);

      final rows = await store.db.query(
        'channel_members',
        where: 'channel_id = ?',
        whereArgs: [grp],
      );
      expect(
        {for (final r in rows) r['user_id']: r['role']},
        {_peerUserId: 'admin', _thirdUserId: 'member'},
      );
    },
  );

  test(
    'TYPE_CHANNEL_MEMBER_ADDED for unknown channel is silently dropped '
    '(op_id_seen still recorded)',
    () async {
      const ghost = _channelId; // op_id_seen needs a real channel for FK;
      // simulate "unknown channel" by targeting an envelope at the existing
      // _channelId but referencing a different channel inside the payload.
      pushes.add(_makeEnvelope(
        channelId: ghost,
        opId: 'op-add-ghost',
        senderUserId: _peerUserId,
        payload: _serverEventMemberAdded(
          channelId: 'c-does-not-exist',
          members: [_peerUserId],
          addedAtMs: 300,
        ),
        serverTimestampMs: 300,
      ));
      await _settleOpSeen(store, ghost, 'op-add-ghost');

      // No member rows for the bogus channel.
      final mem = await store.db.rawQuery(
        'SELECT COUNT(*) c FROM channel_members WHERE channel_id = ?',
        ['c-does-not-exist'],
      );
      expect(mem.single['c'], 0);
    },
  );

  test(
    'TYPE_CHANNEL_MEMBER_REMOVED soft-deletes the membership; '
    'channel remains for other members',
    () async {
      const grp = 'c-grp-rm';
      await store.insertChannel(
        channelId: grp,
        kind: 'group',
        ownerUserId: _selfUserId,
        createdAt: 400,
      );
      await store.insertChannelMember(
        channelId: grp,
        userId: _selfUserId,
        role: 'owner',
        joinedAt: 400,
      );
      await store.insertChannelMember(
        channelId: grp,
        userId: _peerUserId,
        role: 'member',
        joinedAt: 400,
      );

      pushes.add(_makeEnvelope(
        channelId: grp,
        opId: 'op-rm-1',
        senderUserId: _selfUserId,
        payload: _serverEventMemberRemoved(
          channelId: grp,
          member: _peerUserId,
          removedAtMs: 450,
        ),
        serverTimestampMs: 450,
      ));
      await _settleOpSeen(store, grp, 'op-rm-1');

      final peerRow = await store.db.query(
        'channel_members',
        where: 'channel_id = ? AND user_id = ?',
        whereArgs: [grp, _peerUserId],
      );
      expect(peerRow.single['removed_at'], 450);

      final chan = await store.db.query(
        'channels',
        where: 'channel_id = ?',
        whereArgs: [grp],
      );
      expect(chan.single['tombstoned'], 0,
          reason: 'channel must remain for the other members');
    },
  );

  test(
    'TYPE_CHANNEL_MEMBER_REMOVED of localUserId keeps the chat, read '
    'only, with a "removed you" line',
    () async {
      const grp = 'c-grp-self-rm';
      await store.insertChannel(
        channelId: grp,
        kind: 'group',
        ownerUserId: _peerUserId,
        createdAt: 500,
      );
      await store.insertChannelMember(
        channelId: grp,
        userId: _selfUserId,
        role: 'member',
        joinedAt: 500,
      );
      await store.insertChannelMember(
        channelId: grp,
        userId: _peerUserId,
        role: 'owner',
        joinedAt: 500,
      );

      pushes.add(_makeEnvelope(
        channelId: grp,
        opId: 'op-rm-self',
        senderUserId: _peerUserId,
        payload: _serverEventMemberRemoved(
          channelId: grp,
          member: _selfUserId,
          removedAtMs: 550,
        ),
        serverTimestampMs: 550,
      ));
      await _settleOpSeen(store, grp, 'op-rm-self');

      final chan = await store.db.query(
        'channels',
        where: 'channel_id = ?',
        whereArgs: [grp],
      );
      // WhatsApp keeps the history of a group you were removed from.
      expect(chan.single['tombstoned'], 0);
      final selfRow = await store.db.query(
        'channel_members',
        where: 'channel_id = ? AND user_id = ?',
        whereArgs: [grp, _selfUserId],
      );
      expect(selfRow.single['removed_at'], 550);
      final events = await _groupEvents(store, grp);
      expect(events.single.kind, GroupEventKind.removed);
      expect(events.single.users, [_selfUserId]);
    },
  );

  // --- group event lines --------------------------------------------------

  test('ChannelCreated writes "created" and "added you", never unread',
      () async {
    const grp = 'c-grp-lines';
    pushes.add(_makeEnvelope(
      channelId: grp,
      opId: 'op-cc-lines',
      senderUserId: _peerUserId,
      payload: _serverEventChannelCreated(
        channelId: grp,
        kind: 'group',
        name: 'Trip',
        members: [_peerUserId, _selfUserId],
        creator: _peerUserId,
        createdAtMs: 600,
      ),
      serverTimestampMs: 600,
    ));
    await _settleOpSeen(store, grp, 'op-cc-lines');

    final events = await _groupEvents(store, grp);
    expect([for (final e in events) e.kind],
        [GroupEventKind.created, GroupEventKind.added]);
    expect(events.first.text, 'Trip');
    expect(events.last.users, [_selfUserId]);
    // The chat shows up with the line as its preview, and nothing unread.
    final entry = (await store.fetchChannelList())
        .singleWhere((e) => e.channelId == grp);
    expect(entry.lastMessageContentType, kGroupEventType);
    expect(entry.unreadCount, 0);
    // Not a message anyone can be sent a read receipt for.
    expect(
      await store.latestPeerMessage(channelId: grp, localUserId: _selfUserId),
      isNull,
    );
  });

  test('MemberAdded writes "added" for new members only, not a role change',
      () async {
    const grp = 'c-grp-add';
    await store.insertChannel(
        channelId: grp, kind: 'group', ownerUserId: _peerUserId, createdAt: 1);
    for (final (id, role) in [(_peerUserId, 'owner'), (_selfUserId, 'member')]) {
      await store.insertChannelMember(
          channelId: grp, userId: id, role: role, joinedAt: 1);
    }
    pushes.add(_makeEnvelope(
      channelId: grp,
      opId: 'op-add-third',
      senderUserId: _peerUserId,
      payload: _serverEventMemberAdded(
          channelId: grp, members: [_thirdUserId], addedAtMs: 700),
      serverTimestampMs: 700,
    ));
    pushes.add(_makeEnvelope(
      channelId: grp,
      opId: 'op-promote-self',
      senderUserId: _peerUserId,
      payload: _serverEventMemberAdded(
          channelId: grp, members: [_selfUserId], addedAtMs: 710, role: 'admin'),
      serverTimestampMs: 710,
    ));
    await _settleOpSeen(store, grp, 'op-promote-self');

    final events = await _groupEvents(store, grp);
    expect(events.single.kind, GroupEventKind.added);
    expect(events.single.users, [_thirdUserId]);
  });

  test('a member removing themselves reads "left"; a rename reads "renamed"',
      () async {
    const grp = 'c-grp-left';
    await store.insertChannel(
        channelId: grp, kind: 'group', ownerUserId: _selfUserId, createdAt: 1);
    for (final id in [_selfUserId, _peerUserId]) {
      await store.insertChannelMember(
          channelId: grp, userId: id, role: 'member', joinedAt: 1);
    }
    pushes.add(_makeEnvelope(
      channelId: grp,
      opId: 'op-rename',
      senderUserId: _peerUserId,
      payload: _withDistinguisher(pb.ServerEventPayload(
        version: 1,
        type: pb.ServerEventType.CHANNEL_EDITED,
        channelEdited: pb.ChannelEdited(
            channelId: grp, name: 'New name', editedAtMs: fixnum.Int64(800)),
      ).writeToBuffer()),
      serverTimestampMs: 800,
    ));
    pushes.add(_makeEnvelope(
      channelId: grp,
      opId: 'op-left',
      senderUserId: _peerUserId,
      payload: _serverEventMemberRemoved(
          channelId: grp, member: _peerUserId, removedAtMs: 810),
      serverTimestampMs: 810,
    ));
    await _settleOpSeen(store, grp, 'op-left');

    final events = await _groupEvents(store, grp);
    expect([for (final e in events) e.kind],
        [GroupEventKind.renamed, GroupEventKind.left]);
    expect(events.first.text, 'New name');
    expect((await store.fetchChannel(grp))!.name, 'New name');
  });

  test('a group we left, kept read only, is ours again when the server '
      'lists us (an accepted invite)', () async {
    const grp = 'c-grp-rejoin';
    await store.insertChannel(
        channelId: grp, kind: 'group', ownerUserId: _peerUserId, createdAt: 1);
    await store.insertChannelMember(
        channelId: grp, userId: _peerUserId, role: 'owner', joinedAt: 1);
    await store.insertChannelMember(
        channelId: grp, userId: _selfUserId, role: 'member', joinedAt: 1);
    await store.removeChannelMember(
        channelId: grp, userId: _selfUserId, removedAtMs: 5);
    GroupRoster roster(String name) => (
          name: name,
          avatarUrl: null,
          roles: {_thirdUserId: 'owner', _selfUserId: 'member'},
          createdAt: 1,
        );

    await receiver.adoptGroups({grp: roster('Renamed while away')});
    final members = await store.fetchChannelMembers(grp);
    expect({for (final m in members) m.userId: m.role},
        {_thirdUserId: 'owner', _selfUserId: 'member'},
        reason: 'the server roster: the peer left while we were out');
    expect((await store.fetchChannel(grp))!.name, 'Renamed while away');

    // still a member: a listing changes nothing
    await receiver.adoptGroups({grp: roster('Ignored')});
    expect((await store.fetchChannel(grp))!.name, 'Renamed while away');

    // left again, the leave still queued: a listing from before it
    // does not put us back
    await store.removeChannelMember(
        channelId: grp, userId: _selfUserId, removedAtMs: 6);
    await store.enqueueOutboundOp(OutboundOpRow(
      opId: 'op-leave',
      transport: OpTransport.rest,
      kind: OpKind.removeMember,
      restMethod: 'DELETE',
      restPath: '/v3.0/channels/$grp/members/$_selfUserId',
      resourceId: grp,
      payload: const [],
      status: OpStatus.pending,
      attempts: 0,
      nextRetryAt: 0,
      dispatchedAt: null,
      lastError: null,
      acknowledgedAt: null,
      createdAt: 0,
      targetMessageId: null,
      targetChannelId: grp,
    ));
    await receiver.adoptGroups({grp: roster('Stale')});
    expect((await store.fetchChannelMembers(grp)).map((m) => m.userId),
        isNot(contains(_selfUserId)));
  });

  test(
    'added to a group this device has never seen: fetched with its roles, '
    'and its messages apply',
    () async {
      final asked = <String>[];
      final localPushes = StreamController<InboundEnvelope>.broadcast();
      final withResolver = InboundReceiver(
        store: store,
        pushes: localPushes.stream,
        localUserId: _selfUserId,
        clock: clock,
        resolveGroup: (channelId) async {
          asked.add(channelId);
          return (
            name: 'Late joiners',
            avatarUrl: null,
            roles: {
              _peerUserId: 'owner',
              _thirdUserId: 'admin',
              _selfUserId: 'member',
            },
            createdAt: 100,
          );
        },
      );
      await withResolver.start();
      addTearDown(withResolver.stop);
      addTearDown(localPushes.close);

      const grp = 'c-grp-unknown';
      localPushes.add(_makeEnvelope(
        channelId: grp,
        opId: 'op-added-late',
        senderUserId: _thirdUserId,
        payload: _serverEventMemberAdded(
            channelId: grp, members: [_selfUserId], addedAtMs: 900),
        serverTimestampMs: 900,
      ));
      localPushes.add(_makeEnvelope(
        channelId: grp,
        opId: 'op-first-msg',
        senderUserId: _peerUserId,
        payload: _chatPayload(
          type: pb.ChatPayloadType.TYPE_MESSAGE_CREATE,
          messageId: _mid('m-late-1'),
          body: 'welcome',
        ),
        serverTimestampMs: 910,
      ));
      await _settleOpSeen(store, grp, 'op-first-msg');

      expect(asked, [grp]);
      final channel = await store.fetchChannel(grp);
      expect(channel!.name, 'Late joiners');
      final roles = {
        for (final m in await store.fetchChannelMembers(grp)) m.userId: m.role,
      };
      expect(roles, {
        _peerUserId: 'owner',
        _thirdUserId: 'admin',
        _selfUserId: 'member',
      });
      final events = await _groupEvents(store, grp);
      expect(events.single.kind, GroupEventKind.added);
      expect((await store.fetchMessage(_mid('m-late-1')))!.body, 'welcome');
    },
  );

  // --- §10.6: handled frames and the pull pointer -------------------------

  test(
    'handled names every envelope dealt with — stored, already seen, '
    'dropped on purpose — and each moves the pointer to its stamp; an '
    'ephemeral one and an older stamp do not',
    () async {
      // A pull caught up to 6000: single frames move the pointer now.
      await receiver.advanceSyncPointer(6000,
          release: receiver.holdSyncPointer());
      final handled = <String>[];
      receiver.handled.listen(handled.add);
      final create = _makeEnvelope(
        opId: 'op-h-stored',
        senderUserId: _peerUserId,
        payload: _chatPayload(
          type: pb.ChatPayloadType.TYPE_MESSAGE_CREATE,
          messageId: _mid('m-h'),
          body: 'hi',
        ),
        serverTimestampMs: 7000,
      );
      pushes
        ..add(create)
        ..add(create) // already seen
        ..add(_makeEnvelope(
          opId: 'op-h-malformed',
          senderUserId: _peerUserId,
          payload: const [0xff, 0xff, 0xff],
          serverTimestampMs: 7001,
        ))
        ..add(_makeEnvelope(
          // A DM id that does not derive from us and the sender: the
          // recipient gate drops it.
          channelId: dmChannelId(_peerUserId, _thirdUserId),
          opId: 'op-h-gate',
          senderUserId: _peerUserId,
          payload: _chatPayload(
            type: pb.ChatPayloadType.TYPE_MESSAGE_CREATE,
            messageId: _mid('m-h-gate'),
            body: 'not ours',
          ),
          serverTimestampMs: 7002,
        ))
        ..add(_makeEnvelope(
          // A group this device has no row for and no resolver to fetch.
          channelId: 'c-h-no-group',
          opId: 'op-h-no-group',
          senderUserId: _peerUserId,
          payload: _chatPayload(
            type: pb.ChatPayloadType.TYPE_MESSAGE_CREATE,
            messageId: _mid('m-h-no-group'),
            body: 'nowhere to go',
          ),
          serverTimestampMs: 7003,
        ))
        ..add(InboundEnvelope(
          opId: 'op-h-typing',
          channelId: _channelId,
          senderUserId: _peerUserId,
          payload: pb.ChatPayload(
            version: 1,
            type: pb.ChatPayloadType.TYPE_TYPING,
            isTyping: true,
          ).writeToBuffer(),
          ephemeral: true,
        ))
        ..add(_makeEnvelope(
          opId: 'op-h-older',
          senderUserId: _peerUserId,
          payload: _chatPayload(
            type: pb.ChatPayloadType.TYPE_MESSAGE_CREATE,
            messageId: _mid('m-h-older'),
            body: 'late',
          ),
          serverTimestampMs: 6999,
        ));
      await receiver.drainPending();

      expect(handled, [
        'op-h-stored',
        'op-h-stored',
        'op-h-malformed',
        'op-h-gate',
        'op-h-no-group',
        'op-h-older',
      ]);
      expect((await store.fetchMessage(_mid('m-h')))!.body, 'hi');
      expect(receiver.syncPointer, 7003, reason: 'never backwards');
      expect(await store.syncPointer(), 7003);
    },
  );

  test(
    'an apply that throws is not handled and holds the pointer before it '
    'for the rest of the run; a pull that gets through releases it',
    () async {
      var offline = true;
      final localPushes = StreamController<InboundEnvelope>.broadcast();
      final withResolver = InboundReceiver(
        store: store,
        pushes: localPushes.stream,
        localUserId: _selfUserId,
        clock: clock,
        resolveGroup: (channelId) async {
          if (offline) throw StateError('offline');
          return (
            name: 'Fetched later',
            avatarUrl: null,
            roles: {_peerUserId: 'owner', _selfUserId: 'member'},
            createdAt: 100,
          );
        },
      );
      await withResolver.start();
      addTearDown(withResolver.stop);
      addTearDown(localPushes.close);
      await withResolver.advanceSyncPointer(900,
          release: withResolver.holdSyncPointer());
      final handled = <String>[];
      withResolver.handled.listen(handled.add);

      final needsGroup = _makeEnvelope(
        channelId: 'c-grp-offline',
        opId: 'op-needs-group',
        senderUserId: _peerUserId,
        payload: _chatPayload(
          type: pb.ChatPayloadType.TYPE_MESSAGE_CREATE,
          messageId: _mid('m-needs-group'),
          body: 'later',
        ),
        serverTimestampMs: 950,
      );
      final after = _makeEnvelope(
        opId: 'op-after-failure',
        senderUserId: _peerUserId,
        payload: _chatPayload(
          type: pb.ChatPayloadType.TYPE_MESSAGE_CREATE,
          messageId: _mid('m-after-failure'),
          body: 'fine',
        ),
        serverTimestampMs: 960,
      );
      localPushes
        ..add(needsGroup)
        ..add(after);
      await withResolver.drainPending();
      expect(handled, ['op-after-failure']);
      expect(await store.fetchMessage(_mid('m-needs-group')), isNull);
      expect(await store.hasSeenOpId('c-grp-offline', 'op-needs-group'),
          isFalse);
      expect(withResolver.syncPointer, 900,
          reason: 'a frame after the failure must not carry the pointer '
              'past it');

      // The next pull: from 900, it brings both back.
      final token = withResolver.holdSyncPointer();
      offline = false;
      localPushes
        ..add(needsGroup)
        ..add(after);
      await withResolver.drainPending();
      await withResolver.advanceSyncPointer(960, release: token);
      expect((await store.fetchMessage(_mid('m-needs-group')))!.body, 'later');
      expect(withResolver.syncPointer, 960);

      // Caught up again: a live frame moves it on its own.
      localPushes.add(_makeEnvelope(
        opId: 'op-live',
        senderUserId: _peerUserId,
        payload: _chatPayload(
          type: pb.ChatPayloadType.TYPE_MESSAGE_CREATE,
          messageId: _mid('m-live'),
          body: 'live',
        ),
        serverTimestampMs: 970,
      ));
      await withResolver.drainPending();
      expect(withResolver.syncPointer, 970);
      expect(await store.syncPointer(), 970);
    },
  );

  test('a fresh receiver starts from the pointer in the account database, '
      'and holds it until a pull has caught up', () async {
    await store.setSyncPointer(77);
    final localPushes = StreamController<InboundEnvelope>.broadcast();
    final fresh = InboundReceiver(
      store: store,
      pushes: localPushes.stream,
      localUserId: _selfUserId,
      clock: clock,
    );
    await fresh.start();
    addTearDown(fresh.stop);
    addTearDown(localPushes.close);
    expect(fresh.syncPointer, 77);

    localPushes.add(_makeEnvelope(
      opId: 'op-before-pull',
      senderUserId: _peerUserId,
      payload: _chatPayload(
        type: pb.ChatPayloadType.TYPE_MESSAGE_CREATE,
        messageId: _mid('m-before-pull'),
        body: 'early',
      ),
      serverTimestampMs: 990,
    ));
    await fresh.drainPending();
    expect((await store.fetchMessage(_mid('m-before-pull')))!.body, 'early');
    expect(fresh.syncPointer, 77,
        reason: 'what lies between 77 and 990 is unknown until a pull');
  });

  // --- decision 79: unknown-peer profile backfill -------------------------

  test(
    'ChannelCreated for an unknown peer upserts a contact row via '
    'resolveProfile',
    () async {
      final resolveCalls = <String>[];
      final localPushes = StreamController<InboundEnvelope>.broadcast();
      final withResolver = InboundReceiver(
        store: store,
        pushes: localPushes.stream,
        localUserId: _selfUserId,
        clock: clock,
        resolveProfile: (userId) async {
          resolveCalls.add(userId);
          return const ContactProfile(username: 'strangerhandle');
        },
      );
      await withResolver.start();
      addTearDown(withResolver.stop);
      addTearDown(localPushes.close);

      const dmChannel = 'c-dm-stranger';
      const strangerId = '0a111aaa1';
      localPushes.add(_makeEnvelope(
        channelId: dmChannel,
        opId: 'op-dm-cc-1',
        senderUserId: strangerId,
        payload: _serverEventChannelCreated(
          channelId: dmChannel,
          kind: 'one_to_one',
          name: '',
          members: [strangerId, _selfUserId],
          creator: strangerId,
          createdAtMs: 2000,
        ),
        serverTimestampMs: 2000,
      ));

      await _settleContactUsername(store, strangerId, 'strangerhandle');
      expect(resolveCalls, [strangerId]);
    },
  );

  test(
    'resolveProfile failure leaves no contact row and does not throw',
    () async {
      final localPushes = StreamController<InboundEnvelope>.broadcast();
      final withResolver = InboundReceiver(
        store: store,
        pushes: localPushes.stream,
        localUserId: _selfUserId,
        clock: clock,
        resolveProfile: (userId) async => throw StateError('network down'),
      );
      await withResolver.start();
      addTearDown(withResolver.stop);
      addTearDown(localPushes.close);

      const dmChannel = 'c-dm-fail';
      const strangerId = '0a222bbb2';
      localPushes.add(_makeEnvelope(
        channelId: dmChannel,
        opId: 'op-dm-cc-fail',
        senderUserId: strangerId,
        payload: _serverEventChannelCreated(
          channelId: dmChannel,
          kind: 'one_to_one',
          name: '',
          members: [strangerId, _selfUserId],
          creator: strangerId,
          createdAtMs: 2100,
        ),
        serverTimestampMs: 2100,
      ));

      await _settleChannel(store, dmChannel, present: true);
      await withResolver.drainPending();
      await _pumpQueue();

      final rows = await store.db.query(
        'contacts',
        where: 'user_id = ?',
        whereArgs: [strangerId],
      );
      expect(rows, isEmpty);

      // The chain must still be alive after a failed fetch — a follow-up
      // event on the same channel still applies.
      localPushes.add(_makeEnvelope(
        channelId: dmChannel,
        opId: 'op-dm-msg-after-fail',
        senderUserId: strangerId,
        payload: _chatPayload(
          type: pb.ChatPayloadType.TYPE_MESSAGE_CREATE,
          messageId: _mid('m-after-fail'),
          body: 'still alive',
        ),
        serverTimestampMs: 2200,
      ));
      await _settle(store, _mid('m-after-fail'), present: true);
    },
  );

  test(
    'the same unknown user_id across two events is fetched only once '
    'while a fetch is in flight',
    () async {
      var callCount = 0;
      final gate = Completer<void>();
      final localPushes = StreamController<InboundEnvelope>.broadcast();
      final withResolver = InboundReceiver(
        store: store,
        pushes: localPushes.stream,
        localUserId: _selfUserId,
        clock: clock,
        resolveProfile: (userId) async {
          callCount++;
          await gate.future;
          return const ContactProfile(username: 'onlyonce');
        },
      );
      await withResolver.start();
      addTearDown(withResolver.stop);
      addTearDown(localPushes.close);

      const chanA = 'c-dup-a';
      const chanB = 'c-dup-b';
      const strangerId = '0a333ccc3';
      localPushes.add(_makeEnvelope(
        channelId: chanA,
        opId: 'op-dup-cc-a',
        senderUserId: strangerId,
        payload: _serverEventChannelCreated(
          channelId: chanA,
          kind: 'one_to_one',
          name: '',
          members: [strangerId, _selfUserId],
          creator: strangerId,
          createdAtMs: 2300,
        ),
        serverTimestampMs: 2300,
      ));
      localPushes.add(_makeEnvelope(
        channelId: chanB,
        opId: 'op-dup-cc-b',
        senderUserId: strangerId,
        payload: _serverEventChannelCreated(
          channelId: chanB,
          kind: 'one_to_one',
          name: '',
          members: [strangerId, _selfUserId],
          creator: strangerId,
          createdAtMs: 2300,
        ),
        serverTimestampMs: 2300,
      ));

      await _settleChannel(store, chanA, present: true);
      await _settleChannel(store, chanB, present: true);
      await withResolver.drainPending();
      await _pumpQueue();

      expect(callCount, 1);
      gate.complete();
      await _settleContactUsername(store, strangerId, 'onlyonce');
    },
  );
}

// --- helpers ---------------------------------------------------------------

/// Poll the store for [messageId]'s presence/absence, with a bounded wait.
/// Pushes are applied asynchronously via the broadcast stream, so tests
/// need to yield before asserting.
Future<void> _settle(
  ChatStore store,
  String messageId, {
  required bool present,
}) async {
  for (var i = 0; i < 50; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
    final row = await store.fetchMessage(messageId);
    if ((row != null) == present) return;
  }
  fail(
    'message $messageId '
    '${present ? 'did not appear' : 'did not disappear'} within timeout',
  );
}

/// Drain a handful of microtasks so the receiver's async apply runs
/// even when we don't have a specific row to poll on.
Future<void> _pumpQueue() async {
  for (var i = 0; i < 10; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

InboundEnvelope _makeEnvelope({
  required String opId,
  required String senderUserId,
  required List<int> payload,
  required int serverTimestampMs,
  String channelId = _channelId,
}) =>
    InboundEnvelope(
      opId: opId,
      channelId: channelId,
      payload: payload,
      senderUserId: senderUserId,
      serverTimestampMs: serverTimestampMs,
    );

/// A test's message label as the UUID its ChatPayload carries (decision
/// 218: message ids travel as 16 bytes); a UUID stays as it is.
String _mid(String label) {
  if (label.length == 36) return label;
  final b = Uint8List(16);
  for (var i = 0; i < label.length; i++) {
    b[i % 16] = (b[i % 16] * 31 + label.codeUnitAt(i)) & 0xff;
  }
  return uuidText(b);
}

/// Build a ServerEventPayload-bearing payload by serializing the proto
/// and PREPENDING the 0x53 wire distinguisher (§10.2). The proto's
/// natural first byte is the tag for `version` (0x08), so the
/// distinguisher must be added explicitly — that's the server's job
/// in production; tests mirror it here.
List<int> _serverEventChannelCreated({
  required String channelId,
  required String kind,
  required String name,
  required List<String> members,
  required String creator,
  required int createdAtMs,
}) {
  final sep = pb.ServerEventPayload(
    version: 1,
    type: pb.ServerEventType.CHANNEL_CREATED,
    channelCreated: pb.ChannelCreated(
      channelId: channelId,
      kind: kind,
      name: name,
      members: members,
      creator: creator,
      createdAtMs: fixnum.Int64(createdAtMs),
    ),
  );
  return _withDistinguisher(sep.writeToBuffer());
}

List<int> _serverEventMemberAdded({
  required String channelId,
  required List<String> members,
  required int addedAtMs,
  String role = '',
}) {
  final sep = pb.ServerEventPayload(
    version: 1,
    type: pb.ServerEventType.CHANNEL_MEMBER_ADDED,
    memberAdded: pb.ChannelMemberAdded(
      channelId: channelId,
      members: members,
      addedAtMs: fixnum.Int64(addedAtMs),
      role: role,
    ),
  );
  return _withDistinguisher(sep.writeToBuffer());
}

List<int> _serverEventMemberRemoved({
  required String channelId,
  required String member,
  required int removedAtMs,
}) {
  final sep = pb.ServerEventPayload(
    version: 1,
    type: pb.ServerEventType.CHANNEL_MEMBER_REMOVED,
    memberRemoved: pb.ChannelMemberRemoved(
      channelId: channelId,
      member: member,
      removedAtMs: fixnum.Int64(removedAtMs),
    ),
  );
  return _withDistinguisher(sep.writeToBuffer());
}

Uint8List _withDistinguisher(List<int> protoBytes) {
  final out = Uint8List(protoBytes.length + 1);
  out[0] = 0x53;
  out.setRange(1, out.length, protoBytes);
  return out;
}

Future<void> _settleChannel(
  ChatStore store,
  String channelId, {
  required bool present,
}) async {
  for (var i = 0; i < 50; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
    final rows = await store.db.query(
      'channels',
      where: 'channel_id = ?',
      whereArgs: [channelId],
      limit: 1,
    );
    if (rows.isNotEmpty == present) return;
  }
  fail('channel $channelId '
      '${present ? 'did not appear' : 'did not disappear'} within timeout');
}

Future<void> _settleMemberRole(
  ChatStore store,
  String channelId,
  String userId,
  String role,
) async {
  for (var i = 0; i < 50; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
    final rows = await store.db.query(
      'channel_members',
      columns: const ['role'],
      where: 'channel_id = ? AND user_id = ?',
      whereArgs: [channelId, userId],
      limit: 1,
    );
    if (rows.isNotEmpty && rows.single['role'] == role) return;
  }
  fail('member $userId never reached role "$role" in $channelId');
}

Future<void> _settleMember(
  ChatStore store,
  String channelId,
  String userId, {
  required bool present,
}) async {
  for (var i = 0; i < 50; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
    final rows = await store.db.query(
      'channel_members',
      where: 'channel_id = ? AND user_id = ?',
      whereArgs: [channelId, userId],
      limit: 1,
    );
    if (rows.isNotEmpty == present) return;
  }
  fail('member $userId '
      '${present ? 'did not appear' : 'did not disappear'} in $channelId');
}

Future<void> _settleContactUsername(
  ChatStore store,
  String userId,
  String expectedUsername,
) async {
  for (var i = 0; i < 50; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
    final rows = await store.db.query(
      'contacts',
      where: 'user_id = ?',
      whereArgs: [userId],
      limit: 1,
    );
    if (rows.isNotEmpty && rows.single['username'] == expectedUsername) {
      return;
    }
  }
  fail('contact $userId username did not become $expectedUsername '
      'within timeout');
}

Future<void> _settleOpSeen(
  ChatStore store,
  String channelId,
  String opId,
) async {
  for (var i = 0; i < 50; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
    final rows = await store.db.query(
      'op_id_seen',
      where: 'channel_id = ? AND op_id = ?',
      whereArgs: [channelId, opId],
      limit: 1,
    );
    if (rows.isNotEmpty) return;
  }
  fail('op_id_seen for $opId in $channelId did not appear within timeout');
}

List<int> _chatPayload({
  required pb.ChatPayloadType type,
  String? messageId,
  String? body,
  String? emoji,
  int? markerServerTimestampMs,
}) {
  final chat = pb.ChatPayload(
    version: 1,
    type: type,
    messageId: messageId == null ? null : uuidBytes(_mid(messageId)),
    body: body,
    contentType: body == null ? null : 'text/plain',
    emoji: emoji,
    markerServerTimestampMs: markerServerTimestampMs == null
        ? null
        : fixnum.Int64(markerServerTimestampMs),
  );
  final bytes = chat.writeToBuffer();
  // Sanity: ChatPayload bytes must never start with 0x53 (that byte is
  // reserved for ServerEventPayload envelopes, §10.2). Field 1 (version)
  // encodes as 0x08 as the first byte, so we're safe — this assert
  // would fire loudly if the schema shifted.
  assert(bytes.isEmpty || bytes[0] != 0x53);
  return Uint8List.fromList(bytes);
}

/// The group's [GroupEvent] lines, oldest first.
Future<List<GroupEvent>> _groupEvents(ChatStore store, String channelId) async {
  final rows = await store.db.query(
    'messages',
    where: 'channel_id = ? AND content_type = ?',
    whereArgs: [channelId, kGroupEventType],
    orderBy: 'server_timestamp_ms, message_id',
  );
  return [for (final r in rows) GroupEvent.parse(r['body'] as String?)!];
}
