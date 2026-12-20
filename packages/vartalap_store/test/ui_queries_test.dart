import 'dart:async';
import 'dart:convert';

import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:test/test.dart';
import 'package:vartalap_store/vartalap_store.dart';

/// Covers the UI-facing reactive-query methods added to [ChatStore]
/// for the v3 scaffold (SPIKE_A_SCHEMA.md §13.1, §13.2, §10).
void main() {
  test('hasUnsentOps: queued, in flight or retrying; dueBy leaves out a '
      'retry backing off past it', () async {
    final store = await ChatStore.open(path: inMemoryDatabasePath);
    addTearDown(store.close);
    expect(await store.hasUnsentOps(), isFalse);
    await store.enqueueOutboundOp(OutboundOpRow(
      opId: 'op-1',
      transport: OpTransport.ws,
      kind: OpKind.chatPayload,
      restMethod: null,
      restPath: null,
      resourceId: 'c-1',
      payload: const [1],
      status: OpStatus.pending,
      attempts: 0,
      nextRetryAt: 0,
      dispatchedAt: null,
      lastError: null,
      acknowledgedAt: null,
      createdAt: 0,
      targetMessageId: null,
      targetChannelId: 'c-1',
    ));
    expect(await store.hasUnsentOps(dueBy: 0), isTrue);

    await store.markOpRetrying(opId: 'op-1', nextRetryAt: 5000, reason: 'x');
    expect(await store.hasUnsentOps(), isTrue);
    expect(await store.hasUnsentOps(dueBy: 4999), isFalse);
    expect(await store.hasUnsentOps(dueBy: 5000), isTrue);

    await store.markOpDeadLetter(
        opId: 'op-1', reason: 'x', messageId: null, nowMs: 1);
    expect(await store.hasUnsentOps(), isFalse);
  });

  test('a DM wears its member other than us, even when we are a contact; '
      'our own notes chat wears us, as "(You)"', () async {
    final store = await ChatStore.open(
        path: inMemoryDatabasePath, selfUserId: 'u-self');
    addTearDown(store.close);
    Future<void> dm(String id, List<String> members) async {
      await store.insertChannel(
          channelId: id, kind: 'one_to_one', ownerUserId: 'u-self',
          createdAt: 1000);
      for (final u in members) {
        await store.insertChannelMember(
            channelId: id, userId: u, role: 'member', joinedAt: 1000);
      }
      await _insertSentMessage(
          store: store, channelId: id, messageId: 'm-$id', body: 'hi',
          authorUserId: 'u-self', clientTimestampMs: 1100,
          serverTimestampMs: 1);
      await store.db.update(
          'channels', {'last_activity_ms': 1100, 'last_message_id': 'm-$id'},
          where: 'channel_id = ?', whereArgs: [id]);
      await store.setStarred(['m-$id'], true, 1200);
    }

    // Both orders: SQLite's pick among equals must not decide it.
    await dm('c-a', ['u-self', 'u-asha']);
    await dm('c-b', ['u-asha', 'u-self']);
    await dm('c-notes', ['u-self']);
    await store.upsertContact(
        userId: 'u-self', username: 'kiran', displayName: 'Kiran',
        avatarUrl: 'me.jpg', nowMs: 1);
    await store.upsertContact(
        userId: 'u-asha', contactBookName: 'Asha', avatarUrl: 'asha.jpg',
        nowMs: 1);

    final byId = {for (final e in await store.fetchChannelList()) e.channelId: e};
    for (final id in ['c-a', 'c-b']) {
      expect(byId[id]!.title, 'Asha', reason: id);
      expect(byId[id]!.avatarUrl, 'asha.jpg', reason: id);
      expect((await store.fetchChannel(id))!.title, 'Asha');
    }
    expect(byId['c-notes']!.title, 'Kiran (You)');
    expect(
        {
          for (final e in await store.fetchMemberChannels(userId: 'u-self'))
            e.channelId: e.title
        },
        {'c-a': 'Asha', 'c-b': 'Asha', 'c-notes': 'Kiran (You)'});
    expect(
        {
          for (final s in await store.fetchStarredMessages())
            s.channel.channelId: s.channel.title
        },
        {'c-a': 'Asha', 'c-b': 'Asha', 'c-notes': 'Kiran (You)'});
  });

  group('ChannelListEntry.title (AUTH_CONTRACT §2.4)', () {
    Future<ChatStore> dmWith({
      String? contactBookName,
      String? username,
      String? displayName,
      bool withContact = true,
      String? channelName,
    }) async {
      final store = await ChatStore.open(path: inMemoryDatabasePath);
      addTearDown(store.close);
      await store.insertChannel(
        channelId: 'c-dm',
        kind: 'one_to_one',
        ownerUserId: 'u-self',
        createdAt: 1000,
        name: channelName,
      );
      await store.insertChannelMember(
        channelId: 'c-dm',
        userId: 'u-peer',
        role: 'member',
        joinedAt: 1000,
      );
      if (withContact) {
        await store.upsertContact(
          userId: 'u-peer',
          username: username,
          displayName: displayName,
          contactBookName: contactBookName,
          nowMs: 1000,
        );
      }
      await _insertSentMessage(
        store: store,
        channelId: 'c-dm',
        messageId: 'm-1',
        body: 'hi',
        authorUserId: 'u-peer',
        clientTimestampMs: 1100,
        serverTimestampMs: 1,
      );
      await store.db.update(
        'channels',
        {'last_activity_ms': 1100, 'last_message_id': 'm-1'},
        where: 'channel_id = ?',
        whereArgs: ['c-dm'],
      );
      return store;
    }

    test('contact-book name wins over the handle', () async {
      final store = await dmWith(
        contactBookName: 'Kavya Menon',
        username: 'kavya_m',
        channelName: 'stale snapshot',
      );
      final list = await store.fetchChannelList();
      expect(list.single.title, 'Kavya Menon');
    });

    test('not saved: the name they gave themselves, else @username', () async {
      Future<String> titleFor(String? displayName) async {
        final store = await dmWith(
          username: 'kavya_m',
          displayName: displayName,
          channelName: 'stale snapshot',
        );
        return (await store.fetchChannelList()).single.title;
      }

      expect(await titleFor('Kavya Menon'), 'Kavya Menon (@kavya_m)');
      expect(await titleFor(null), '@kavya_m');
      expect(await titleFor(' \n '), '@kavya_m');
      expect(await titleFor('@mom'), '@kavya_m',
          reason: "a name must not pass for somebody else's handle");
    });

    test('a saved name stands alone; their own carries the handle', () {
      (String, String) labels({String? saved, String? own}) {
        final c = ContactRow(
            userId: 'u', username: 'kavya_m', displayName: own,
            contactBookName: saved, lastRefreshedMs: 0);
        return (c.displayLabel, c.shortLabel);
      }

      expect(labels(own: 'Mom'), ('Mom (@kavya_m)', 'Mom'));
      expect(labels(saved: 'Kavya', own: 'Mom'), ('Kavya', 'Kavya'));
      expect(labels(), ('@kavya_m', '@kavya_m'));
    });

    test('an undiscovered peer falls back to the name, never the channel_id',
        () async {
      final store = await dmWith(withContact: false, channelName: 'Kavya');
      final list = await store.fetchChannelList();
      expect(list.single.title, 'Kavya');

      final anon = await ChatStore.open(path: inMemoryDatabasePath);
      addTearDown(anon.close);
      expect(
        const ChannelListEntry(
          channelId: 'c-xyz',
          kind: 'one_to_one',
          name: null,
          avatarUrl: null,
          lastActivityMs: 0,
          unreadCount: 0,
          lastMessagePreview: null,
          lastMessageAuthor: null,
          lastMessageTombstoned: false,
        ).title,
        'Unknown',
      );
    });

    test('a saved name replaces the @username (decision 153)', () async {
      final store = await dmWith(username: 'kavya_m', displayName: 'Kavya');
      await store.setContactBookName('u-peer', 'Kavya from work');
      expect((await store.fetchChannelList()).single.title, 'Kavya from work');
      // A later profile refresh keeps it.
      await store.applyProfileEdit(
        userId: 'u-peer',
        displayName: (value: 'Kavya M'),
        nowMs: 3000,
      );
      final c = (await store.fetchContacts()).single;
      expect(c.displayLabel, 'Kavya from work');
      // Taken back off: their own name again.
      await store.setContactBookName('u-peer', '');
      expect((await store.fetchChannelList()).single.title,
          'Kavya M (@kavya_m)');
    });

    test("a DM shows the peer's photo, on every channel query", () async {
      final store = await dmWith(username: 'kavya_m');
      await store.applyProfileEdit(
        userId: 'u-peer',
        avatarUrl: (value: 'file-kavya'),
        nowMs: 2000,
      );
      expect((await store.fetchChannelList()).single.avatarUrl, 'file-kavya');
      expect((await store.fetchChannel('c-dm'))!.avatarUrl, 'file-kavya');
    });

    test('a group keeps its own name and ignores the peer subqueries',
        () async {
      final store = await ChatStore.open(path: inMemoryDatabasePath);
      addTearDown(store.close);
      await store.insertChannel(
        channelId: 'c-g',
        kind: 'group',
        ownerUserId: 'u-self',
        createdAt: 1000,
        name: 'Pune Trek Crew',
      );
      await store.insertChannelMember(
        channelId: 'c-g',
        userId: 'u-peer',
        role: 'member',
        joinedAt: 1000,
      );
      await store.upsertContact(
        userId: 'u-peer',
        contactBookName: 'Kavya Menon',
        nowMs: 1000,
      );
      final list =
          await store.fetchMemberChannels(userId: 'u-peer', kind: 'group');
      expect(list.single.title, 'Pune Trek Crew');
      expect(list.single.peerContact, isNull);
    });
  });

  group('fetchChannelList', () {
    test('orders by last_activity_ms DESC and returns preview fields',
        () async {
      final store = await ChatStore.open(path: inMemoryDatabasePath);
      addTearDown(store.close);

      // Channel A: older, one message
      await store.insertChannel(
        channelId: 'c-a',
        kind: 'one_to_one',
        ownerUserId: 'u-self',
        createdAt: 1000,
        name: 'Alice',
      );
      await _insertSentMessage(
        store: store,
        channelId: 'c-a',
        messageId: 'm-a1',
        body: 'from alice',
        authorUserId: 'u-alice',
        clientTimestampMs: 1100,
        serverTimestampMs: 1,
      );
      await store.db.update(
        'channels',
        {'last_activity_ms': 1100, 'last_message_id': 'm-a1'},
        where: 'channel_id = ?',
        whereArgs: ['c-a'],
      );

      // Channel B: newer activity → should come first
      await store.insertChannel(
        channelId: 'c-b',
        kind: 'group',
        ownerUserId: 'u-self',
        createdAt: 2000,
        name: 'Team',
      );
      await _insertSentMessage(
        store: store,
        channelId: 'c-b',
        messageId: 'm-b1',
        body: 'from bob',
        authorUserId: 'u-bob',
        clientTimestampMs: 2100,
        serverTimestampMs: 7,
      );
      await store.db.update(
        'channels',
        {
          'last_activity_ms': 2100,
          'last_message_id': 'm-b1',
          'unread_count': 3,
        },
        where: 'channel_id = ?',
        whereArgs: ['c-b'],
      );

      final list = await store.fetchChannelList();
      expect(list, hasLength(2));
      expect(list[0].channelId, 'c-b');
      expect(list[0].kind, 'group');
      expect(list[0].name, 'Team');
      expect(list[0].lastMessagePreview, 'from bob');
      expect(list[0].lastMessageAuthor, 'u-bob');
      expect(list[0].unreadCount, 3);
      expect(list[0].lastMessageTombstoned, isFalse);

      expect(list[1].channelId, 'c-a');
      expect(list[1].lastMessagePreview, 'from alice');
    });

    test('hides tombstoned channels and surfaces tombstoned preview',
        () async {
      final store = await ChatStore.open(path: inMemoryDatabasePath);
      addTearDown(store.close);

      await store.insertChannel(
        channelId: 'c-gone',
        kind: 'one_to_one',
        ownerUserId: 'u-self',
        createdAt: 100,
      );
      await store.db.update(
        'channels',
        {'tombstoned': 1},
        where: 'channel_id = ?',
        whereArgs: ['c-gone'],
      );

      await store.insertChannel(
        channelId: 'c-live',
        kind: 'one_to_one',
        ownerUserId: 'u-self',
        createdAt: 200,
        name: 'Carol',
      );
      await _insertSentMessage(
        store: store,
        channelId: 'c-live',
        messageId: 'm-deleted',
        body: null,
        authorUserId: 'u-carol',
        clientTimestampMs: 220,
        serverTimestampMs: 1,
        tombstoned: true,
      );
      await store.db.update(
        'channels',
        {'last_activity_ms': 220, 'last_message_id': 'm-deleted'},
        where: 'channel_id = ?',
        whereArgs: ['c-live'],
      );

      final list = await store.fetchChannelList();
      expect(list.map((e) => e.channelId), ['c-live']);
      expect(list.single.lastMessageTombstoned, isTrue);
      expect(list.single.lastMessagePreview, isNull);
    });
  });

  group('watchChannelList', () {
    test('emits initial value and re-emits on channel/message changes',
        () async {
      final store = await ChatStore.open(path: inMemoryDatabasePath);
      addTearDown(store.close);

      final emissions = <List<ChannelListEntry>>[];
      final sub = store.watchChannelList().listen(emissions.add);

      // Initial emission.
      await _until(() => emissions.isNotEmpty);
      expect(emissions, hasLength(1));
      expect(emissions.first, isEmpty);

      // Inserting a channel → re-emit, but an empty channel does NOT
      // appear on the chat list (it lives in the Groups tab until it
      // has at least one message).
      await store.insertChannel(
        channelId: 'c-1',
        kind: 'one_to_one',
        ownerUserId: 'u-self',
        createdAt: 100,
      );
      await _until(() => emissions.length >= 2);
      expect(emissions.last, isEmpty);

      // Enqueueing a message → messages table change → re-emit.
      await store.enqueueLocalMessage(
        message: const MessageRow(
          messageId: 'm-1',
          channelId: 'c-1',
          authorUserId: 'u-self',
          body: 'hi',
          contentType: 'text/plain',
          replyToMessageId: null,
          clientTimestampMs: 150,
          serverTimestampMs: null,
          state: MessageState.pending,
          stateUpdatedAt: 150,
          isEdited: false,
          lastEditMs: null,
          tombstoned: false,
          tombstonePendingUntil: null,
        ),
        op: const OutboundOpRow(
          opId: 'op-1',
          transport: OpTransport.ws,
          kind: OpKind.chatPayload,
          restMethod: null,
          restPath: null,
          resourceId: 'c-1',
          payload: [0x01],
          status: OpStatus.pending,
          attempts: 0,
          nextRetryAt: 150,
          dispatchedAt: null,
          lastError: null,
          acknowledgedAt: null,
          createdAt: 150,
          targetMessageId: 'm-1',
          targetChannelId: 'c-1',
        ),
        nowMs: 150,
      );
      // At least one emission after the insert; the exact count depends
      // on how table-change notifications coalesce.
      await _until(() => emissions.last.isNotEmpty);
      final latest = emissions.last;
      expect(latest, hasLength(1));
      expect(latest.single.lastMessagePreview, 'hi');

      await sub.cancel();
    });
  });

  group('fetchChannelMessages', () {
    test('pending (no server timestamp yet) sorts to the top', () async {
      final store = await ChatStore.open(path: inMemoryDatabasePath);
      addTearDown(store.close);

      await store.insertChannel(
        channelId: 'c-1',
        kind: 'one_to_one',
        ownerUserId: 'u-self',
        createdAt: 100,
      );
      // An old acked message
      await _insertSentMessage(
        store: store,
        channelId: 'c-1',
        messageId: 'm-old',
        body: 'old',
        authorUserId: 'u-self',
        clientTimestampMs: 100,
        serverTimestampMs: 1,
      );
      // A brand-new pending one
      await store.enqueueLocalMessage(
        message: const MessageRow(
          messageId: 'm-new',
          channelId: 'c-1',
          authorUserId: 'u-self',
          body: 'new',
          contentType: 'text/plain',
          replyToMessageId: null,
          clientTimestampMs: 200,
          serverTimestampMs: null,
          state: MessageState.pending,
          stateUpdatedAt: 200,
          isEdited: false,
          lastEditMs: null,
          tombstoned: false,
          tombstonePendingUntil: null,
        ),
        op: const OutboundOpRow(
          opId: 'op-new',
          transport: OpTransport.ws,
          kind: OpKind.chatPayload,
          restMethod: null,
          restPath: null,
          resourceId: 'c-1',
          payload: [0x01],
          status: OpStatus.pending,
          attempts: 0,
          nextRetryAt: 200,
          dispatchedAt: null,
          lastError: null,
          acknowledgedAt: null,
          createdAt: 200,
          targetMessageId: 'm-new',
          targetChannelId: 'c-1',
        ),
        nowMs: 200,
      );

      final msgs = await store.fetchChannelMessages('c-1');
      expect(msgs.map((m) => m.messageId), ['m-new', 'm-old']);
    });

    test('orders by (server_timestamp_ms, message_id); un-acked on top',
        () async {
      final store = await ChatStore.open(path: inMemoryDatabasePath);
      addTearDown(store.close);
      await store.insertChannel(
        channelId: 'c-1',
        kind: 'group',
        ownerUserId: 'u-self',
        createdAt: 100,
      );
      Future<void> pending(String id, int clientTimestampMs) =>
          store.enqueueLocalMessage(
            message: MessageRow(
              messageId: id,
              channelId: 'c-1',
              authorUserId: 'u-self',
              body: id,
              contentType: 'text/plain',
              replyToMessageId: null,
              clientTimestampMs: clientTimestampMs,
              serverTimestampMs: null,
              state: MessageState.pending,
              stateUpdatedAt: clientTimestampMs,
              isEdited: false,
              lastEditMs: null,
              tombstoned: false,
              tombstonePendingUntil: null,
            ),
            op: OutboundOpRow(
              opId: 'op-$id',
              transport: OpTransport.ws,
              kind: OpKind.chatPayload,
              restMethod: null,
              restPath: null,
              resourceId: 'c-1',
              payload: const [0x01],
              status: OpStatus.pending,
              attempts: 0,
              nextRetryAt: clientTimestampMs,
              dispatchedAt: null,
              lastError: null,
              acknowledgedAt: null,
              createdAt: clientTimestampMs,
              targetMessageId: id,
              targetChannelId: 'c-1',
            ),
            nowMs: clientTimestampMs,
          );
      // Our two un-acked messages: the later one by client time has the
      // smaller id, so only client time puts it on top.
      await pending('p-z', 200);
      await pending('p-a', 300);
      // Acked rows, stored in an order that agrees with neither key. The
      // client clocks are noise: only the server's stamp counts, and on a
      // tie the larger message_id is the newer.
      for (final (id, server, client) in [
        ('m-b', 500, 100),
        ('m-c', 600, 50),
        ('m-a', 500, 900),
      ]) {
        await _insertSentMessage(
          store: store,
          channelId: 'c-1',
          messageId: id,
          body: id,
          authorUserId: 'u-peer',
          clientTimestampMs: client,
          serverTimestampMs: server,
        );
      }

      final msgs = await store.fetchChannelMessages('c-1');
      expect(
        msgs.map((m) => m.messageId),
        ['p-a', 'p-z', 'm-c', 'm-b', 'm-a'],
        reason: 'SYNC_PROTOCOL §6: (server_timestamp_ms, message_id) on '
            'every device; un-acked local rows above everything, by '
            'client time.',
      );
    });

    test('the chat-list preview follows channel order, not arrival',
        () async {
      final store = await ChatStore.open(path: inMemoryDatabasePath);
      addTearDown(store.close);
      await store.insertChannel(
        channelId: 'c-1',
        kind: 'group',
        ownerUserId: 'u-self',
        createdAt: 100,
      );
      Future<void> deliver(String id, int serverTimestampMs) =>
          store.applyInboundMessage(
            localUserId: 'u-self',
            channelId: 'c-1',
            opId: 'op-$id',
            messageId: id,
            senderUserId: 'u-peer',
            body: id,
            contentType: 'text/plain',
            attachments: null,
            forwardSource: null,
            replyToMessageId: null,
            clientTimestampMs: serverTimestampMs,
            serverTimestampMs: serverTimestampMs,
            nowMs: 1000,
          );
      await deliver('newer', 600);
      await deliver('older', 500); // arrives late

      final entry = (await store.fetchChannelList()).single;
      expect(entry.lastMessagePreview, 'newer');
      expect(entry.lastActivityMs, 600);
      expect(entry.unreadCount, 2);

      // A placeholder whose re-send was no message (a receipt): it goes,
      // and takes its unread line and the preview with it.
      await deliver('placeholder', 700);
      await store.removeMessage('placeholder');
      final after = (await store.fetchChannelList()).single;
      expect([after.lastMessagePreview, after.unreadCount], ['newer', 2]);
    });

    test('tombstoned rows stay in the chat view, with their reactions',
        () async {
      final store = await ChatStore.open(path: inMemoryDatabasePath);
      addTearDown(store.close);
      await store.insertChannel(
        channelId: 'c-1',
        kind: 'one_to_one',
        ownerUserId: 'u-self',
        createdAt: 100,
      );
      await _insertSentMessage(
        store: store,
        channelId: 'c-1',
        messageId: 'm-live',
        body: 'still here',
        authorUserId: 'u-peer',
        clientTimestampMs: 100,
        serverTimestampMs: 1,
      );
      await _insertSentMessage(
        store: store,
        channelId: 'c-1',
        messageId: 'm-gone',
        body: null,
        authorUserId: 'u-peer',
        clientTimestampMs: 200,
        serverTimestampMs: 2,
        tombstoned: true,
      );
      await store.applyInboundReactionAdd(
        channelId: 'c-1',
        opId: 'op-r1',
        messageId: 'm-live',
        senderUserId: 'u-peer',
        emoji: '\u{1F44D}',
        serverTimestampMs: 300,
        nowMs: 300,
      );

      final msgs = await store.fetchChannelMessages('c-1');
      expect(
        msgs.map((m) => m.messageId),
        ['m-gone', 'm-live'],
        reason: 'V3_ARCHITECTURE decision 11: a deleted message keeps its '
            'place as "This message was deleted".',
      );
      expect(msgs.first.tombstoned, isTrue);
      final live = msgs.last;
      expect(live.reactions, hasLength(1));
      expect(live.reactions.single.emoji, '\u{1F44D}');
      expect(live.reactions.single.userId, 'u-peer');
    });

    test('a MessageWindow grows the live query in place', () async {
      final store = await ChatStore.open(path: inMemoryDatabasePath);
      addTearDown(store.close);
      await store.insertChannel(
        channelId: 'c-1',
        kind: 'one_to_one',
        ownerUserId: 'u-self',
        createdAt: 100,
      );
      for (var i = 0; i < 5; i++) {
        await _insertSentMessage(
          store: store,
          channelId: 'c-1',
          messageId: 'm-$i',
          body: 'msg $i',
          authorUserId: 'u-peer',
          clientTimestampMs: 100 + i,
          serverTimestampMs: i + 1,
        );
      }

      final window = MessageWindow(limit: 2);
      final seen = <int>[];
      final sub = store
          .watchChannelMessages('c-1', window: window)
          .listen((rows) => seen.add(rows.length));
      addTearDown(sub.cancel);
      await _pumpEventLoop();
      expect(seen.last, 2);

      window.grow(3);
      await _pumpEventLoop();
      expect(
        seen.last,
        5,
        reason: 'Load-older must re-run the one live query with a bigger '
            'page, not open a second stream.',
      );
    });
  });

  test('a burst of changes re-queries once more, not once each', () async {
    final store = await ChatStore.open(path: inMemoryDatabasePath);
    addTearDown(store.close);
    await store.insertChannel(
      channelId: 'c-1',
      kind: 'one_to_one',
      ownerUserId: 'u-self',
      createdAt: 100,
    );
    final seen = <int>[];
    final sub =
        store.watchChannelMessages('c-1').listen((rows) => seen.add(rows.length));
    addTearDown(sub.cancel);
    await _until(() => seen.isNotEmpty);
    seen.clear();

    // A sync catching up: one write, then change after change.
    await _insertSentMessage(
      store: store,
      channelId: 'c-1',
      messageId: 'm-0',
      body: 'msg 0',
      authorUserId: 'u-peer',
      clientTimestampMs: 100,
      serverTimestampMs: 1,
    );
    for (var i = 0; i < 20; i++) {
      store.notifyChanged(const {'messages'});
    }
    await _until(() => seen.isNotEmpty);
    await _pumpEventLoop();
    await _pumpEventLoop();
    expect(seen.last, 1, reason: 'it ends on the state after the burst');
    expect(seen.length, lessThanOrEqualTo(3),
        reason: '21 changes were 21 queries, and 21 re-renders of the list');
  });

  group('markChannelRead', () {
    test('clears unread_count and points last_read_message_id at newest',
        () async {
      final store = await ChatStore.open(path: inMemoryDatabasePath);
      addTearDown(store.close);

      await store.insertChannel(
        channelId: 'c-1',
        kind: 'one_to_one',
        ownerUserId: 'u-self',
        createdAt: 100,
      );
      await store.db.update(
        'channels',
        {'unread_count': 7},
        where: 'channel_id = ?',
        whereArgs: ['c-1'],
      );

      // Three messages with ascending server timestamps.
      for (var i = 1; i <= 3; i++) {
        await _insertSentMessage(
          store: store,
          channelId: 'c-1',
          messageId: 'm-$i',
          body: 'msg $i',
          authorUserId: 'u-other',
          clientTimestampMs: 100 + i,
          serverTimestampMs: i,
        );
      }

      await store.markChannelRead('c-1', 1000);

      final row = (await store.db.query(
        'channels',
        where: 'channel_id = ?',
        whereArgs: ['c-1'],
        limit: 1,
      ))
          .single;
      expect(row['unread_count'], 0);
      expect(row['last_read_message_id'], 'm-3');
    });

    test('leaves last_read_message_id untouched when channel is empty',
        () async {
      final store = await ChatStore.open(path: inMemoryDatabasePath);
      addTearDown(store.close);

      await store.insertChannel(
        channelId: 'c-empty',
        kind: 'one_to_one',
        ownerUserId: 'u-self',
        createdAt: 100,
      );
      await store.db.update(
        'channels',
        {'unread_count': 2},
        where: 'channel_id = ?',
        whereArgs: ['c-empty'],
      );

      await store.markChannelRead('c-empty', 500);

      final row = (await store.db.query(
        'channels',
        where: 'channel_id = ?',
        whereArgs: ['c-empty'],
        limit: 1,
      ))
          .single;
      expect(row['unread_count'], 0);
      expect(row['last_read_message_id'], isNull);
    });
  });

  group('clearChannelMessages', () {
    Future<ChatStore> clearedTeam() async {
      final store = await ChatStore.open(path: inMemoryDatabasePath);
      addTearDown(store.close);

      await store.insertChannel(
        channelId: 'c-1',
        kind: 'group',
        ownerUserId: 'u-self',
        createdAt: 100,
        name: 'Team',
      );
      await _insertSentMessage(
        store: store,
        channelId: 'c-1',
        messageId: 'm-1',
        body: 'hello',
        authorUserId: 'u-other',
        clientTimestampMs: 200,
        serverTimestampMs: 1,
      );
      await store.db.update(
        'channels',
        {'last_activity_ms': 200, 'last_message_id': 'm-1', 'unread_count': 5},
        where: 'channel_id = ?',
        whereArgs: ['c-1'],
      );
      await store.clearChannelMessages('c-1');
      return store;
    }

    test('wipes messages, keeps the chat listed with an empty preview',
        () async {
      final store = await clearedTeam();

      // WhatsApp's Clear chat: the row stays, with nothing to preview.
      final entry = (await store.fetchChannelList()).single;
      expect(entry.channelId, 'c-1');
      expect(entry.lastMessagePreview, isNull);
      expect(entry.lastMessageAuthor, isNull);
      expect(entry.lastMessageTombstoned, isFalse);
      expect(entry.lastMessageHasAttachment, isFalse);
      expect(entry.unreadCount, 0);

      final msgs = await store.db.query(
        'messages',
        where: 'channel_id = ?',
        whereArgs: ['c-1'],
      );
      expect(msgs, isEmpty);
      final ch = (await store.db.query(
        'channels',
        where: 'channel_id = ?',
        whereArgs: ['c-1'],
      ))
          .single;
      expect(ch['last_read_message_id'], isNull);
      expect(ch['unread_count'], 0);
    });

    test('the next message restores the preview', () async {
      final store = await clearedTeam();

      await store.applyInboundMessage(
        localUserId: 'u-self',
        channelId: 'c-1',
        opId: 'op-in-2',
        messageId: 'm-2',
        senderUserId: 'u-other',
        body: 'back again',
        contentType: 'text/plain',
        attachments: null,
        forwardSource: null,
        replyToMessageId: null,
        clientTimestampMs: 300,
        serverTimestampMs: 310,
        nowMs: 320,
      );

      final entry = (await store.fetchChannelList()).single;
      expect(entry.lastMessagePreview, 'back again');
      expect(entry.lastMessageAuthor, 'u-other');
    });

    test('a channel that never had a message stays off the list', () async {
      final store = await clearedTeam();
      await store.insertChannel(
        channelId: 'c-new',
        kind: 'group',
        ownerUserId: 'u-self',
        createdAt: 400,
        name: 'Fresh group',
      );

      expect(
        (await store.fetchChannelList()).map((e) => e.channelId),
        ['c-1'],
      );
    });
  });

  group('setMemberRoleLocal rollback (decision 80)', () {
    Future<ChatStore> groupWithPendingRoleOp(String role) async {
      final store = await ChatStore.open(path: inMemoryDatabasePath);
      addTearDown(store.close);
      await store.insertChannel(
        channelId: 'g-role',
        kind: 'group',
        ownerUserId: 'u-self',
        createdAt: 100,
        name: 'Team',
      );
      await store.insertChannelMember(
        channelId: 'g-role',
        userId: 'u-peer',
        role: role == 'admin' ? 'member' : 'admin',
        joinedAt: 100,
      );
      await store.enqueueOutboundOp(OutboundOpRow(
        opId: 'op-role',
        transport: OpTransport.rest,
        kind: OpKind.setMemberRole,
        restMethod: 'PATCH',
        restPath: '/v3.0/channels/g-role/members/u-peer',
        resourceId: 'g-role',
        payload: utf8.encode(jsonEncode({'role': role})),
        status: OpStatus.pending,
        attempts: 0,
        nextRetryAt: 0,
        dispatchedAt: null,
        lastError: null,
        acknowledgedAt: null,
        createdAt: 100,
        targetMessageId: null,
        targetChannelId: 'g-role',
      ));
      await store.setMemberRoleLocal(
        channelId: 'g-role',
        userId: 'u-peer',
        role: role,
      );
      return store;
    }

    Future<String?> roleOf(ChatStore store) async => (await store.db.query(
          'channel_members',
          columns: const ['role'],
          where: 'channel_id = ? AND user_id = ?',
          whereArgs: ['g-role', 'u-peer'],
        )).single['role'] as String?;

    test('a rejected promote puts the member back', () async {
      final store = await groupWithPendingRoleOp('admin');
      expect(await roleOf(store), 'admin');

      await store.applyPermanentReject(
        opId: 'op-role',
        reason: 'forbidden',
        messageId: null,
        nowMs: 200,
      );

      expect(await roleOf(store), 'member');
    });

    test('a dead-lettered demote puts the admin back', () async {
      final store = await groupWithPendingRoleOp('member');
      expect(await roleOf(store), 'member');

      await store.markOpDeadLetter(
        opId: 'op-role',
        reason: 'retry_limit_exceeded',
        messageId: null,
        nowMs: 200,
      );

      expect(await roleOf(store), 'admin');
    });
  });

  group('add / remove member rollback', () {
    Future<ChatStore> groupWith(String kind, String path, Object body) async {
      final store = await ChatStore.open(path: inMemoryDatabasePath);
      addTearDown(store.close);
      await store.insertChannel(
          channelId: 'g-add', kind: 'group', ownerUserId: 'u-self',
          createdAt: 100, name: 'Team');
      await store.insertChannelMember(
          channelId: 'g-add', userId: 'u-self', role: 'owner', joinedAt: 100);
      await store.enqueueOutboundOp(OutboundOpRow(
        opId: 'op-1',
        transport: OpTransport.rest,
        kind: kind,
        restMethod: kind == OpKind.addMembers ? 'POST' : 'DELETE',
        restPath: path,
        resourceId: 'g-add',
        payload: utf8.encode(jsonEncode(body)),
        status: OpStatus.pending,
        attempts: 0,
        nextRetryAt: 0,
        dispatchedAt: null,
        lastError: null,
        acknowledgedAt: null,
        createdAt: 100,
        targetMessageId: null,
        targetChannelId: 'g-add',
      ));
      return store;
    }

    Future<List<String>> members(ChatStore store) async =>
        [for (final m in await store.fetchChannelMembers('g-add')) m.userId];

    test('a rejected add takes them off again, and its line out', () async {
      final store = await groupWith(OpKind.addMembers,
          '/v3.0/channels/g-add/members', {'members': ['u-new']});
      await store.upsertChannelMember(
          channelId: 'g-add', userId: 'u-new', role: 'member', joinedAt: 150);
      await store.insertGroupEvent(
        channelId: 'g-add',
        messageId: 'ge-op-1',
        actorUserId: 'u-self',
        event: const GroupEvent(GroupEventKind.added, users: ['u-new']),
        atMs: 150,
      );
      expect(await members(store), containsAll(['u-self', 'u-new']));
      expect((await store.fetchChannelList()).single.lastMessageContentType,
          kGroupEventType);

      await store.applyPermanentReject(
          opId: 'op-1', reason: 'forbidden', messageId: null, nowMs: 200);

      expect(await members(store), ['u-self']);
      expect(await store.fetchMessage('ge-op-1'), isNull);
      // Nothing left to preview, so the chat drops off the list.
      expect(await store.fetchChannelList(), isEmpty);
    });

    test('a rejected remove puts them back', () async {
      final store = await groupWith(OpKind.removeMember,
          '/v3.0/channels/g-add/members/u-peer', const <String, Object>{});
      await store.insertChannelMember(
          channelId: 'g-add', userId: 'u-peer', role: 'member', joinedAt: 100);
      await store.removeChannelMember(
          channelId: 'g-add', userId: 'u-peer', removedAtMs: 150);
      expect(await members(store), ['u-self']);

      await store.markOpDeadLetter(
          opId: 'op-1', reason: 'forbidden', messageId: null, nowMs: 200);

      expect(await members(store), containsAll(['u-self', 'u-peer']));
    });
  });

  group('createChannel rollback', () {
    /// An optimistic channel with one member, one message, one
    /// reaction and a pending `POST /v3.0/channels` — the whole shape
    /// a create leaves behind before the server has answered.
    Future<ChatStore> channelWithPendingCreate() async {
      final store = await ChatStore.open(path: inMemoryDatabasePath);
      addTearDown(store.close);
      await store.insertChannel(
        channelId: 'c-new',
        kind: 'one_to_one',
        ownerUserId: 'u-self',
        createdAt: 100,
        name: 'Nobody',
      );
      await store.insertChannelMember(
        channelId: 'c-new',
        userId: 'u-self',
        role: 'owner',
        joinedAt: 100,
      );
      await store.insertChannelMember(
        channelId: 'c-new',
        userId: 'u-stranger',
        role: 'member',
        joinedAt: 100,
      );
      await store.enqueueOutboundOp(OutboundOpRow(
        opId: 'op-create',
        transport: OpTransport.rest,
        kind: OpKind.createChannel,
        restMethod: 'POST',
        restPath: '/v3.0/channels',
        resourceId: 'c-new',
        payload: utf8.encode(jsonEncode({'channel_id': 'c-new'})),
        status: OpStatus.pending,
        attempts: 0,
        nextRetryAt: 0,
        dispatchedAt: null,
        lastError: null,
        acknowledgedAt: null,
        createdAt: 100,
        targetMessageId: null,
        targetChannelId: 'c-new',
      ));
      return store;
    }

    Future<int> countIn(ChatStore store, String table, String column) async {
      final rows = await store.db.rawQuery(
        'SELECT COUNT(*) c FROM $table WHERE $column = ?',
        ['c-new'],
      );
      return (rows.single['c'] as int?) ?? 0;
    }

    test('a permanently rejected create leaves no ghost chat', () async {
      final store = await channelWithPendingCreate();
      expect(await countIn(store, 'channels', 'channel_id'), 1);
      expect(await countIn(store, 'channel_members', 'channel_id'), 2);

      await store.applyPermanentReject(
        opId: 'op-create',
        reason: 'forbidden',
        messageId: null,
        nowMs: 200,
      );

      expect(
        await countIn(store, 'channels', 'channel_id'),
        0,
        reason: 'the channel existed nowhere but here, and the server has '
            'refused it for good — there is nothing to send to and nothing '
            'to retry, so it must not stay in the chat list.',
      );
      expect(
        await countIn(store, 'channel_members', 'channel_id'),
        0,
        reason: 'member rows go with it (ON DELETE CASCADE).',
      );
      final op = await store.fetchOutboundOp('op-create');
      expect(
        op, isNotNull,
        reason: 'the op row survives — nothing is FK-bound to the channel — '
            'so the user still learns why the chat could not be created.',
      );
      expect(op!.status, OpStatus.rejected);
      expect(op.lastError, 'forbidden');
    });

    test('a dead-lettered create leaves no ghost chat either', () async {
      final store = await channelWithPendingCreate();

      await store.markOpDeadLetter(
        opId: 'op-create',
        reason: 'retry_limit_exceeded',
        messageId: null,
        nowMs: 200,
      );

      expect(await countIn(store, 'channels', 'channel_id'), 0);
      expect(await countIn(store, 'channel_members', 'channel_id'), 0);
      expect(
        (await store.fetchOutboundOp('op-create'))?.status,
        OpStatus.deadLetter,
      );
    });

    test('a rejected message op still leaves its channel alone', () async {
      final store = await channelWithPendingCreate();
      await store.enqueueLocalMessage(
        message: MessageRow(
          messageId: 'm-1',
          channelId: 'c-new',
          authorUserId: 'u-self',
          body: 'hello',
          contentType: 'text/plain',
          replyToMessageId: null,
          clientTimestampMs: 150,
          serverTimestampMs: null,
          state: MessageState.pending,
          stateUpdatedAt: 150,
          isEdited: false,
          lastEditMs: null,
          tombstoned: false,
          tombstonePendingUntil: null,
        ),
        op: OutboundOpRow(
          opId: 'op-msg',
          transport: OpTransport.ws,
          kind: OpKind.chatPayload,
          restMethod: null,
          restPath: null,
          resourceId: 'c-new',
          payload: const [0x01],
          status: OpStatus.pending,
          attempts: 0,
          nextRetryAt: 0,
          dispatchedAt: null,
          lastError: null,
          acknowledgedAt: null,
          createdAt: 150,
          targetMessageId: 'm-1',
          targetChannelId: 'c-new',
        ),
        nowMs: 150,
      );

      await store.applyPermanentReject(
        opId: 'op-msg',
        reason: 'forbidden',
        messageId: 'm-1',
        nowMs: 200,
      );

      expect(
        await countIn(store, 'channels', 'channel_id'),
        1,
        reason: 'only a rejected CREATE drops the channel; a rejected '
            'message just marks its own bubble.',
      );
      expect(
        (await store.fetchMessage('m-1'))?.state,
        MessageState.rejected,
      );
    });
  });

  group('deleteGroupLocal', () {
    test('tombstones rather than dropping, so the inbound ChannelDeleted '
        'echo is a no-op', () async {
      final store = await ChatStore.open(path: inMemoryDatabasePath);
      addTearDown(store.close);

      await store.insertChannel(
        channelId: 'g-del',
        kind: 'group',
        ownerUserId: 'u-self',
        createdAt: 100,
        name: 'Team',
      );
      await store.insertChannelMember(
        channelId: 'g-del',
        userId: 'u-self',
        role: 'owner',
        joinedAt: 100,
      );
      await _insertSentMessage(
        store: store,
        channelId: 'g-del',
        messageId: 'm-del',
        body: 'hi',
        authorUserId: 'u-self',
        clientTimestampMs: 110,
        serverTimestampMs: 1,
      );

      await store.deleteGroupLocal('g-del');

      final rows = await store.db
          .query('channels', where: 'channel_id = ?', whereArgs: ['g-del']);
      expect(rows.single['tombstoned'], 1);
      expect(
        (await store.fetchChannelList())
            .where((c) => c.channelId == 'g-del'),
        isEmpty,
        reason: 'the chat list filters on tombstoned = 0.',
      );

      // The server's own ChannelDeleted lands next and changes nothing.
      await store.applyChannelDelete(channelId: 'g-del', deletedAtMs: 200);
      expect(
        (await store.db.query('channels',
                where: 'channel_id = ?', whereArgs: ['g-del']))
            .single['tombstoned'],
        1,
      );
    });

    test('refuses to delete a DM channel', () async {
      final store = await ChatStore.open(path: inMemoryDatabasePath);
      addTearDown(store.close);

      await store.insertChannel(
        channelId: 'dm-del',
        kind: 'one_to_one',
        ownerUserId: 'u-self',
        createdAt: 100,
      );

      expect(
        () => store.deleteGroupLocal('dm-del'),
        throwsA(isA<StateError>()),
      );
    });
  });

  group('searchMessages', () {
    test('finds a word in every chat, newest first, case-insensitive, '
        'skipping deleted messages', () async {
      final store = await ChatStore.open(path: inMemoryDatabasePath);
      addTearDown(store.close);
      for (final c in ['c-1', 'c-2']) {
        await store.insertChannel(
          channelId: c,
          kind: 'one_to_one',
          ownerUserId: 'u-self',
          createdAt: 1000,
        );
      }
      Future<void> msg(String id, String channel, String body, int ts,
              {bool tombstoned = false}) =>
          _insertSentMessage(
            store: store,
            channelId: channel,
            messageId: id,
            body: body,
            authorUserId: 'u-peer',
            clientTimestampMs: ts,
            serverTimestampMs: ts,
            tombstoned: tombstoned,
          );
      await msg('m-1', 'c-1', 'Apple pie', 1);
      await msg('m-2', 'c-2', 'an apple a day', 2);
      await msg('m-3', 'c-2', 'banana', 3);
      await msg('m-4', 'c-1', 'apple, gone', 4, tombstoned: true);

      final hits = await store.searchMessages(query: 'APPLE');
      expect(hits.map((m) => m.messageId), ['m-2', 'm-1']);
      expect(await store.searchMessages(query: '%'), isEmpty,
          reason: 'A wildcard alone matches nothing.');
    });
  });

  group('fetchMemberChannels', () {
    test('returns groups the user is a member of, sorted by name',
        () async {
      final store = await ChatStore.open(path: inMemoryDatabasePath);
      addTearDown(store.close);

      await store.insertChannel(
        channelId: 'g-zeta',
        kind: 'group',
        ownerUserId: 'u-self',
        createdAt: 100,
        name: 'Zeta',
      );
      await store.insertChannelMember(
        channelId: 'g-zeta',
        userId: 'u-self',
        role: 'member',
        joinedAt: 100,
      );

      await store.insertChannel(
        channelId: 'g-alpha',
        kind: 'group',
        ownerUserId: 'u-self',
        createdAt: 100,
        name: 'Alpha',
      );
      await store.insertChannelMember(
        channelId: 'g-alpha',
        userId: 'u-self',
        role: 'member',
        joinedAt: 100,
      );

      // A group I'm not in — shouldn't appear.
      await store.insertChannel(
        channelId: 'g-other',
        kind: 'group',
        ownerUserId: 'u-other',
        createdAt: 100,
        name: 'Other',
      );

      // A DM — filtered out by kind='group'.
      await store.insertChannel(
        channelId: 'dm-1',
        kind: 'one_to_one',
        ownerUserId: 'u-self',
        createdAt: 100,
        name: 'Bob',
      );
      await store.insertChannelMember(
        channelId: 'dm-1',
        userId: 'u-self',
        role: 'member',
        joinedAt: 100,
      );

      final groups = await store.fetchMemberChannels(
        userId: 'u-self',
        kind: 'group',
      );
      expect(
        groups.map((c) => c.channelId),
        ['g-alpha', 'g-zeta'],
      );
    });
  });
}

