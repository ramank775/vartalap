/// ChatScreen widget tests — the message long-press sheet (frame d3)
/// and the 5-second Undo window (V3_ARCHITECTURE decision 11).
///
/// Runs against a real [ChatStore] and a real [ChatService]; only the
/// transports are stubs, and they stay disconnected on purpose so every
/// outbound op parks in `outbound_ops` where the assertions can read it.
/// What the screen is being asked to prove is *which ops it enqueues*,
/// not what the wire does with them.
library vartalap.screens.chat_screen_test;

import 'dart:async';
import 'dart:io';

import 'package:fixnum/fixnum.dart' as fixnum;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:emoji_picker_flutter/emoji_picker_flutter.dart'
    show EmojiPicker;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vartalap/screens/albums/albums.dart';
import 'package:vartalap/screens/chat/chat.dart';
import 'package:vartalap/screens/chat/live_location.dart';
import 'package:vartalap/screens/chat/share_to.dart' show kMaxShareFiles;
import 'package:vartalap/services/asset_cache.dart';
import 'package:vartalap/services/auth_service.dart';
import 'package:vartalap/services/chat_service.dart';
import 'package:vartalap/utils/rich_message.dart';
import 'package:vartalap/widgets/asset_image.dart';
import 'package:vartalap_crypto/vartalap_crypto.dart';
import 'package:vartalap_proto/vartalap_proto.dart' as pb;
import 'package:vartalap_store/vartalap_store.dart';
import 'package:vartalap_sync/vartalap_sync.dart';
import 'package:vartalap_transport/vartalap_transport.dart';

import '../fake_asset_cache.dart';

const String channelId = 'c-1';
const String localUserId = 'aaaaaaaaa';
const String peerUserId = 'bbbbbbbbb';

// The messages an action names: UUIDs, 16 bytes in a payload (decision
// 218).
const String mMine = '0190aaaa-0000-7000-8000-00000000a001';
const String mMine2 = '0190aaaa-0000-7000-8000-00000000a002';
const String mPeer = '0190aaaa-0000-7000-8000-00000000b001';
const String mPeer2 = '0190aaaa-0000-7000-8000-00000000b002';
/// The production value. The commit timer is an ordinary Dart timer, so
/// a widget test can reach the other side of it by pumping the fake
/// clock — no reason to shorten the window under test.
const Duration undoWindow = Duration(seconds: 5);

