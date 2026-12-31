import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:test/test.dart';
import 'package:vartalap_store/vartalap_store.dart';

/// Decision 342: messages from another app's chat export are on this phone
/// only, so nothing the protocol does may count or send them.
void main() {
  const me = 'u-self', peer = 'u-peer', chat = 'd-1';
  late ChatStore store;

  MessageRow row(String id, String author, int at,
          {String body = 'hi', List<int>? attachments}) =>
      MessageRow(
        messageId: id,
        channelId: chat,
        authorUserId: author,
        body: body,
        contentType: 'text/plain',
        replyToMessageId: null,
        clientTimestampMs: at,
        serverTimestampMs: at,
        state: MessageState.imported,
        stateUpdatedAt: 1,
        isEdited: false,
        lastEditMs: null,
        tombstoned: false,
        tombstonePendingUntil: null,
        attachments: attachments,
      );

  Future<void> real(String id, String author, int at) =>
      store.applyInboundMessage(
        localUserId: me,
        channelId: chat,
        opId: 'op-$id',
        messageId: id,
        senderUserId: author,
        body: id,
        contentType: null,
        attachments: null,
        forwardSource: null,
        replyToMessageId: null,
        clientTimestampMs: at,
        serverTimestampMs: at,
        nowMs: at,
      );

  setUp(() async {
    store = await ChatStore.open(path: inMemoryDatabasePath, selfUserId: me);
    await store.insertChannel(
        channelId: chat, kind: 'one_to_one', ownerUserId: me, createdAt: 1);
  });
  tearDown(() => store.close());

  test('lands in time order among the chat, read, and tops the chat list',
      () async {
    await real('m-1', peer, 200);
    await store.markChannelRead(chat, 1);
    expect(await store.importMessages(chat, [row('i-1', peer, 100), row('i-2', me, 300)]),
        2);
    final rows = await store.fetchChannelMessages(chat);
    expect(rows.map((m) => m.messageId), ['i-2', 'm-1', 'i-1']);
    expect(rows.map((m) => m.imported), [true, false, true]);
    final entry = (await store.fetchChannelList()).single;
    expect(entry.unreadCount, 0);
    expect(entry.lastActivityMs, 300);
    expect(entry.lastMessagePreview, 'hi');
  });

  test('again: only what is new, and the files a first export left out',
      () async {
    await store.importMessages(chat, [
      row('i-1', peer, 100, body: '<Media omitted>'),
      row('i-2', me, 200),
    ]);
    expect(await store.importedWithMedia(chat), isEmpty);
    final withFile = [
      row('i-1', peer, 100, body: '', attachments: [1, 2]),
      row('i-2', me, 200),
      row('i-3', me, 300),
    ];
    expect(await store.importMessages(chat, withFile), 2);
    final first = await store.fetchMessage('i-1');
    expect(first!.body, '');
    expect(first.attachments, [1, 2]);
    expect(await store.importedWithMedia(chat), {'i-1'});
    expect(await store.importMessages(chat, withFile), 0);
    // one without the files never takes them away
    expect(await store.importMessages(chat, [row('i-1', peer, 100)]), 0);
    expect((await store.fetchMessage('i-1'))!.attachments, [1, 2]);
  });

  test('brings back a chat deleted here', () async {
    await store.deleteChatLocal(chat);
    await store.importMessages(chat, [row('i-1', peer, 100)]);
    expect(await store.fetchChannelList(), hasLength(1));
  });

  test('no receipt, recovery or resend knows of it', () async {
    await store.importMessages(
        chat, [row('i-1', peer, 500), row('i-2', me, 600)]);
    expect(await store.latestPeerMessage(channelId: chat, localUserId: me),
        isNull);
    expect(await store.lossCheck(chat, me, 600),
        (cut: 0, held: false, newestOwn: null));
    expect(await store.fetchAuthoredBetween(chat, peer, 0, 1000), isEmpty);

    await real('m-1', peer, 400);
    expect(
        (await store.latestPeerMessage(channelId: chat, localUserId: me))!
            .messageId,
        'm-1');
    expect(await store.fetchAuthoredBetween(chat, peer, 0, 1000),
        hasLength(1));
    // a receipt that covers it leaves it as it is
    expect(
        await store.applyMessageStateChange(
            messageId: 'i-2', newState: MessageState.read, changedAtMs: 1),
        isFalse);
  });

  test('a page around a message far back, grown to both sides', () async {
    await store.importMessages(
        chat, [for (var i = 0; i < 1000; i++) row('i-$i', peer, i)]);
    expect(await store.messageIndex('i-999'), 0);
    expect(await store.messageIndex('i-100'), 899);
    expect(await store.messageIndex('nope'), isNull);

    final window = MessageWindow(limit: 10);
    final pages = <List<String>>[];
    final sub = store
        .watchChannelMessages(chat, window: window)
        .listen((r) => pages.add([for (final m in r) m.messageId]));
    Future<List<String>> next(void Function() change) async {
      final seen = pages.length;
      change();
      // not a number of turns: a slow machine needed more than 200
      while (pages.length == seen) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      return pages.last;
    }

    expect((await next(() {})).first, 'i-999');
    final around = await next(() => window.around(899, page: 10));
    expect((around.first, around.last), ('i-105', 'i-96'));
    final newer = await next(() => window.growNewer(5));
    expect((newer.first, newer.last), ('i-110', 'i-96'));
    final older = await next(() => window.grow(5));
    expect((older.first, older.last), ('i-110', 'i-91'));
    expect((await next(() => window.around(0, page: 10))).first, 'i-999');
    await sub.cancel();
  });

  test('40,000 messages in one go', () async {
    final w = Stopwatch()..start();
    await store.importMessages(
        chat, [for (var i = 0; i < 40000; i++) row('i-$i', peer, i)]);
    print('40,000 messages: ${w.elapsedMilliseconds} ms');
    expect(await store.fetchChannelMessages(chat, limit: 50), hasLength(50));
  });
}