/// Inserts a `sent` (server-acked) message directly. Used to seed chat
/// history the tests need without routing through the optimistic-send
/// flow (which also writes to `outbound_ops`).
Future<void> _insertSentMessage({
  required ChatStore store,
  required String channelId,
  required String messageId,
  required String? body,
  required String authorUserId,
  required int clientTimestampMs,
  required int serverTimestampMs,
  bool tombstoned = false,
}) async {
  await store.db.insert('messages', {
    'message_id': messageId,
    'channel_id': channelId,
    'author_user_id': authorUserId,
    'body': body,
    'content_type': body == null ? null : 'text/plain',
    'reply_to_message_id': null,
    'attachments': null,
    'forward_source': null,
    'client_timestamp_ms': clientTimestampMs,
    'server_timestamp_ms': serverTimestampMs,
    'message_state': MessageState.sent.wire,
    'state_updated_at': clientTimestampMs,
    'is_edited': 0,
    'last_edit_ms': null,
    'tombstoned': tombstoned ? 1 : 0,
    'tombstone_pending_until': null,
  });
}

/// Gives stream controllers a turn to deliver events.
Future<void> _pumpEventLoop() =>
    Future<void>.delayed(const Duration(milliseconds: 10));

/// Pump until [done] holds (up to 2 s), for an emission that a busy
/// machine delivers later than one fixed pump allows.
Future<void> _until(bool Function() done) async {
  for (var i = 0; i < 200 && !done(); i++) {
    await _pumpEventLoop();
  }
}