void main() {
  setUpAll(sqfliteFfiInit);

  late ChatStore store;
  late SyncScheduler scheduler;
  late ChatService chat;

  /// The signed-in user in the test group: its composer shows.
  Future<void> joinGroup() => store.insertChannelMember(
      channelId: channelId, userId: localUserId, role: 'member', joinedAt: 1);

  /// sqflite_ffi resolves its futures off the widget-test fake clock, so
  /// every DB-touching beat needs a real-time breather before the next
  /// pump. One helper, used after every interaction.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 4; i++) {
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 40)),
      );
    }
    await tester.pump();
  }

  Future<void> pumpChat(
    WidgetTester tester, {
    Future<void> Function()? seed,
    String? initialMessageId,
    String kind = 'dm',
  }) async {
    await tester.runAsync(() async {
      store = await ChatStore.open(path: inMemoryDatabasePath);
      final ws = _StubTransport();
      scheduler = SyncScheduler(
        store: store,
        wsTransport: ws,
        restTransport: _StubTransport(),
        backoff: const FixedBackoff(Duration(milliseconds: 10)),
      );
      chat = ChatService(
        store: store,
        scheduler: scheduler,
        authClient: AuthClient(baseUrl: Uri.parse('https://example.invalid')),
        wsTransport: WsTransport(
          endpoint: Uri.parse('ws://example.invalid'),
          auth: AuthClient(baseUrl: Uri.parse('https://example.invalid')),
        ),
        uuidGen: Uuid7Gen(userIdBits: 0xAAAAAAAAA),
        clock: Clock.system,
      );

      await store.insertChannel(
        channelId: channelId,
        kind: kind == 'group' ? 'group' : 'one_to_one',
        ownerUserId: localUserId,
        createdAt: 1000,
      );
      await _insert(store, mMine, localUserId, 'my own message', 1);
      await _insert(store, mPeer, peerUserId, 'their message', 2);
      await seed?.call();
    });
    addTearDown(() async {
      // Unmount before closing: ChatScreen.dispose flushes a pending
      // delete, and it needs a live store to flush into.
      await tester.pumpWidget(const SizedBox.shrink());
      await settle(tester);
      await scheduler.stop();
      await store.close();
    });

    await tester.pumpWidget(MaterialApp(
      navigatorObservers: [chatRouteObserver],
      home: ChatScreen(
        channelId: channelId,
        channelName: 'Peer',
        channelKind: kind,
        chatService: chat,
        authService: _FakeAuthService(),
        undoWindow: undoWindow,
        initialMessageId: initialMessageId,
      ),
    ));
    await settle(tester);
  }

  /// sqflite_ffi answers on the real event loop, which a widget test's
  /// fake clock never reaches — so every store read the assertions make
  /// has to run inside `runAsync`.
  Future<T> q<T>(WidgetTester tester, Future<T> Function() body) async =>
      (await tester.runAsync(body)) as T;

  Future<List<Map<String, Object?>>> ops(WidgetTester tester) =>
      q(tester, () => store.db.query('outbound_ops', orderBy: 'created_at'));

  /// Long-press (selects the message: the app bar turns into its
  /// actions) and let it settle. Every beat in this file is pumped by
  /// hand: the chat screen holds indeterminate progress indicators,
  /// which never settle.
  Future<void> longPress(WidgetTester tester, String body) async {
    await tester.longPress(find.textContaining(body));
    await settle(tester);
    await tester.pump(const Duration(milliseconds: 400));
  }

  /// Pumps until [done]: a store write's re-emit crosses sqflite's
  /// isolate, slow on a busy machine.
  Future<void> until(
      WidgetTester tester, Future<bool> Function() done) async {
    for (var i = 0; i < 25 && !await done(); i++) {
      await settle(tester);
    }
  }

  Future<void> untilGone(WidgetTester tester, Finder finder) =>
      until(tester, () async => finder.evaluate().isEmpty);

  /// What the selection's ⋮ menu offers, read by opening and closing it.
  Future<List<String>> moreItems(WidgetTester tester) async {
    if (find.byTooltip('More options').evaluate().isEmpty) return const [];
    await tester.tap(find.byTooltip('More options'));
    await tester.pump(const Duration(milliseconds: 400));
    final items = [
      for (final e in find.byType(PopupMenuItem<VoidCallback>).evaluate())
        ((e.widget as PopupMenuItem<VoidCallback>).child as Text).data!,
    ];
    tester.state<NavigatorState>(find.byType(Navigator).first).pop();
    await tester.pump(const Duration(milliseconds: 400));
    return items;
  }

  /// [label] from the selection's ⋮ menu.
  Future<void> more(WidgetTester tester, String label) async {
    await tester.tap(find.byTooltip('More options'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text(label).last);
    await settle(tester);
  }

  /// The selection's Delete, then the dialog's "Delete for everyone".
  Future<void> deleteForEveryone(WidgetTester tester) async {
    await tester.tap(find.byTooltip('Delete'));
    await settle(tester);
    await tester.tap(find.text('Delete for everyone'));
    await tester.pump(const Duration(milliseconds: 400));
  }

  testWidgets('a chat opened again paints its messages in the first frame',
      (tester) async {
    await pumpChat(tester);
    await tester.pumpWidget(const SizedBox.shrink());
    await settle(tester);

    await tester.pumpWidget(MaterialApp(
      home: ChatScreen(
        channelId: channelId,
        channelName: 'Peer',
        channelKind: 'dm',
        chatService: chat,
        authService: _FakeAuthService(),
      ),
    ));
    // No settle: this is the frame the route slides in with. It was a
    // spinner, then the messages, a few frames later.
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.textContaining('their message'), findsOneWidget);
    await settle(tester);
  });

  testWidgets('a bubble shows the server time, not the sender\'s clock',
      (tester) async {
    await pumpChat(tester);
    await q(
      tester,
      () => store.applyInboundMessage(
        localUserId: localUserId,
        channelId: channelId,
        opId: 'seed-late',
        messageId: 'm-late',
        senderUserId: peerUserId,
        body: 'sent late',
        contentType: 'text/plain',
        attachments: null,
        forwardSource: null,
        replyToMessageId: null,
        // The sender's phone said 5:47; the server accepted it at 5:53.
        clientTimestampMs: DateTime(2026, 10, 11, 17, 47).millisecondsSinceEpoch,
        serverTimestampMs: DateTime(2026, 10, 11, 17, 53).millisecondsSinceEpoch,
        nowMs: DateTime(2026, 10, 11, 17, 53).millisecondsSinceEpoch,
      ),
    );
    await settle(tester);

    // in its own row: the seeded messages show the time the test runs at
    Finder shown(String time) => find.descendant(
        of: find.byKey(const ValueKey('swipe-m-late')),
        matching: find.text(time));
    expect(shown('5:53 PM'), findsOneWidget);
    expect(shown('5:47 PM'), findsNothing);
  });

  testWidgets('long-pressing my own message offers Edit and Delete; a '
      'peer message offers neither', (tester) async {
    await pumpChat(tester);

    await longPress(tester, 'my own message');
    expect(find.byTooltip('Reply'), findsOneWidget);
    expect(find.byTooltip('Delete'), findsOneWidget);
    expect(find.byTooltip('Forward'), findsOneWidget);
    expect(await moreItems(tester), ['Info', 'Copy', 'Edit']);

    await tester.tap(find.byTooltip('Cancel')); // let go of it
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byTooltip('Delete'), findsNothing);

    await longPress(tester, 'their message');
    expect(find.byTooltip('Reply'), findsOneWidget);
    expect(
      await moreItems(tester),
      isNot(contains('Edit')),
      reason: 'SYNC_PROTOCOL §6a.3: recipients drop an UPDATE that is not '
          "from the author, so editing someone else's message would be a "
          'button that provably does nothing.',
    );
    await tester.tap(find.byTooltip('Delete'));
    await settle(tester);
    expect(find.text('Delete for me'), findsOneWidget);
    expect(find.text('Delete for everyone'), findsNothing,
        reason: 'not mine to delete for everyone');
    await tester.tap(find.text('Cancel'));
    await settle(tester);
  });

  testWidgets('tapping more messages while selecting adds them; the '
      'actions narrow to what fits all of them', (tester) async {
    await pumpChat(tester);
    await longPress(tester, 'my own message');
    expect(find.text('1'), findsOneWidget);

    await tester.tap(find.textContaining('their message'));
    await settle(tester);
    expect(find.text('2'), findsOneWidget);
    expect(find.byTooltip('Reply'), findsNothing,
        reason: 'Reply and Edit need exactly one message.');
    expect(await moreItems(tester), ['Copy']);
    expect(find.byTooltip('Delete'), findsOneWidget,
        reason: 'Delete for me fits any message.');

    await tester.tap(find.textContaining('their message'));
    await settle(tester);
    expect(find.text('1'), findsOneWidget);
    expect(await moreItems(tester), contains('Edit'));

    await tester.tap(find.textContaining('my own message'));
    await settle(tester);
    expect(find.byTooltip('Cancel'), findsNothing,
        reason: 'Letting go of the last one ends the selection.');
  });

  testWidgets('copying several messages gives WhatsApp-style lines, oldest '
      'first', (tester) async {
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
        }
        return null;
      },
    );
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));
    await pumpChat(tester);

    // Picked newest first; copied oldest first.
    await longPress(tester, 'their message');
    await tester.tap(find.textContaining('my own message'));
    await settle(tester);
    await more(tester, 'Copy');

    final lines = copied!.split('\n');
    expect(lines, hasLength(2));
    expect(lines[0], matches(RegExp(r'^\[.+\] You: my own message$')));
    expect(lines[1], matches(RegExp(r'^\[.+\] Peer: their message$')));
  });

  testWidgets('deleting several selected messages tombstones them all and '
      'one UNDO brings them all back', (tester) async {
    await pumpChat(tester);
    await q(tester,
        () => _insert(store, mMine2, localUserId, 'my second message', 3));
    await settle(tester);
    final opsBefore = (await ops(tester)).length;

    await longPress(tester, 'my own message');
    await tester.tap(find.textContaining('my second message'));
    await settle(tester);
    await deleteForEveryone(tester);
    await settle(tester);
    await tester.pump(const Duration(milliseconds: 500));

    expect(find.text('2 messages deleted'), findsOneWidget);
    for (final id in [mMine, mMine2]) {
      expect((await q(tester, () => store.fetchMessage(id)))?.tombstoned,
          isTrue);
    }
    expect((await ops(tester)).length, opsBefore,
        reason: 'Decision 11: nothing is sent inside the undo window.');

    await tester.tap(find.text('UNDO'));
    await settle(tester);
    for (final id in [mMine, mMine2]) {
      expect((await q(tester, () => store.fetchMessage(id)))?.tombstoned,
          isFalse);
    }
    expect((await ops(tester)).length, opsBefore);
  });

  testWidgets('swiping a message right starts a reply to it',
      (tester) async {
    await pumpChat(tester);
    // The composer's reply preview is the only plain Text with the body.
    expect(find.text('their message'), findsNothing);

    await tester.drag(find.textContaining('their message'),
        const Offset(120, 0));
    await settle(tester);
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text('their message'), findsOneWidget);
  });

  testWidgets('React writes a local reaction row and enqueues REACTION_ADD; '
      'tapping the same emoji again removes it', (tester) async {
    await pumpChat(tester);
    await longPress(tester, 'their message');

    await tester.tap(find.byKey(const ValueKey('react-\u{1F44D}')));
    await settle(tester);
    await tester.pump(const Duration(milliseconds: 400));

    final reactions = await q(tester, () => store.db.query('reactions'));
    expect(reactions, hasLength(1));
    expect(reactions.single['user_id'], localUserId);
    expect(reactions.single['emoji'], '\u{1F44D}');

    final added = (await ops(tester)).last;
    expect(added['kind'], OpKind.messageReaction);
    expect(
      _payload(added).type,
      pb.ChatPayloadType.TYPE_REACTION_ADD,
      reason: 'docs/proto/v3-chat-payload.proto: a reaction rides the same '
          'opaque ChatPayload as everything else.',
    );
    expect(uuidText(_payload(added).messageId), mPeer);

    // The chip is rendered, and tapping it toggles our own reaction off.
    await settle(tester);
    expect(find.byKey(const ValueKey('chip-\u{1F44D}')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('chip-\u{1F44D}')));
    await settle(tester);

    expect(await q(tester, () => store.db.query('reactions')), isEmpty);
    expect(
      _payload((await ops(tester)).last).type,
      pb.ChatPayloadType.TYPE_REACTION_REMOVE,
    );
  });

  testWidgets('Edit loads the body into the composer and sends a '
      'MESSAGE_UPDATE marked edited', (tester) async {
    await pumpChat(tester);
    await longPress(tester, 'my own message');

    await more(tester, 'Edit');
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text('Editing message'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'my corrected message');
    await tester.tap(find.byIcon(Icons.check_rounded));
    await settle(tester);

    final row = await q(tester, () => store.fetchMessage(mMine));
    expect(row?.body, 'my corrected message');
    expect(row?.isEdited, isTrue);
    await settle(tester);
    expect(find.text('Editing message'), findsNothing);

    final op = (await ops(tester)).last;
    expect(op['kind'], OpKind.messageEdit);
    expect(_payload(op).type, pb.ChatPayloadType.TYPE_MESSAGE_UPDATE);
    expect(_payload(op).body, 'my corrected message');
  });

  testWidgets('confirming an edit with the text unchanged sends nothing',
      (tester) async {
    await pumpChat(tester);
    final before = (await ops(tester)).length;
    await longPress(tester, 'my own message');
    await more(tester, 'Edit');
    await tester.pump(const Duration(milliseconds: 400));

    await tester.tap(find.byIcon(Icons.check_rounded));
    await settle(tester);

    expect(find.text('Editing message'), findsNothing);
    expect((await ops(tester)).length, before);
    expect((await q(tester, () => store.fetchMessage(mMine)))?.isEdited,
        isFalse);
  });

  testWidgets('Delete tombstones immediately and UNDO inside the window '
      'restores it without enqueueing anything', (tester) async {
    await pumpChat(tester);
    final opsBefore = (await ops(tester)).length;
    await longPress(tester, 'my own message');

    await deleteForEveryone(tester);
    await settle(tester);

    // The snackbar is only shown once the local tombstone has landed,
    // so its entrance animation starts after `settle` — give it a frame
    // budget of its own or the UNDO tap below lands on nothing.
    await tester.pump(const Duration(milliseconds: 500));

    expect(find.textContaining('This message was deleted'), findsOneWidget);
    expect(find.text('Message deleted'), findsOneWidget);
    expect(
      (await q(tester, () => store.fetchMessage(mMine)))?.tombstoned,
      isTrue,
    );
    expect(
      (await ops(tester)).length,
      opsBefore,
      reason: 'Decision 11: nothing goes on the wire until the window '
          'elapses — that is what makes Undo free.',
    );

    await tester.tap(find.text('UNDO'));
    await settle(tester);

    final restored = await q(tester, () => store.fetchMessage(mMine));
    expect(restored?.tombstoned, isFalse);
    expect(restored?.body, 'my own message');
    expect(
      (await ops(tester)).length,
      opsBefore,
      reason: 'An undone delete must never enqueue a MESSAGE_DELETE.',
    );
  });

  testWidgets('Delete left alone for the whole window enqueues '
      'MESSAGE_DELETE when the timer fires', (tester) async {
    await pumpChat(tester);
    final opsBefore = (await ops(tester)).length;
    await longPress(tester, 'my own message');

    await deleteForEveryone(tester);
    await settle(tester);
    expect((await ops(tester)).length, opsBefore);

    // Past the far side of the undo window.
    await tester.pump(undoWindow);
    await settle(tester);

    final after = await ops(tester);
    expect(after, hasLength(opsBefore + 1));
    expect(after.last['kind'], OpKind.messageDelete);
    expect(after.last['target_message_id'], mMine);
    expect(_payload(after.last).type, pb.ChatPayloadType.TYPE_MESSAGE_DELETE);
    expect(
      (await q(tester, () => store.fetchMessage(mMine)))?.tombstoned,
      isTrue,
    );
    // The bar leaves with its window: a SnackBar with an action persists by
    // default since Flutter 3.35, which left it stuck on every screen.
    await tester.pump(undoWindow);
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('UNDO'), findsNothing);
  });

  testWidgets('decision 222: an own message sent over 5 minutes ago offers '
      'only Delete for me, which removes it here and sends nothing',
      (tester) async {
    await pumpChat(tester, seed: () async {
      await store.applyInboundMessage(
        localUserId: localUserId,
        channelId: channelId,
        opId: 'seed-old',
        messageId: mMine2,
        senderUserId: localUserId,
        body: 'sent long ago',
        contentType: null,
        attachments: null,
        forwardSource: null,
        replyToMessageId: null,
        clientTimestampMs: _seedBase - 600000,
        serverTimestampMs: _seedBase - 600000,
        nowMs: _seedBase,
      );
    });
    final opsBefore = (await ops(tester)).length;
    await longPress(tester, 'sent long ago');
    await tester.tap(find.byTooltip('Delete'));
    await settle(tester);
    expect(find.text('Delete message?'), findsOneWidget);
    expect(find.text('Delete for everyone'), findsNothing);

    await tester.tap(find.text('Delete for me'));
    await untilGone(tester, find.textContaining('sent long ago'));
    expect(find.textContaining('sent long ago'), findsNothing);
    expect(await q(tester, () => store.fetchMessage(mMine2)), isNull);
    expect((await ops(tester)).length, opsBefore);
    expect(find.text('UNDO'), findsNothing);
  });

  testWidgets('Delete for me works on someone else\'s message too',
      (tester) async {
    await pumpChat(tester);
    await longPress(tester, 'their message');
    await tester.tap(find.byTooltip('Delete'));
    await settle(tester);
    await tester.tap(find.text('Delete for me'));
    await untilGone(tester, find.textContaining('their message'));
    expect(await q(tester, () => store.fetchMessage(mPeer)), isNull);
    expect(find.textContaining('their message'), findsNothing);
  });

  testWidgets('decision 222: tapping "edited" lists the earlier versions, '
      'newest first', (tester) async {
    await pumpChat(tester, seed: () async {
      await store.applyInboundMessageUpdate(
        channelId: channelId,
        opId: 'seed-edit',
        messageId: mPeer,
        senderUserId: peerUserId,
        body: 'their better message',
        contentType: null,
        attachments: null,
        serverTimestampMs: _seedBase + 10,
        nowMs: _seedBase + 10,
      );
    });
    await tester.tap(find.text('edited'));
    await settle(tester);
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text('Edit history'), findsOneWidget);
    final current = tester.getTopLeft(find.text('their better message'));
    final original = tester.getTopLeft(find.text('their message'));
    expect(current.dy, lessThan(original.dy));
    expect(find.textContaining('Current'), findsOneWidget);
    expect(find.textContaining('Original'), findsOneWidget);
  });

  /// The composer's "Timer and secure" sheet, open.
  Future<void> openOptions(WidgetTester tester) async {
    await tester.tap(find.byTooltip('Timer and secure'));
    await settle(tester);
    await tester.pump(const Duration(milliseconds: 400));
  }

  testWidgets('decision 222: the composer\'s timer sends one timed message, '
      'then turns itself off', (tester) async {
    await pumpChat(tester);
    expect(find.byTooltip('Timer and secure'), findsNothing,
        reason: 'the camera has the spot while there is nothing typed');
    await tester.enterText(find.byType(TextField), 'OTP 1234');
    await settle(tester);
    await openOptions(tester);
    expect(find.text('1 day'), findsOneWidget);
    await tester.tap(find.text('5 minutes'));
    await settle(tester);
    await tester.ensureVisible(find.text('Done'));
    await tester.tap(find.text('Done'));
    await settle(tester);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Disappears 5 minutes after sending'), findsOneWidget);

    final opsBefore = (await ops(tester)).length;
    await tester.tap(find.byIcon(Icons.send_rounded));
    await until(
        tester,
        () async =>
            (await ops(tester)).length > opsBefore &&
            find.text('Disappears 5 minutes after sending').evaluate().isEmpty &&
            find.byIcon(Icons.timer_outlined).evaluate().length == 1);
    final sent = (await ops(tester)).skip(opsBefore).single;
    expect(_payload(sent).timerSec, 300);
    expect(find.text('Disappears 5 minutes after sending'), findsNothing);
    expect(find.byIcon(Icons.timer_outlined), findsOneWidget,
        reason: 'the bubble wears the timer; the composer is back to the '
            'camera');
  });

  group('secure messages (decision 222)', () {
    const channel = MethodChannel('vartalap/secure');
    late List<String> calls;
    var lockSet = true;

    /// SecureScreen.kt, as the phone answers it; every call recorded.
    void phone(WidgetTester tester, {bool lock = true}) {
      calls = [];
      lockSet = lock;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel,
          (call) async {
        calls.add('${call.method}:${call.arguments}');
        return switch (call.method) {
          'lockSet' => lockSet,
          'unlock' => true,
          'lockSettings' => true,
          _ => null,
        };
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null));
    }

    Future<void> inboundSecret(SealedSecret sealed) => store.applyInboundMessage(
          localUserId: localUserId,
          channelId: channelId,
          opId: 'seed-secret',
          messageId: mMine2,
          senderUserId: peerUserId,
          body: null,
          contentType: kSecureType,
          attachments: null,
          forwardSource: null,
          replyToMessageId: null,
          clientTimestampMs: _seedBase + 5,
          serverTimestampMs: _seedBase + 5,
          nowMs: _seedBase + 5,
          secure: Uint8List.fromList(pb.ChatPayload(
                  secureBox: sealed.box, secureKey: sealed.key)
              .writeToBuffer()),
        );

    testWidgets('sent secure with the screen lock: the payload carries the '
        'box and key, the bubble never the secret', (tester) async {
      await pumpChat(tester);
      phone(tester);
      await tester.enterText(find.byType(TextField), 'PIN 9876');
      await settle(tester);
      await openOptions(tester);
      await tester.tap(find.text('Secure message'));
      await settle(tester);
      await tester.ensureVisible(find.text('Done'));
    await tester.tap(find.text('Done'));
      await settle(tester);
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('Secure: opens with their screen lock'), findsOneWidget);

      final opsBefore = (await ops(tester)).length;
      await tester.tap(find.byIcon(Icons.send_rounded));
      await until(
          tester,
          () async =>
              (await ops(tester)).length > opsBefore &&
              find.text('Unlock with your phone lock').evaluate().isNotEmpty);
      final p = _payload((await ops(tester)).skip(opsBefore).single);
      expect([p.contentType, p.hasBody(), p.secureKey.length],
          [kSecureType, false, 32]);
      expect(find.text('Secure message'), findsOneWidget);
      expect(find.text('Unlock with your phone lock'), findsOneWidget);
      expect(find.textContaining('9876'), findsNothing);
    });

    testWidgets('a title, typed under "Visible without unlocking", travels '
        'beside the box and heads the card; no Copy or Edit', (tester) async {
      await pumpChat(tester);
      phone(tester);
      await tester.enterText(find.byType(TextField), 'PIN 9876');
      await settle(tester);
      await openOptions(tester);
      await tester.tap(find.text('Secure message'));
      await settle(tester);
      expect(find.text('Visible without unlocking'), findsOneWidget);
      await tester.enterText(
          find.widgetWithText(TextField, 'Title (optional)'), 'Bank OTP');
      await settle(tester);
      await tester.ensureVisible(find.text('Done'));
      await tester.tap(find.text('Done'));
      await settle(tester);
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('Secure "Bank OTP": opens with their screen lock'),
          findsOneWidget);

      final opsBefore = (await ops(tester)).length;
      await tester.tap(find.byIcon(Icons.send_rounded));
      await until(
          tester,
          () async =>
              (await ops(tester)).length > opsBefore &&
              find.text('Bank OTP').evaluate().isNotEmpty);
      final p = _payload((await ops(tester)).skip(opsBefore).single);
      expect([p.hasBody(), p.secureTitle], [false, 'Bank OTP']);
      expect(find.text('Bank OTP'), findsOneWidget);
      expect(find.text('Unlock with your phone lock'), findsOneWidget);
      expect(find.textContaining('9876'), findsNothing);

      await longPress(tester, 'Bank OTP');
      final items = await moreItems(tester);
      expect(items, isNot(contains('Copy')));
      expect(items, isNot(contains('Edit')));
    });

    testWidgets('a phone with no screen lock offers the password way only',
        (tester) async {
      await pumpChat(tester);
      phone(tester, lock: false);
      await tester.enterText(find.byType(TextField), 'wifi pass');
      await settle(tester);
      await openOptions(tester);
      await tester.tap(find.text('Secure message'));
      await settle(tester);
      expect(
          tester
              .widget<ListTile>(find.ancestor(
                  of: find.text('Opens with their screen lock'),
                  matching: find.byType(ListTile)))
              .enabled,
          isFalse);
      expect(tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
          isNull,
          reason: 'no password yet');
      await tester.enterText(
          find.widgetWithText(TextField, 'Password'), 'tulip');
      await settle(tester);
      await tester.ensureVisible(find.text('Done'));
    await tester.tap(find.text('Done'));
      await settle(tester);
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('Secure: opens with your password'), findsOneWidget);
    });

    testWidgets('tapping one opens it past the screen lock, screenshots '
        'blocked, for 30 seconds; a copy leaves the clipboard a minute '
        'later', (tester) async {
      final clipboard = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          clipboard.add((call.arguments as Map)['text'] as String);
        }
        if (call.method == 'Clipboard.getData') {
          return {'text': clipboard.lastOrNull};
        }
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null));
      await pumpChat(tester,
          seed: () => inboundSecret(sealSecret('OTP 555666')));
      phone(tester);

      await tester.tap(find.text('View'));
      await settle(tester);
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('OTP 555666'), findsOneWidget);
      expect(calls, containsAllInOrder(['unlock:Open secure message', 'noCapture:true']));

      await tester.tap(find.text('Copy'));
      await tester.pump();
      expect(clipboard, ['OTP 555666']);

      await tester.pump(const Duration(seconds: 30));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('OTP 555666'), findsNothing);
      expect(calls.last, 'noCapture:false');
      expect(find.text('Secure message'), findsOneWidget,
          reason: 'hidden again, it is the card it was');
      expect(find.text('View'), findsOneWidget);

      await tester.pump(const Duration(seconds: 31));
      await settle(tester);
      expect(clipboard.last, '', reason: 'cleared a minute after the copy');
    });

    testWidgets('no screen lock on this phone: asked to set one', (tester) async {
      await pumpChat(tester,
          seed: () => inboundSecret(sealSecret('OTP 555666')));
      phone(tester, lock: false);
      await tester.tap(find.text('View'));
      await settle(tester);
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('Set a screen lock'), findsOneWidget);
      await tester.tap(find.text('Open settings'));
      await settle(tester);
      expect(calls, contains('lockSettings:null'));
      expect(find.text('OTP 555666'), findsNothing);
    });

    testWidgets('a password one opens only with its password', (tester) async {
      await pumpChat(tester, seed: () async {
        await inboundSecret(sealSecret('code 1985', password: 'tulip'));
      });
      phone(tester);
      expect(find.text('Enter the password'), findsOneWidget);
      await tester.tap(find.text('View'));
      await settle(tester);
      await tester.pump(const Duration(milliseconds: 400));

      /// Argon2id runs on another isolate: real time.
      Future<void> wait(Finder f) async {
        for (var i = 0; i < 60 && f.evaluate().isEmpty; i++) {
          await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 250)));
          await tester.pump();
        }
        await tester.pump(const Duration(milliseconds: 400));
      }

      await tester.enterText(find.byType(TextField).last, 'rose');
      await tester.tap(find.text('Open'));
      await wait(find.text('Wrong password'));
      expect(find.text('Wrong password'), findsOneWidget);

      await tester.enterText(find.byType(TextField).last, 'tulip');
      await tester.tap(find.text('Open'));
      await wait(find.text('code 1985'));
      expect(find.text('code 1985'), findsOneWidget);
      await tester.tap(find.text('Close'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('code 1985'), findsNothing);
      expect(find.text('Enter the password'), findsOneWidget);
    });
  });

  testWidgets('an inbound image attachment renders inline; any other mime '
      'gets a file row', (tester) async {
    await pumpChat(tester);
    // The bubble resolves the attachment url through the asset cache;
    // hand it the bytes instead of a network round-trip.
    AssetCache.instance = FakeAssetCache({'shot.jpg': onePixelPng});
    addTearDown(() => AssetCache.instance = null);
    await tester.runAsync(() async {
      await _insertWithAttachment(store, 'm-img', 'image/jpeg', 'shot.jpg', 3);
      await _insertWithAttachment(store, 'm-doc', 'application/pdf',
          'accounts.pdf', 4);
    });
    await settle(tester);

    expect(
      find.byType(Image),
      findsOneWidget,
      reason: 'An image/* attachment renders as a picture, not a file row.',
    );
    expect(find.text('accounts.pdf'), findsOneWidget);
    expect(find.text('shot.jpg'), findsNothing);
  });

  testWidgets('a video with a thumbnail shows it with a play button and its '
      'length (SYNC_PROTOCOL 25.4)', (tester) async {
    await pumpChat(tester);
    await tester.runAsync(() => _insertWithAttachment(
        store, 'm-video', 'video/mp4', 'clip.mp4', 3,
        durationMs: 75000, contentType: 'video/mp4', thumbnail: onePixelPng));
    await settle(tester);

    expect(find.byType(Image), findsOneWidget);
    expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);
    expect(find.text('01:15'), findsOneWidget);
    expect(find.text('clip.mp4'), findsNothing,
        reason: 'not the document box a video without one gets');
  });

  testWidgets('my own photo going up shows how far it has got', (tester) async {
    await pumpChat(tester);
    const local = '/data/user/0/assets/1/shot.jpg';
    await tester.runAsync(() => store.enqueueLocalMessage(
          message: MessageRow(
            messageId: '0190aaaa-0000-7000-8000-00000000a0f0',
            channelId: channelId,
            authorUserId: localUserId,
            body: null,
            contentType: 'image/jpeg',
            replyToMessageId: null,
            clientTimestampMs: DateTime.now().millisecondsSinceEpoch,
            serverTimestampMs: null,
            state: MessageState.pending,
            stateUpdatedAt: 0,
            isEdited: false,
            lastEditMs: null,
            tombstoned: false,
            tombstonePendingUntil: null,
            attachments: pb.ChatPayload(attachments: [
              pb.Attachment(url: local, mimeType: 'image/jpeg'),
            ]).writeToBuffer(),
          ),
          op: OutboundOpRow(
            opId: 'up-1',
            transport: OpTransport.asset,
            kind: OpKind.assetUpload,
            restMethod: null,
            restPath: null,
            resourceId: 'asset:1',
            payload: const [123, 125],
            status: OpStatus.pending,
            attempts: 0,
            nextRetryAt: DateTime(2100).millisecondsSinceEpoch,
            dispatchedAt: null,
            lastError: null,
            acknowledgedAt: null,
            createdAt: 0,
            targetMessageId: '0190aaaa-0000-7000-8000-00000000a0f0',
            targetChannelId: channelId,
          ),
          nowMs: 0,
        ));
    await settle(tester);
    double? ring() => tester
        .widget<CircularProgressIndicator>(find.byWidgetPredicate((w) =>
            w is CircularProgressIndicator && w.semanticsLabel == 'Sending'))
        .value;
    expect(ring(), isNull, reason: 'queued: it spins');

    chat.assets.reportUpload(local, 0.42);
    await tester.pump();
    expect(ring(), 0.42);
  });

  testWidgets('an event takes Going / Not going and shows the count '
      '(decision 134)', (tester) async {
    final ics = EventInfo(
      title: 'Diwali dinner',
      start: DateTime.now().add(const Duration(days: 3)),
      location: '',
      description: '',
    ).toIcs(uid: 'e@vartalap', stamp: DateTime(2026));
    await pumpChat(tester,
        seed: () => _insert(store, mPeer2, peerUserId, ics, 3,
            contentType: kEventType));
    expect(find.text('Diwali dinner'), findsOneWidget);
    await tester.tap(find.text('Going'));
    await settle(tester);
    await until(tester, () async => find.text('✓ Going').evaluate().isNotEmpty);

    expect(find.text('✓ Going'), findsOneWidget);
    expect(find.text('1 going'), findsOneWidget);
    final op = (await ops(tester)).last;
    expect(_payload(op).type, pb.ChatPayloadType.TYPE_EVENT_RSVP);
    expect(_payload(op).eventRsvp, pb.EventRsvp.EVENT_RSVP_GOING);
  });

  group('location request (SYNC_PROTOCOL §21.6)', () {
    setUp(() {
      // Location access: refused, so the screens ask for nothing more.
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const permissions =
          MethodChannel('flutter.baseflow.com/permissions/methods');
      messenger.setMockMethodCallHandler(
          permissions, (call) async => <int, int>{});
      addTearDown(() => messenger.setMockMethodCallHandler(permissions, null));
    });

    Future<void> beat(WidgetTester tester) async {
      await settle(tester);
      await tester.pump(const Duration(milliseconds: 400));
    }

    testWidgets("a live one's Share goes straight to how long",
        (tester) async {
      await pumpChat(tester,
          seed: () => _insert(store, mPeer2, peerUserId,
              locationRequestBody(live: true), 3,
              contentType: kLiveLocationRequestType));
      expect(find.text('Peer asked for your live location'), findsOneWidget);
      await tester.tap(find.text('Share live location'));
      await beat(tester);
      expect(find.text('Share live location for'), findsOneWidget);
      expect(find.text('1 hour'), findsOneWidget);
    });

    testWidgets("a current one's Share opens Send location, without asking "
        'back', (tester) async {
      await pumpChat(tester,
          seed: () => _insert(store, mPeer2, peerUserId,
              locationRequestBody(live: false), 3,
              contentType: kLocationRequestType));
      await tester.tap(find.text('Share location'));
      await beat(tester);
      expect(find.byType(SendLocationScreen), findsOneWidget);
      expect(find.text('Send your current location'), findsOneWidget);
      expect(find.text('Request location'), findsNothing);
    });

    testWidgets('Attach › Location › Request location sends the request',
        (tester) async {
      await pumpChat(tester);
      await tester.tap(find.byTooltip('Attach'));
      await beat(tester);
      await tester.tap(find.text('Location'));
      await beat(tester);
      await tester.tap(find.text('Request location'));
      await beat(tester);
      await tester.tap(find.text('Live location'));
      await beat(tester);
      await until(tester, () async => (await ops(tester)).isNotEmpty);

      final sent = _payload((await ops(tester)).last);
      expect(sent.type, pb.ChatPayloadType.TYPE_MESSAGE_CREATE);
      expect(sent.contentType, kLiveLocationRequestType);
      expect(sent.body, '📍 Asked for your live location',
          reason: 'what an older build shows');
      final mine = find.text('You asked for their live location');
      await until(tester, () async => mine.evaluate().isNotEmpty);
      expect(mine, findsOneWidget);
      expect(find.text('Share live location'), findsNothing);
    });
  });

  testWidgets('an inbound voice note shows a play button and its length',
      (tester) async {
    await pumpChat(tester);
    await tester.runAsync(() => _insertWithAttachment(
        store, 'm-voice', 'audio/mp4', 'voice.m4a', 3,
        durationMs: 7000, contentType: kVoiceNoteType));
    await settle(tester);

    expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);
    expect(
      find.text('00:07'),
      findsOneWidget,
      reason: 'Idle, the bubble shows the length the sender recorded.',
    );
    expect(find.text('voice.m4a'), findsNothing);
    expect(find.byIcon(Icons.headphones), findsNothing);
  });

  testWidgets('an audio file plays inline under its name',
      (tester) async {
    await pumpChat(tester);
    await tester.runAsync(() => _insertWithAttachment(
        store, 'm-song', 'audio/mpeg', 'song.mp3', 3,
        durationMs: 185000, contentType: 'audio/mpeg'));
    await settle(tester);

    expect(find.byIcon(Icons.headphones), findsOneWidget);
    expect(find.text('song.mp3'), findsOneWidget);
    expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);
    expect(find.text('03:05'), findsOneWidget);
  });

  testWidgets('a message that has not decrypted yet reads "Waiting for this '
      'message" and offers no reply (decision 188)', (tester) async {
    await pumpChat(tester, seed: () async {
      await store.applyInboundMessage(
        localUserId: localUserId,
        channelId: channelId,
        opId: 'op-lost',
        messageId: undecryptedMessageId(peerUserId, 'op-lost'),
        senderUserId: peerUserId,
        body: null,
        contentType: kUndecryptedType,
        attachments: null,
        forwardSource: null,
        replyToMessageId: null,
        clientTimestampMs: 3,
        serverTimestampMs: 3,
        nowMs: 3,
      );
    });
    expect(find.textContaining('Waiting for this message. This may take a while.'),
        findsOneWidget);
    await tester.longPress(find.textContaining('Waiting for this message'));
    await settle(tester);
    expect(find.byTooltip('Reply'), findsNothing);
  });

  group('read only once the user can see it', () {
    Future<int> unread(WidgetTester tester) => q(tester,
        () async => (await store.fetchChannel(channelId))!.unreadCount);

    void lifecycle(WidgetTester tester, List<AppLifecycleState> states) {
      for (final s in states) {
        tester.binding.handleAppLifecycleStateChanged(s);
      }
    }

    testWidgets('a message that lands in the background waits for the '
        'app to come back', (tester) async {
      await pumpChat(tester);
      expect(await unread(tester), 0, reason: 'Opening the chat read it.');

      lifecycle(tester, const [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]);
      await tester.runAsync(
          () => _insert(store, 'm-away', peerUserId, 'while away', 3));
      await settle(tester);
      expect(await unread(tester), 1);

      lifecycle(tester, const [
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]);
      await settle(tester);
      expect(await unread(tester), 0);
    });

    testWidgets('a message that lands under another screen waits for it '
        'to close', (tester) async {
      await pumpChat(tester);
      final nav = Navigator.of(tester.element(find.byType(ChatScreen)));
      unawaited(nav.push(MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('Chat info')))));
      await settle(tester);
      await tester.pump(const Duration(milliseconds: 500));

      await tester.runAsync(
          () => _insert(store, 'm-under', peerUserId, 'under it', 3));
      await settle(tester);
      expect(await unread(tester), 1);

      nav.pop();
      await settle(tester);
      await tester.pump(const Duration(milliseconds: 500));
      await settle(tester);
      expect(await unread(tester), 0);
    });
  });

  testWidgets('the send button is a mic until there is something to send',
      (tester) async {
    await pumpChat(tester);
    expect(find.byIcon(Icons.mic), findsOneWidget);
    expect(find.byIcon(Icons.send_rounded), findsNothing);

    await tester.enterText(find.byType(TextField), 'hello');
    await tester.pump();
    expect(find.byIcon(Icons.send_rounded), findsOneWidget);
    expect(find.byIcon(Icons.mic), findsNothing);

    await tester.enterText(find.byType(TextField), '   ');
    await tester.pump();
    expect(
      find.byIcon(Icons.mic),
      findsOneWidget,
      reason: 'Whitespace sends nothing, so it is still a mic.',
    );
  });

  testWidgets('a very long text shows its start and "Read more", which '
      'opens it in place; a search shows it whole', (tester) async {
    final long = [for (var i = 0; i < 150; i++) 'word$i'].join(' ');
    await pumpChat(tester,
        seed: () => _insert(store, 'm-long', peerUserId, long, 3));
    final inList = find.descendant(
        of: find.byType(ListView), matching: find.textContaining('word149'));
    expect(find.text('Read more'), findsOneWidget);
    expect(find.textContaining('word0 word1 '), findsOneWidget);
    expect(inList, findsNothing);
    expect(find.textContaining('their message'), findsOneWidget,
        reason: 'A short text is never cut.');

    await tester.tap(find.text('Read more'));
    await tester.pump();
    expect(find.text('Read more'), findsNothing);
    expect(inList, findsOneWidget);
  });

  testWidgets('a long text found by search is shown whole', (tester) async {
    final long = [for (var i = 0; i < 150; i++) 'word$i'].join(' ');
    await pumpChat(tester,
        seed: () => _insert(store, 'm-long', peerUserId, long, 3));
    await tester.tap(find.byTooltip('More options'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('Search'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.enterText(
        find.descendant(
            of: find.byType(AppBar), matching: find.byType(EditableText)),
        'word149');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await settle(tester);
    await tester.pump(const Duration(seconds: 2));
    expect(find.text('Read more'), findsNothing);
    expect(
        find.descendant(
            of: find.byType(ListView),
            matching: find.textContaining('word149')),
        findsOneWidget);
  });

  testWidgets('the attach sheet is compact: four to a row, as tall as its '
      'two rows', (tester) async {
    await pumpChat(tester, kind: 'group', seed: joinGroup);
    await tester.tap(find.byTooltip('Attach'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    for (final label in [
      'Camera',
      'Gallery',
      'Document',
      'Audio',
      'Contact',
      'Location',
      'Event',
      'Album',
    ]) {
      expect(find.text(label), findsOneWidget);
    }
    expect(tester.getTopLeft(find.text('Audio')).dy,
        tester.getTopLeft(find.text('Camera')).dy,
        reason: 'four to a row');
    expect(tester.getSize(find.byType(GridView)).height, lessThan(240));
  });

  testWidgets('Attach › Album: New album asks its name; Add to an album '
      "opens the chat's albums", (tester) async {
    await pumpChat(tester, kind: 'group', seed: joinGroup);
    Future<void> album(String choice) async {
      await tester.tap(find.byTooltip('Attach'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text('Album'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text(choice));
      await settle(tester);
      await tester.pump(const Duration(milliseconds: 400));
    }

    await album('New album');
    expect(find.byType(NewAlbumDialog), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    await album('Add to an album');
    expect(find.byType(AlbumsScreen), findsOneWidget);
  });

  group('emoji panel', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    /// The panel reads its recents behind zero-length timers, which only
    /// a pump that moves the clock runs.
    Future<void> load(WidgetTester tester) async {
      for (var i = 0; i < 3; i++) {
        await settle(tester);
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    testWidgets('the smiley swaps the keyboard for the panel; an emoji lands '
        'at the cursor and is kept as recent; back and the keyboard icon '
        'close it', (tester) async {
      await pumpChat(tester);
      final input = tester.widget<TextField>(find.byType(TextField));
      await tester.tap(find.byType(TextField));
      await tester.enterText(find.byType(TextField), 'ab');
      input.controller!.selection = const TextSelection.collapsed(offset: 1);
      await tester.pump();
      expect(tester.testTextInput.isVisible, isTrue);

      await tester.tap(find.byTooltip('Emoji'));
      await load(tester);
      expect(tester.testTextInput.isVisible, isFalse);
      expect(find.byType(EmojiPicker), findsOneWidget);
      expect(find.byTooltip('Keyboard'), findsOneWidget);
      expect(find.text('Emoji you use will show here'), findsOneWidget);

      await tester.tap(find.byIcon(Icons.tag_faces));
      await tester.pump(const Duration(milliseconds: 600));
      await tester.tap(find.text('\u{1F600}').first);
      await load(tester);
      expect(input.controller!.text, 'a\u{1F600}b');
      final prefs = await q(tester, SharedPreferences.getInstance);
      expect(prefs.getString('recent'), contains('\u{1F600}'));
      // The panel's tab bar finishes moving (the package leaves its
      // ticker running if it is closed mid-move).
      await tester.pump(const Duration(milliseconds: 500));

      // Back closes the panel, not the chat.
      await tester.binding.handlePopRoute();
      await tester.pump();
      expect(find.byType(EmojiPicker), findsNothing);
      expect(find.byTooltip('Emoji'), findsOneWidget);
      expect(find.byType(ChatScreen), findsOneWidget);

      await tester.tap(find.byTooltip('Emoji'));
      await load(tester);
      await tester.tap(find.byTooltip('Keyboard'));
      await tester.pump();
      expect(find.byType(EmojiPicker), findsNothing);
      expect(tester.testTextInput.isVisible, isTrue);
      await tester.pump(const Duration(milliseconds: 400));
    });

    testWidgets('a tap on the field brings the keyboard back over the panel',
        (tester) async {
      await pumpChat(tester);
      await tester.tap(find.byTooltip('Emoji'));
      await load(tester);
      expect(find.byType(EmojiPicker), findsOneWidget);
      await tester.tap(find.byType(TextField));
      await tester.pump();
      expect(find.byType(EmojiPicker), findsNothing);
      expect(tester.testTextInput.isVisible, isTrue);
      await tester.pump(const Duration(milliseconds: 400));
    });
  });

  group('the chat menu', () {
    /// The open menu's items.
    List<String> shown(WidgetTester tester) => [
          for (final e in find
              .descendant(
                  of: find.byType(PopupMenuItem<VoidCallback>),
                  matching: find.byType(Text))
              .evaluate())
            (e.widget as Text).data!,
        ];

    Future<List<String>> menu(WidgetTester tester) async {
      await tester.tap(find.byTooltip('More options'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      return shown(tester);
    }

    Future<void> pick(WidgetTester tester, String label) async {
      await tester.tap(find.text(label).last);
      await settle(tester);
      await tester.pump(const Duration(milliseconds: 400));
    }

    Future<void> members(List<(String, String)> roles) async {
      for (final (user, role) in roles) {
        await store.insertChannelMember(
            channelId: channelId, userId: user, role: role, joinedAt: 1);
      }
    }

    testWidgets('a 1:1 chat: View contact, Search, Media, Albums, Mute, Add '
        'to label; More holds Report, Block and Clear chat', (tester) async {
      await pumpChat(tester, seed: () async {
        await members([(localUserId, 'member'), (peerUserId, 'member')]);
        await store.setConnection(peerUserId, connected: true);
      });
      expect(find.byIcon(Icons.search), findsNothing,
          reason: 'Search is in the menu, for 1:1 chats and groups alike');
      expect(await menu(tester), [
        'View contact',
        'Search',
        'Media, links and docs',
        'Albums',
        'Mute notifications',
        'Add to label',
        'More',
      ]);
      await pick(tester, 'More');
      expect(shown(tester), ['Report', 'Block', 'Clear chat']);

      await pick(tester, 'Clear chat');
      expect(find.text('Clear history?'), findsOneWidget);
      await tester.tap(find.text('Clear'));
      await untilGone(tester, find.textContaining('their message'));
      expect(find.text('No messages yet'), findsOneWidget);
    });

    testWidgets('a 1:1 chat whose other person is not known yet offers no '
        'Albums, label, Report or Block', (tester) async {
      await pumpChat(tester);
      expect(await menu(tester), [
        'View contact',
        'Search',
        'Media, links and docs',
        'Mute notifications',
        'More',
      ]);
      await pick(tester, 'More');
      expect(shown(tester), ['Clear chat']);
    });

    testWidgets('a group: Group info, Group media, Search, Albums, Mute; '
        "More holds Exit group and Clear chat; its owner's exit names who "
        'takes over', (tester) async {
      await pumpChat(tester,
          kind: 'group',
          seed: () => members([(localUserId, 'owner'), (peerUserId, 'admin')]));
      expect(await menu(tester), [
        'Group info',
        'Group media',
        'Search',
        'Albums',
        'Mute notifications',
        'More',
      ]);
      await pick(tester, 'More');
      expect(shown(tester), ['Exit group', 'Clear chat']);

      final opsBefore = (await ops(tester)).length;
      await pick(tester, 'Exit group');
      expect(find.textContaining('will become the owner'), findsOneWidget);
      await tester.tap(find.text('Exit group').last);
      await until(
          tester,
          () async =>
              find.textContaining('no longer a member').evaluate().isNotEmpty);
      expect(find.textContaining('no longer a member'), findsOneWidget);
      expect((await ops(tester)).length, opsBefore + 1);

      await menu(tester);
      await pick(tester, 'More');
      expect(shown(tester), ['Clear chat']);
    });

    testWidgets('Mute notifications picks a length; then Unmute is one tap',
        (tester) async {
      await pumpChat(tester);
      Future<int?> mutedUntil() async =>
          (await q(tester, () => store.fetchChannel(channelId)))?.mutedUntilMs;
      await menu(tester);
      await pick(tester, 'Mute notifications');
      await tester.tap(find.text('Always'));
      await tester.pump();
      await tester.tap(find.text('Save'));
      await settle(tester);
      await tester.pump(const Duration(milliseconds: 400));
      expect(await mutedUntil(), kMuteAlways);

      expect(await menu(tester), contains('Unmute notifications'));
      await pick(tester, 'Unmute notifications');
      expect(await mutedUntil(), isNull);
      expect(await menu(tester), contains('Mute notifications'));
    });

    testWidgets('Search opens the search bar; Group info its screen',
        (tester) async {
      await pumpChat(tester, kind: 'group', seed: joinGroup);
      await menu(tester);
      await pick(tester, 'Search');
      expect(find.text('Search…'), findsOneWidget);
      await tester.tap(find.byTooltip('Back'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      await menu(tester);
      await pick(tester, 'Group info');
      expect(find.text('Group info'), findsOneWidget);
      // Its store reads finish before the test does.
      for (var i = 0; i < 5; i++) {
        await settle(tester);
      }
    });

    testWidgets("Albums opens the chat's albums", (tester) async {
      await pumpChat(tester, kind: 'group', seed: joinGroup);
      await menu(tester);
      await pick(tester, 'Albums');
      expect(find.byType(AlbumsScreen), findsOneWidget);
    });
  });

  group('in-chat search', () {
    final searchField = find.descendant(
        of: find.byType(AppBar), matching: find.byType(EditableText));
    final up = find.widgetWithIcon(IconButton, Icons.keyboard_arrow_up);
    final down = find.widgetWithIcon(IconButton, Icons.keyboard_arrow_down);
    bool enabled(WidgetTester tester, Finder button) =>
        tester.widget<IconButton>(button).onPressed != null;

    /// The marked runs inside [body]'s bubble.
    List<String> marked(WidgetTester tester, String body) {
      final out = <String>[];
      tester.widget<Text>(find.textContaining(body)).textSpan!.visitChildren(
        (s) {
          if (s is TextSpan && s.style?.backgroundColor != null) {
            out.add(s.text!);
          }
          return true;
        },
      );
      return out;
    }

    /// The current hit flashes its row.
    bool flashed(WidgetTester tester, String body) {
      final row = tester.widget<AnimatedContainer>(find
          .ancestor(
              of: find.textContaining(body),
              matching: find.byType(AnimatedContainer))
          .first);
      return (row.decoration as BoxDecoration?)?.color != Colors.transparent;
    }

    /// A jump pages through frames and, past the loaded page, the store.
    /// Bare frames first: on a phone the jump reaches the end of the page
    /// before the store has the next one.
    Future<void> jumped(WidgetTester tester, String to) async {
      for (var i = 0; i < 10; i++) {
        await tester.pump();
      }
      // Real store reads in between: wait for the landing, not a fixed
      // count, or a loaded machine runs out of frames first.
      bool landed() =>
          find.textContaining(to).hitTestable().evaluate().isNotEmpty &&
          flashed(tester, to);
      for (var i = 0; i < 6 || (i < 40 && !landed()); i++) {
        await settle(tester);
      }
      await tester.pump(const Duration(milliseconds: 400));
    }

    Future<void> openSearch(WidgetTester tester) async {
      await tester.tap(find.byTooltip('More options'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text('Search'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
    }

    testWidgets('the search icon turns the app bar into a search field; '
        'back brings the bar back and leaves the composer alone',
        (tester) async {
      await pumpChat(tester);
      await tester.tap(find.byType(TextField)); // the composer
      await tester.pump();
      expect(tester.testTextInput.isVisible, isTrue);

      await openSearch(tester);
      expect(find.text('Search…'), findsOneWidget);
      expect(find.byTooltip('More options'), findsNothing);
      expect(up, findsOneWidget);
      expect(down, findsOneWidget);
      expect(tester.widget<EditableText>(searchField).focusNode.hasFocus,
          isTrue);
      expect(find.textContaining('their message'), findsOneWidget,
          reason: 'The chat stays underneath.');

      await tester.tap(find.byTooltip('Back'));
      await tester.pump();
      expect(find.byTooltip('More options'), findsOneWidget);
      expect(find.text('Search…'), findsNothing);
      expect(
        tester.widget<EditableText>(find.byType(EditableText)).focusNode
            .hasFocus,
        isFalse,
        reason: 'Focus must not fall back to the composer: that pops the '
            'keyboard on the way out of search.',
      );
      expect(tester.testTextInput.isVisible, isFalse);

      // System back leaves search too, not the chat.
      await openSearch(tester);
      await tester.binding.handlePopRoute();
      await tester.pump();
      expect(find.byTooltip('More options'), findsOneWidget);
      expect(find.text('Search…'), findsNothing);
    });

    testWidgets('a search jumps to the newest hit and marks every hit; the '
        'arrows walk older and newer, past the loaded page, and stop at '
        'the ends', (tester) async {
      await pumpChat(tester);
      await tester.runAsync(() async {
        await _insert(store, 'm-a1', peerUserId, 'an apple a day', 3);
        // More than a page between the oldest hit and the rest.
        for (var i = 4; i < 64; i++) {
          await _insert(store, 'm-f$i', peerUserId, 'filler $i', i);
        }
        // A card's body is not its words.
        await _insert(store, 'm-card', peerUserId,
            'BEGIN:VCARD\nVERSION:3.0\nFN:Apple Seed\nEND:VCARD', 64,
            contentType: 'text/vcard');
        await _insert(store, 'm-a2', localUserId, 'APPLE pie', 65);
        await _insert(store, 'm-a3', peerUserId, 'apple tart', 66);
      });
      await settle(tester);

      await openSearch(tester);
      await tester.enterText(searchField, 'apple');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await jumped(tester, 'apple tart');

      expect(flashed(tester, 'apple tart'), isTrue);
      expect(marked(tester, 'apple tart'), ['apple']);
      expect(marked(tester, 'APPLE pie'), ['APPLE']);
      expect(marked(tester, 'filler 63'), isEmpty);
      expect(enabled(tester, down), isFalse);
      expect(enabled(tester, up), isTrue);

      await tester.tap(up);
      await jumped(tester, 'APPLE pie');
      expect(flashed(tester, 'APPLE pie'), isTrue);
      expect(enabled(tester, down), isTrue);

      await tester.tap(up);
      await jumped(tester, 'an apple a day');
      expect(find.textContaining('an apple a day').hitTestable(),
          findsOneWidget,
          reason: 'Jumping grows the window to a hit outside it.');
      expect(flashed(tester, 'an apple a day'), isTrue);
      expect(enabled(tester, up), isFalse,
          reason: 'Three hits: the card does not count.');

      await tester.tap(down);
      await jumped(tester, 'APPLE pie');
      expect(find.textContaining('APPLE pie').hitTestable(), findsOneWidget);
      await tester.tap(down);
      await jumped(tester, 'apple tart');
      expect(flashed(tester, 'apple tart'), isTrue);
      expect(enabled(tester, down), isFalse);

      await tester.tap(find.byTooltip('Back'));
      await tester.pump();
      expect(marked(tester, 'apple tart'), isEmpty);
      expect(flashed(tester, 'apple tart'), isFalse);
    });

    testWidgets('opened at a message from outside, the chat pages back to '
        'it and flashes it', (tester) async {
      await pumpChat(
        tester,
        initialMessageId: 'm-old',
        seed: () async {
          await _insert(store, 'm-old', peerUserId, 'way back', 3);
          for (var i = 4; i < 64; i++) {
            await _insert(store, 'm-f$i', peerUserId, 'filler $i', i);
          }
        },
      );
      await jumped(tester, 'way back');
      expect(find.textContaining('way back').hitTestable(), findsOneWidget);
      expect(flashed(tester, 'way back'), isTrue);
    });

    testWidgets(
        'a hit thousands of messages back opens the chat around it; it '
        'loads on towards both ends, and a button goes back to the newest',
        (tester) async {
      await pumpChat(tester);
      await tester.runAsync(() => store.importMessages(channelId, [
            for (var i = 0; i < 5000; i++)
              MessageRow(
                messageId: 'i-${'$i'.padLeft(5, '0')}',
                channelId: channelId,
                authorUserId: i.isEven ? peerUserId : localUserId,
                body: i == 1000 ? 'the needle' : 'hay no $i',
                contentType: 'text/plain',
                replyToMessageId: null,
                clientTimestampMs: i - 10000,
                serverTimestampMs: i - 10000,
                state: MessageState.imported,
                stateUpdatedAt: 1,
                isEdited: false,
                lastEditMs: null,
                tombstoned: false,
                tombstonePendingUntil: null,
              ),
          ]));
      await settle(tester);
      await openSearch(tester);
      await tester.enterText(searchField, 'needle');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await jumped(tester, 'the needle');
      expect(find.textContaining('the needle').hitTestable(), findsOneWidget);
      expect(find.textContaining('their message'), findsNothing);

      /// The numbers on screen, lowest first.
      List<int> onScreen() => [
            for (final e
                in find.textContaining('hay no ').hitTestable().evaluate())
              int.parse(RegExp(r'hay no (\d+)')
                  .firstMatch((e.widget as Text).textSpan!.toPlainText())![1]!),
          ]..sort();

      // On down past the loaded page (25 newer): each drag carries on from
      // what was on screen, so loading never moves it under the user.
      final list = find.byType(CustomScrollView);
      var seen = onScreen();
      for (var i = 0; i < 12; i++) {
        await tester.drag(list, const Offset(0, -200));
        await settle(tester);
        final now = onScreen();
        expect(now.first, inInclusiveRange(seen.first, seen.last));
        expect(now.last, greaterThan(seen.last));
        seen = now;
      }
      expect(seen.last, greaterThan(1030));
      // and back up, past where it landed
      for (var i = 0; i < 24; i++) {
        await tester.drag(list, const Offset(0, 200));
        await settle(tester);
      }
      expect(onScreen().first, lessThan(970));
      // The same hit again, from far off.
      expect(find.textContaining('the needle').hitTestable(), findsNothing);
      await tester.showKeyboard(searchField);
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await jumped(tester, 'the needle');
      expect(find.textContaining('the needle').hitTestable(), findsOneWidget);

      await tester.tap(find.byTooltip('Newest messages'));
      await settle(tester);
      expect(find.textContaining('their message').hitTestable(),
          findsOneWidget);
      expect(find.byTooltip('Newest messages'), findsNothing);
    });

    testWidgets('typing a query with no hit says so', (tester) async {
      await pumpChat(tester);
      await openSearch(tester);
      await tester.enterText(searchField, 'zebra');
      await tester.pump(const Duration(milliseconds: 400)); // the debounce
      await settle(tester);

      expect(find.text('No results found'), findsOneWidget);
      expect(enabled(tester, up), isFalse);
      expect(enabled(tester, down), isFalse);
    });
  });

  testWidgets('Info on my own message opens Message info; a peer message '
      'has none', (tester) async {
    await pumpChat(tester);
    await longPress(tester, 'their message');
    expect(await moreItems(tester), isNot(contains('Info')));
    await tester.tap(find.byTooltip('Cancel'));
    await tester.pump(const Duration(milliseconds: 400));

    await longPress(tester, 'my own message');
    await more(tester, 'Info');
    await tester.pump(const Duration(milliseconds: 400));
    await settle(tester);
    expect(find.text('Message info'), findsOneWidget);
    expect(find.text('Read'), findsOneWidget);
    expect(find.text('Delivered'), findsOneWidget);
  });

  group('forward (SYNC_PROTOCOL §25)', () {
    const groupId = '0190aaaa-0000-7000-8000-0000000000c1';
    const stranger = 'ccccccccc';

    /// A group we are in, a connection, and someone not connected.
    Future<void> seedTargets() async {
      await store.insertChannel(
        channelId: groupId,
        kind: 'group',
        ownerUserId: localUserId,
        createdAt: 1000,
        name: 'Family',
      );
      await store.insertChannelMember(
          channelId: groupId, userId: localUserId, role: 'owner', joinedAt: 1);
      for (final (id, name) in [(peerUserId, 'peer'), (stranger, 'nobody')]) {
        await store.upsertContact(userId: id, username: name, nowMs: 1);
      }
      // the server's snapshot has landed: before it, everyone counts
      await store.replaceConnections(
          connected: [peerUserId], blocked: [], invites: []);
    }

    testWidgets(
        'Forward picks a chat, sends TYPE_MESSAGE_FORWARD there and opens it',
        (tester) async {
      await pumpChat(tester, seed: seedTargets);
      await longPress(tester, 'their message');
      await tester.tap(find.byTooltip('Forward'));
      await settle(tester);

      expect(find.text('Forward to…'), findsOneWidget);
      expect(find.text('Family'), findsOneWidget);
      expect(find.text('@peer'), findsOneWidget);
      expect(find.text('@nobody'), findsNothing,
          reason: 'decision 219: only connections and groups');

      await tester.enterText(find.widgetWithText(TextField, 'Search'), 'fam');
      await settle(tester);
      expect(find.text('@peer'), findsNothing);
      await tester.tap(find.text('Family'));
      await settle(tester);
      await tester.pump(const Duration(milliseconds: 400)); // the FAB
      await tester.tap(find.byTooltip('Send'));
      await settle(tester);
      await tester.pump(const Duration(milliseconds: 400));
      await settle(tester);

      final sent = [
        for (final op in await ops(tester))
          if (op['resource_id'] == groupId) _payload(op),
      ];
      expect(sent.single.type, pb.ChatPayloadType.TYPE_MESSAGE_FORWARD);
      expect(sent.single.body, 'their message');
      expect(sent.single.forwardSource.forwardCount, 1);
      // The group's chat replaced this one, the forward in it.
      for (var i = 0; i < 3; i++) {
        await tester.pump(const Duration(milliseconds: 400));
        await settle(tester);
      }
      expect(find.byType(ChatScreen), findsOneWidget);
      expect(find.text('Forwarded'), findsOneWidget);
      expect(find.textContaining('their message'), findsOneWidget);
    });

    testWidgets('a timed or deleted message offers no Forward',
        (tester) async {
      await pumpChat(tester, seed: () async {
        await store.applyInboundMessage(
          localUserId: localUserId,
          channelId: channelId,
          opId: 'seed-timed',
          messageId: 'm-timed',
          senderUserId: peerUserId,
          body: 'OTP 4321',
          contentType: null,
          attachments: null,
          forwardSource: null,
          replyToMessageId: null,
          clientTimestampMs: _seedBase + 3,
          serverTimestampMs: _seedBase + 3,
          nowMs: _seedBase + 3,
          timerSec: 86400,
        );
      });
      await longPress(tester, 'OTP 4321');
      expect(find.byTooltip('Delete'), findsOneWidget);
      expect(find.byTooltip('Forward'), findsNothing);
    });

    testWidgets('a received forward says so; five forwards along, many times',
        (tester) async {
      await pumpChat(tester, seed: () async {
        for (final (id, count, seq) in [('m-f1', 1, 3), ('m-f5', 5, 4)]) {
          await store.applyInboundMessage(
            localUserId: localUserId,
            channelId: channelId,
            opId: 'seed-$id',
            messageId: id,
            senderUserId: peerUserId,
            body: 'forwarded $count',
            contentType: null,
            attachments: null,
            forwardSource:
                pb.ForwardSource(forwardCount: count).writeToBuffer(),
            replyToMessageId: null,
            clientTimestampMs: _seedBase + seq,
            serverTimestampMs: _seedBase + seq,
            nowMs: _seedBase + seq,
          );
        }
      });
      expect(find.text('Forwarded'), findsOneWidget);
      expect(find.text('Forwarded many times'), findsOneWidget);
    });
  });

  group('photos and videos sent together are one bubble (WhatsApp)', () {
    // Tall enough that every row of these chats is built.
    void tall(WidgetTester tester) {
      tester.view.physicalSize = const Size(800, 4000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
    }

    /// A row of the chat: a message's own, or a club's (by its oldest).
    Finder row(String id) => find.byKey(ValueKey('swipe-$id'));

    /// Which of [ids] have a row of their own.
    List<String> rows(List<String> ids) => [
          for (final id in ids)
            if (row(id).evaluate().isNotEmpty) id
        ];

    /// A photo in [id]'s row, to press, drag or tap.
    Finder tile(String id) =>
        find.descendant(of: row(id), matching: find.byType(AspectRatio)).first;

    final t0 = _seedBase + 1000; // after the two text seeds
    const sec = 1000;

    testWidgets(
        'four or more from one sender, sent together, are one '
        'bubble; three are not', (tester) async {
      tall(tester);
      final three = <String>[], six = <String>[];
      await pumpChat(tester, seed: () async {
        for (var k = 0; k < 3; k++) {
          three.add(await _media(store, peerUserId, t0 + k * 5 * sec));
        }
        await _insert(store, 'between', localUserId, 'a break',
            t0 + 20 * sec - _seedBase);
        for (var k = 0; k < 6; k++) {
          six.add(await _media(store, peerUserId, t0 + (30 + k * 10) * sec,
              video: k == 1));
        }
      });

      expect(rows(three), three, reason: 'three stay apart');
      expect(rows(six), [six.first],
          reason: 'six are one row, keyed by the oldest');
      expect(find.text('+2'), findsOneWidget,
          reason: 'four tiles show; the fourth says how many more');
      expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget,
          reason: 'a video clubs too, its tile a frame with a play button');
    });

    testWidgets(
        'another sender, over a minute between two, or a new day '
        'breaks a run; a slow upload does not', (tester) async {
      tall(tester);
      final now = DateTime.fromMillisecondsSinceEpoch(_seedBase);
      final midnight =
          DateTime(now.year, now.month, now.day - 1).millisecondsSinceEpoch;
      final other = <String>[], gap = <String>[], slow = <String>[];
      final day = <String>[];
      await pumpChat(tester, seed: () async {
        // Someone else's photo in the middle.
        for (final (k, who) in [
          peerUserId,
          peerUserId,
          localUserId,
          peerUserId,
          peerUserId
        ].indexed) {
          other.add(await _media(store, who, t0 + k * 5 * sec));
        }
        await _insert(
            store, 'b1', localUserId, 'a break', t0 + 30 * sec - _seedBase);
        // 70 seconds between the second and the third.
        for (final at in [40, 50, 120, 130]) {
          gap.add(await _media(store, peerUserId, t0 + at * sec));
        }
        await _insert(
            store, 'b2', localUserId, 'a break', t0 + 140 * sec - _seedBase);
        // Sent two seconds apart, landing 100 seconds apart.
        for (var k = 0; k < 4; k++) {
          slow.add(await _media(store, peerUserId, t0 + (150 + k * 100) * sec,
              sentMs: t0 + (150 + k * 2) * sec));
        }
        // Two before midnight, two after.
        for (final at in [-20, -10, 10, 20]) {
          day.add(await _media(store, peerUserId, midnight + at * sec));
        }
      });

      expect(rows(other), other);
      expect(rows(gap), gap);
      expect(rows(day), day, reason: 'a date chip never splits a bubble');
      expect(rows(slow), [slow.first],
          reason: 'sent together, by when each was sent, not when it landed');
    });

    testWidgets('the tiles are in the order sent, not the order they landed',
        (tester) async {
      tall(tester);
      final ids = <String>[];
      await pumpChat(tester, seed: () async {
        // Picked and sent a second apart; the first landed last.
        for (var k = 0; k < 4; k++) {
          ids.add(await _media(store, peerUserId, t0 + (3 - k) * 10 * sec,
              sentMs: t0 + k * sec));
        }
      });
      final tiles = tester.widgetList(find.byWidgetPredicate(
          (w) => w.runtimeType.toString() == '_AttachmentView'));
      String idOf(Widget w) =>
          ((w as dynamic).attachment.url as String).split('/').last;
      expect([for (final w in tiles) idOf(w)], ids);
    });

    testWidgets(
        'a long-press selects the whole club: a reaction goes on '
        'each, Delete for me takes them all', (tester) async {
      tall(tester);
      final ids = <String>[];
      await pumpChat(tester, seed: () async {
        for (var k = 0; k < 4; k++) {
          ids.add(await _media(store, peerUserId, t0 + k * sec));
        }
      });
      Future<void> press() async {
        await tester.longPress(tile(ids.first));
        await settle(tester);
        await tester.pump(const Duration(milliseconds: 400));
      }

      await press();
      expect(find.text('4'), findsOneWidget);
      expect(find.byTooltip('Reply'), findsOneWidget,
          reason: 'a club replies as its newest');
      expect(find.byTooltip('Forward'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('react-\u{1F44D}')));
      await settle(tester);
      await tester.pump(const Duration(milliseconds: 400));
      final reacted = await q(tester, () => store.db.query('reactions'));
      expect({for (final r in reacted) r['message_id']}, ids.toSet());
      await settle(tester);
      expect(find.text('\u{1F44D} 1'), findsOneWidget,
          reason: 'one thumbs-up from me under the club, not four');

      await press();
      await tester.tap(find.byTooltip('Delete'));
      await settle(tester);
      await tester.tap(find.text('Delete for me'));
      await untilGone(tester, row(ids.first));
      for (final id in ids) {
        expect(await q(tester, () => store.fetchMessage(id)), isNull);
      }
    });

    testWidgets('a swipe on a club replies to its newest; "+2" opens all six',
        (tester) async {
      tall(tester);
      final ids = <String>[];
      await pumpChat(tester, seed: () async {
        for (var k = 0; k < 6; k++) {
          ids.add(await _media(store, peerUserId, t0 + k * sec));
        }
      });

      await tester.drag(tile(ids.first), const Offset(120, 0));
      await settle(tester);
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('📷 Photo'), findsOneWidget, reason: 'quoted');
      await tester.enterText(find.byType(TextField), 'lovely');
      await tester.pump();
      await tester.tap(find.byIcon(Icons.send_rounded));
      await settle(tester);
      final reply =
          (await q(tester, () => store.fetchChannelMessages(channelId))).first;
      expect(reply.body, 'lovely');
      expect(reply.replyToMessageId, ids.last, reason: 'the newest');

      await tester.tap(find.text('+2'));
      await settle(tester);
      // the page transition, so the chat under it is offstage
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('6 photos'), findsOneWidget);
      expect(find.byType(AssetImageView), findsNWidgets(6));
    });

    testWidgets('opened at a photo inside a club, the club is what flashes',
        (tester) async {
      tall(tester);
      final ids = <String>[];
      final middle = _mediaIds.next(nowMs: t0 + 2 * sec);
      await pumpChat(tester, initialMessageId: middle, seed: () async {
        for (var k = 0; k < 4; k++) {
          ids.add(await _media(store, peerUserId, t0 + k * sec,
              id: k == 2 ? middle : null));
        }
      });
      final bubble = tester.widget<AnimatedContainer>(find
          .descendant(
              of: row(ids.first), matching: find.byType(AnimatedContainer))
          .first);
      expect((bubble.decoration as BoxDecoration?)?.color,
          isNot(Colors.transparent));
    });

    testWidgets(
        'Attach › Gallery picks several; each goes as its own '
        'message, in order, the caption with the first, and they club',
        (tester) async {
      tall(tester);
      final tmp = Directory.systemTemp.createTempSync('media_club');
      final dirProvider = AssetCache.dirProvider;
      AssetCache.dirProvider = () async => Directory('${tmp.path}/assets');
      final messenger = tester.binding.defaultBinaryMessenger;
      const picker = MethodChannel('plugins.flutter.io/image_picker');
      const media = MethodChannel('vartalap/media');
      addTearDown(() {
        messenger.setMockMethodCallHandler(picker, null);
        messenger.setMockMethodCallHandler(media, null);
        AssetCache.dirProvider = dirProvider;
        tmp.deleteSync(recursive: true);
      });
      final names = ['a.jpg', 'b.jpg', 'c.jpg', 'd.jpg', 'e.jpg'];
      final picked = [
        for (final n in names)
          (File('${tmp.path}/$n')..writeAsBytesSync(onePixelPng)).path,
      ];
      Map<Object?, Object?>? asked;
      messenger.setMockMethodCallHandler(picker, (call) async {
        asked = call.arguments as Map;
        return call.method == 'pickMedia' ? picked : null;
      });
      // The Android side of preparePhoto (MediaPrep.kt). As the last is
      // made ready, nothing has gone yet: all go out together, so a slow
      // one (a video compressing) can't split the club.
      var prepared = 0;
      int? sentBeforeLast;
      messenger.setMockMethodCallHandler(media, (call) async {
        if (call.method != 'photo') return null;
        if (++prepared == names.length) {
          sentBeforeLast = (await store.fetchChannelMessages(channelId))
              .where((m) => m.attachments != null)
              .length;
        }
        File((call.arguments as Map)['out'] as String)
            .writeAsBytesSync(onePixelPng);
        return [4, 3];
      });
      await pumpChat(tester, kind: 'group', seed: joinGroup);
      // Typed first: it goes along as the caption (WhatsApp).
      await tester.enterText(find.byType(TextField), 'Goa');
      await tester.pump();

      await tester.tap(find.byTooltip('Attach'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text('Gallery'));
      await settle(tester);
      // the page transition, so the chat under it is offstage
      await tester.pump(const Duration(seconds: 1));
      expect(asked?['allowMultiple'], isTrue);
      expect(asked?['limit'], kMaxShareFiles);

      expect(find.widgetWithText(TextField, 'Goa'), findsOneWidget,
          reason: "the preview's caption, from the composer");
      await tester.tap(find.bySemanticsLabel('Send'));
      // Each file is synced to disk before it is queued: real I/O.
      var sent = <MessageRow>[];
      for (var i = 0; i < 30 && sent.length < 5; i++) {
        await settle(tester);
        sent = [
          for (final m
              in (await q(tester, () => store.fetchChannelMessages(channelId)))
                  .reversed)
            if (m.attachments != null) m,
        ];
      }
      expect([
        for (final m in sent)
          pb.ChatPayload.fromBuffer(m.attachments!).attachments.single.filename
      ], names);
      expect([for (final m in sent) m.body], ['Goa', null, null, null, null]);
      await tester.pump(const Duration(seconds: 1)); // the preview's exit
      expect(find.widgetWithText(TextField, 'Goa'), findsNothing,
          reason: 'the composer is empty: its text went as the caption');
      expect(sentBeforeLast, 0, reason: 'every file ready before any goes');

      await settle(tester);
      expect(rows([for (final m in sent) m.messageId]),
          [sent[0].messageId, sent[1].messageId],
          reason: 'the captioned first on its own, the other four one bubble');
      expect(
          find.byWidgetPredicate((w) =>
              w is CircularProgressIndicator && w.semanticsLabel == 'Sending'),
          findsNWidgets(5),
          reason: 'each going up, each with its own ring');
    });
  });
}

Future<void> _insertWithAttachment(
  ChatStore store,
  String messageId,
  String mimeType,
  String filename,
  int seq, {
  int durationMs = 0,
  String contentType = 'text/plain',
  List<int>? thumbnail,
}) =>
    store.applyInboundMessage(
      localUserId: localUserId,
      channelId: channelId,
      opId: 'seed-$messageId',
      messageId: messageId,
      senderUserId: peerUserId,
      body: 'see attached',
      contentType: contentType,
      // Exactly the shape InboundReceiver stores: a ChatPayload whose
      // only populated field is the repeated Attachment.
      attachments: pb.ChatPayload(
        attachments: [
          pb.Attachment(
            url: 'https://example.invalid/$filename',
            mimeType: mimeType,
            filename: filename,
            sizeBytes: fixnum.Int64(2048),
            durationMs: durationMs,
            thumbnail: thumbnail,
          ),
        ],
      ).writeToBuffer(),
      forwardSource: null,
      replyToMessageId: null,
      clientTimestampMs: 1000 + seq,
      serverTimestampMs: 1000 + seq,
      nowMs: 1000 + seq,
    );

pb.ChatPayload _payload(Map<String, Object?> op) =>
    pb.ChatPayload.fromBuffer(op['payload'] as List<int>);

Future<void> _insert(
  ChatStore store,
  String messageId,
  String authorUserId,
  String body,
  int seq, {
  String contentType = 'text/plain',
}) =>
    store.applyInboundMessage(
      localUserId: localUserId,
      channelId: channelId,
      opId: 'seed-$messageId',
      messageId: messageId,
      senderUserId: authorUserId,
      body: body,
      contentType: contentType,
      attachments: null,
      forwardSource: null,
      replyToMessageId: null,
      clientTimestampMs: _seedBase + seq,
      serverTimestampMs: _seedBase + seq,
      nowMs: _seedBase + seq,
    );

/// Seeded messages were sent a minute ago: young enough for "Delete for
/// everyone" (decision 222).
final int _seedBase = DateTime.now().millisecondsSinceEpoch - 60000;

class _FakeAuthService extends AuthService {
  _FakeAuthService()
      : super(
          client: AuthClient(baseUrl: Uri.parse('https://example.invalid')),
          storage: _NoopStorage(),
        );

  @override
  String? get currentUserId => localUserId;
}

class _NoopStorage implements FlutterSecureStorage {
  @override
  dynamic noSuchMethod(Invocation invocation) async => null;
}

/// Never connects, so Flow A never dispatches and every enqueued op
/// stays readable in `outbound_ops`.
class _StubTransport implements Transport {
  @override
  TransportState get currentState => TransportState.disconnected;

  @override
  Stream<TransportState> get state => const Stream.empty();

  @override
  Stream<AckFrame> get acks => const Stream.empty();

  @override
  Future<void> send(OutboundFrame frame) async {}
}

/// Mints the ids of [_media]'s messages, as the sender's phone would.
final _mediaIds = Uuid7Gen(userIdBits: 0xBBBBBBBBB);

/// A photo (or a video with its first frame) [author] sent at [atMs]
/// without a caption: what a club is made of. Its id is minted at
/// [sentMs], [atMs] unless the upload took a while.
Future<String> _media(
  ChatStore store,
  String author,
  int atMs, {
  int? sentMs,
  bool video = false,
  String? id,
}) async {
  final messageId = id ?? _mediaIds.next(nowMs: sentMs ?? atMs);
  final mime = video ? 'video/mp4' : 'image/jpeg';
  await store.applyInboundMessage(
    localUserId: localUserId,
    channelId: channelId,
    opId: 'seed-$messageId',
    messageId: messageId,
    senderUserId: author,
    body: null,
    contentType: mime,
    attachments: pb.ChatPayload(attachments: [
      pb.Attachment(
        url: 'https://example.invalid/$messageId',
        mimeType: mime,
        width: 4,
        height: 3,
        thumbnail: video ? onePixelPng : null,
      ),
    ]).writeToBuffer(),
    forwardSource: null,
    replyToMessageId: null,
    clientTimestampMs: atMs,
    serverTimestampMs: atMs,
    nowMs: atMs,
  );
  return messageId;
}
