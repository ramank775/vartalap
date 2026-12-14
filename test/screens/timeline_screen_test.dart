/// Decision 223's screens: the Timeline tab next to Chats, a post's
/// card, the composer, the Labels screen, a contact's labels and the
/// chat list's label chips. Over a fake service; the fan-out itself is
/// test/services/timeline_service_test.dart.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vartalap/config/config_store.dart';
import 'package:vartalap/screens/chats/chats.dart';
import 'package:vartalap/screens/home/home.dart';
import 'package:vartalap/screens/labels/labels.dart';
import 'package:vartalap/screens/timeline/post_composer.dart';
import 'package:vartalap/screens/timeline/timeline.dart';
import 'package:vartalap/services/auth_service.dart';
import 'package:vartalap/services/chat_service.dart';
import 'package:vartalap/services/timeline_client.dart';
import 'package:vartalap/theme/theme.dart';
import 'package:vartalap/widgets/avator.dart';
import 'package:vartalap_store/vartalap_store.dart';

const _me = '00000000a';
const _asha = '00000000b';
const _ravi = '00000000c';

ContactRow _contact(String id, String name) =>
    ContactRow(userId: id, contactBookName: name, lastRefreshedMs: 0);

Future<void> _pump(WidgetTester tester, Widget home) async {
  await tester.pumpWidget(MaterialApp(theme: lightThemeData, home: home));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('Timeline is a tab next to Chats, with pencil and camera buttons',
      (tester) async {
    final svc = _FakeChat()..hasNew = true;
    await _pump(
        tester,
        HomeScreen(
            chatService: svc, authService: _Auth(), config: ConfigStore()));

    expect(find.text('Chats'), findsWidgets);
    expect(tester.widget<Badge>(find.byType(Badge)).isLabelVisible, isTrue,
        reason: 'a post came in since the timeline was last opened');
    expect(svc.calls, isNot(contains('load')),
        reason: 'the timeline loads when it is opened, not before');
    await tester.tap(find.text('Timeline').last);
    await tester.pumpAndSettle();
    expect(find.text('No posts yet'), findsOneWidget);
    expect(svc.calls, contains('load'));
    expect(find.byType(Badge), findsNothing, reason: 'seen');

    await tester.tap(find.byTooltip('Write a post'));
    await tester.pumpAndSettle();
    expect(
        tester
            .widget<PostComposerScreen>(find.byType(PostComposerScreen))
            .photo,
        isFalse);
    await tester.tap(find.byTooltip('Cancel'));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Photo post'));
    await tester.pumpAndSettle();
    expect(
        tester
            .widget<PostComposerScreen>(find.byType(PostComposerScreen))
            .photo,
        isTrue);
  });

  testWidgets(
      'one post to the screen: ours adds its reactions up, a tap lists who; '
      'theirs shows as composed and takes ours', (tester) async {
    final svc = _FakeChat()
      ..posts = const [
        TimelinePost(
          postId: 'p2',
          author: _me,
          text: 'Diwali at home',
          createdAt: 2,
          audience: [_asha, _ravi],
          reactions: [
            (userId: _asha, emoji: '❤️'),
            (userId: _ravi, emoji: '😂'),
            (userId: '00000000d', emoji: '❤️'),
          ],
        ),
        TimelinePost(
            postId: 'p1',
            author: _asha,
            text: 'New puppy',
            createdAt: 1,
            color: 0xFF5E35B1,
            font: 'serif'),
      ];
    await _pump(tester, TimelineScreen(chatService: svc, authService: _Auth()));
    // a text post is a gradient made from its colour
    Finder background(int argb) => find.byWidgetPredicate((w) =>
        w is DecoratedBox &&
        w.decoration is BoxDecoration &&
        switch ((w.decoration as BoxDecoration).gradient) {
          LinearGradient g => g.colors.contains(Color(argb)),
          _ => false,
        });

    expect(find.text('You'), findsOneWidget);
    expect(find.text('New puppy'), findsNothing, reason: 'one post at a time');
    expect(tester.getTopLeft(find.byType(Avator)).dy,
        greaterThan(tester.getSize(find.byType(PageView)).height / 2),
        reason: 'who posted sits bottom left, as on Reels (decision 293)');
    expect(find.text('Shared with 2 people'), findsOneWidget);
    expect(background(kPostColors.first.$2.toARGB32()), findsOneWidget,
        reason: 'a post with no style shows in the default colour');
    expect(
        tester.getTopLeft(find.text('❤️')).dx,
        lessThan(tester.getTopLeft(find.text('😂')).dx),
        reason: 'one button: the emojis, most given first, the total under');
    expect(find.text('3'), findsOneWidget);

    await tester.tap(find.byTooltip('Who reacted'));
    await tester.pumpAndSettle();
    expect(find.text('3 reactions'), findsOneWidget);
    for (final name in ['Asha', 'Ravi', 'Unknown']) {
      expect(find.widgetWithText(ListTile, name), findsOneWidget);
    }
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();

    await tester.fling(find.byType(PageView), const Offset(0, -400), 1000);
    await tester.pumpAndSettle();
    expect(find.text('Diwali at home'), findsNothing);
    final words = tester.widget<Text>(find.text('New puppy'));
    expect(words.style!.fontFamily, 'serif', reason: 'the font as composed');
    expect(words.style!.fontSize, postTextSize('New puppy'.length));
    expect(background(0xFF5E35B1), findsOneWidget,
        reason: 'the colour as composed');
    expect(find.text('Asha'), findsOneWidget);
    expect(find.textContaining('reactions'), findsNothing,
        reason: 'no count on someone else\'s post');

    await tester.tap(find.byTooltip('React'));
    await tester.pumpAndSettle();
    expect(find.text('Only Asha sees your reaction'), findsOneWidget);
    await tester.tap(find.text('🙏'));
    await tester.pumpAndSettle();
    expect(svc.calls.last, 'react(p1, 🙏)');
    expect(find.text('🙏'), findsOneWidget,
        reason: 'the server said yes: it shows as ours');
    await tester.tap(find.byTooltip('Your reaction'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Remove reaction'));
    await tester.pumpAndSettle();
    expect(svc.calls.last, 'react(p1, null)');

    await tester.fling(find.byType(PageView), const Offset(0, 400), 1000);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Delete post'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, 'Delete'));
    await tester.pumpAndSettle();
    expect(svc.calls.last, 'delete(p2)');
    expect(find.text('Diwali at home'), findsNothing);
    expect(find.text('New puppy'), findsOneWidget);
  });

  testWidgets(
      'a double tap on someone else\'s post gives a heart, which bursts; '
      'the heart on the rail takes it back (decision 293)', (tester) async {
    final svc = _FakeChat()
      ..posts = const [
        TimelinePost(
            postId: 'p1', author: _asha, text: 'Chai time', createdAt: 1),
      ];
    await _pump(tester, TimelineScreen(chatService: svc, authService: _Auth()));
    final at = tester.getCenter(find.text('Chai time'));
    await tester.tapAt(at);
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tapAt(at);
    await tester.pump(const Duration(milliseconds: 100));
    expect(svc.calls.last, 'react(p1, ❤️)');
    expect(find.byIcon(Icons.favorite), findsWidgets,
        reason: 'the burst, and the rail\'s heart filled');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Remove like'));
    await tester.pumpAndSettle();
    expect(svc.calls.last, 'react(p1, null)');
  });

  test('how long ago, as Instagram says it', () {
    final now = DateTime(2026, 12, 5, 12);
    int ago(Duration d) => now.subtract(d).millisecondsSinceEpoch;
    expect(postAge(ago(const Duration(seconds: 20)), now: now), 'now');
    expect(postAge(ago(const Duration(minutes: 5)), now: now), '5m');
    expect(postAge(ago(const Duration(hours: 3)), now: now), '3h');
    expect(postAge(ago(const Duration(hours: 30)), now: now), '1d');
  });

  testWidgets('a long text post gets smaller letters, not a scroll',
      (tester) async {
    final long = 'Reached Pune. ' * 43; // 602 characters
    final svc = _FakeChat()
      ..posts = [
        TimelinePost(postId: 'p', author: _asha, text: long, createdAt: 1),
      ];
    await _pump(tester, TimelineScreen(chatService: svc, authService: _Auth()));
    final size = tester.widget<Text>(find.text(long)).style!.fontSize!;
    expect(size, lessThan(postTextSize(long.length)));
    expect(size, greaterThan(14), reason: 'small enough to fit, no smaller');
    expect(find.byType(SingleChildScrollView), findsNothing);
  });

  testWidgets('offline: the timeline says so and tries again', (tester) async {
    final svc = _FakeChat()..offline = true;
    await _pump(tester, TimelineScreen(chatService: svc, authService: _Auth()));
    expect(find.text("Couldn't load the timeline"), findsOneWidget);
    svc.offline = false;
    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    expect(find.text('No posts yet'), findsOneWidget);
  });

  IconButton send(WidgetTester tester) => tester.widget<IconButton>(find
      .ancestor(of: find.byTooltip('Send'), matching: find.byType(IconButton)));

  testWidgets('a text post: words on a colour, to the last audience',
      (tester) async {
    final svc = _FakeChat()..lastAudience = {1};
    await _pump(tester, PostComposerScreen(chatService: svc));

    expect(find.widgetWithText(TextButton, 'Family'), findsOneWidget,
        reason: 'the audience pill starts at the last one used');
    expect(send(tester).onPressed, isNull, reason: 'nothing to post yet');

    Color background() =>
        tester.widget<Scaffold>(find.byType(Scaffold)).backgroundColor!;
    expect(background(), kPostColors.first.$2);
    expect(find.byTooltip('Purple'), findsNothing);
    await tester.tap(find.byTooltip('Background colour'));
    await tester.pump();
    expect(background(), kPostColors.first.$2,
        reason: 'the palette opens its colours, it does not change one');
    await tester.tap(find.byTooltip('Purple'));
    await tester.pump();
    expect(background(), kPostColors[1].$2);
    await tester.tap(find.byTooltip('Slate'));
    await tester.pump();
    expect(background(), kPostColors.last.$2);

    TextStyle style() =>
        tester.widget<EditableText>(find.byType(EditableText)).style;
    final font = style().fontFamily;
    await tester.tap(find.byTooltip('Font'));
    await tester.pump();
    expect(find.byTooltip('Purple'), findsNothing,
        reason: 'one row of choices at a time');
    expect(style().fontFamily, font);
    await tester.tap(find.text('Mono'));
    await tester.pump();
    expect(style().fontFamily, 'monospace');
    await tester.tap(find.byTooltip('Font'));
    await tester.pump();
    expect(find.text('Mono'), findsNothing, reason: 'T again closes the row');

    await tester.enterText(find.byType(TextField), 'Reached Pune');
    await tester.pump();
    final big = style().fontSize!;
    expect(send(tester).onPressed, isNotNull);
    await tester.enterText(find.byType(TextField), 'Reached Pune. ' * 10);
    await tester.pump();
    expect(style().fontSize, lessThan(big), reason: 'it shrinks as it grows');
    await tester.enterText(find.byType(TextField), 'Reached Pune');

    await tester.tap(find.byTooltip('Emoji'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('🙏'));
    await tester.pumpAndSettle();
    expect(find.text('Reached Pune🙏'), findsOneWidget);

    await tester.tap(find.byTooltip('Send'));
    await tester.pumpAndSettle();
    expect(svc.calls.last, 'post(Reached Pune🙏, [], {1})');
    expect(svc.style, (kPostColors.last.$2.toARGB32(), 'monospace'),
        reason: 'the colour and font go with the post');
  });

  testWidgets('the audience pill picks all contacts or labels, with a count',
      (tester) async {
    final svc = _FakeChat();
    await _pump(tester, PostComposerScreen(chatService: svc));
    await tester.enterText(find.byType(TextField), 'hello');

    await tester.tap(find.widgetWithText(TextButton, 'All contacts'));
    await tester.pumpAndSettle();
    expect(find.text('2 people will see this'), findsOneWidget);
    CheckboxListTile tile(String text) => tester
        .widget<CheckboxListTile>(find.widgetWithText(CheckboxListTile, text));
    expect(tile('All contacts').value, isTrue);

    await tester.tap(find.text('Family'));
    await tester.pumpAndSettle();
    expect(find.text('1 person will see this'), findsOneWidget);
    expect(tile('All contacts').value, isFalse);
    await tester.tap(find.text('Friends'));
    await tester.pumpAndSettle();
    expect(find.text('2 people will see this'), findsOneWidget);
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(TextButton, 'Family, Friends'), findsOneWidget);

    // Back to everyone; dismissing the sheet keeps what was there.
    await tester.tap(find.widgetWithText(TextButton, 'Family, Friends'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('All contacts').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, 'All contacts'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Close'));
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(TextButton, 'All contacts'), findsOneWidget);

    await tester.tap(find.byTooltip('Send'));
    await tester.pumpAndSettle();
    expect(svc.calls.last, 'post(hello, [], null)');
  });

  testWidgets('a photo post: gallery or camera, a caption, then send',
      (tester) async {
    final svc = _FakeChat()..lastAudience = {1};
    final asked = <String>[];
    await _pump(
        tester,
        PostComposerScreen(
          chatService: svc,
          photo: true,
          pickPhotos: (camera, max) async {
            asked.add('${camera ? 'camera' : 'gallery'} $max');
            return camera
                ? ['/photos/c.jpg']
                : ['/photos/a.jpg', '/photos/b.jpg'];
          },
        ));
    expect(send(tester).onPressed, isNull, reason: 'no photo yet');
    expect(find.byType(TextField), findsNothing, reason: 'no caption yet');

    await tester.tap(find.text('Choose from gallery'));
    await tester.pumpAndSettle();
    expect(send(tester).onPressed, isNotNull, reason: 'a photo is enough');
    await tester.tap(find.byTooltip('Camera'));
    await tester.pumpAndSettle();
    expect(asked, ['gallery 10', 'camera 8']);

    // A tap on a thumbnail shows that one; Remove takes it.
    await tester.tap(find
        .descendant(
            of: find.byType(ListView), matching: find.byType(GestureDetector))
        .at(1));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Remove'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Diwali');
    await tester.tap(find.byTooltip('Send'));
    await tester.pumpAndSettle();
    expect(svc.calls.last, 'post(Diwali, [/photos/a.jpg, /photos/c.jpg], {1})');
    expect(svc.style, (null, null), reason: 'a photo post has no colour');
  });

  testWidgets(
      'a video goes in a post like a photo: it shows in the composer and '
      'is posted (decision 294)', (tester) async {
    final svc = _FakeChat();
    await _pump(
        tester,
        PostComposerScreen(
          chatService: svc,
          photo: true,
          pickPhotos: (camera, max) async =>
              ['/photos/a.jpg', '/videos/clip.mp4'],
        ));
    await tester.tap(find.text('Choose from gallery'));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.play_circle_outline), findsOneWidget,
        reason: 'the strip marks the video');
    await tester.tap(find.byIcon(Icons.play_circle_outline));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Play video'), findsOneWidget,
        reason: 'it plays in place, as in the chat');
    await tester.tap(find.byTooltip('Send'));
    await tester.pumpAndSettle();
    expect(svc.calls.last, 'post(, [/photos/a.jpg, /videos/clip.mp4], null)');
  });

  testWidgets(
      'a video in a post has the chat\'s trim bar: the part chosen is the '
      'part posted', (tester) async {
    final dir = Directory.systemTemp.createTempSync('composer_test');
    addTearDown(() => dir.deleteSync(recursive: true));
    final clip = '${dir.path}/clip.mp4';
    File(clip).writeAsBytesSync(List.filled(4000, 0));
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('vartalap/media'), (call) async {
      File((call.arguments as Map)['out'] as String)
          .writeAsBytesSync(base64Decode(_png));
      return {'width': 640, 'height': 360, 'durationMs': 30000};
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('vartalap/media'), null));
    final svc = _FakeChat();
    await _pump(
        tester,
        PostComposerScreen(
          chatService: svc,
          photo: true,
          pickPhotos: (camera, max) async => [clip],
        ));
    await tester.tap(find.text('Choose from gallery'));
    // the first frame is written and read back as real file I/O
    for (var i = 0; i < 30; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    expect(find.textContaining('00:00 – 00:30'), findsOneWidget,
        reason: 'all of it, untouched');
    tester
        .widget<RangeSlider>(find.byType(RangeSlider))
        .onChanged!(const RangeValues(5000, 12000));
    await tester.pump();
    expect(find.textContaining('00:05 – 00:12'), findsOneWidget);
    await tester.tap(find.byTooltip('Send'));
    await tester.pumpAndSettle();
    expect(svc.trims, {clip: (5000, 12000)});
  });

  testWidgets('a video in the feed that cannot be had says so',
      (tester) async {
    final svc = _FakeChat()
      ..posts = const [
        TimelinePost(
          postId: 'p1',
          author: _asha,
          text: 'Visarjan',
          createdAt: 1,
          photos: [
            TimelinePhoto('f-clip',
                video: true, durationMs: 12000, thumb: 'f-thumb'),
          ],
        ),
      ];
    await _pump(tester, TimelineScreen(chatService: svc, authService: _Auth()));
    expect(find.text('Visarjan'), findsOneWidget, reason: 'the caption');
    expect(find.byIcon(Icons.videocam_off_outlined), findsOneWidget,
        reason: 'no cache here: no spinner forever');
  });

  test('a video item says so; a photo sends just what it always did', () {
    const photo = TimelinePhoto('f-a', width: 4, height: 3);
    expect(photo.toJson(), {'fileId': 'f-a', 'width': 4, 'height': 3});
    const clip =
        TimelinePhoto('f-v', video: true, durationMs: 900, thumb: 'f-t');
    final back = TimelinePhoto.fromJson(clip.toJson());
    expect((back.video, back.durationMs, back.thumb), (true, 900, 'f-t'));
    expect(TimelinePhoto.fromJson(photo.toJson()).video, isFalse);
  });

  testWidgets('one photo: the caption appears and the bar under it still works',
      (tester) async {
    final svc = _FakeChat();
    await _pump(
        tester,
        PostComposerScreen(
          chatService: svc,
          photo: true,
          pickPhotos: (camera, max) async => ['/photos/c.jpg'],
        ));
    await tester.tap(find.text('Choose from gallery'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byType(TextField), findsOneWidget, reason: 'the caption');
    expect(find.widgetWithText(TextButton, 'All contacts'), findsOneWidget);
    expect(send(tester).onPressed, isNotNull);
    await tester.tap(find.byTooltip('Send'));
    await tester.pumpAndSettle();
    expect(svc.calls.last, 'post(, [/photos/c.jpg], null)');
  });

  testWidgets('nobody to share with: the composer says so and will not post',
      (tester) async {
    final svc = _FakeChat()..lastAudience = {3};
    await _pump(tester, PostComposerScreen(chatService: svc));
    await tester.enterText(find.byType(TextField), 'hello');
    await tester.pumpAndSettle();
    expect(find.textContaining('Nobody here yet'), findsOneWidget);
    expect(send(tester).onPressed, isNull);
  });

  testWidgets('labels: add, rename and delete', (tester) async {
    final svc = _FakeChat();
    await _pump(tester, LabelsScreen(chatService: svc));
    expect(find.text('Family'), findsOneWidget);
    expect(find.text('0 people'), findsOneWidget, reason: 'Close');

    await tester.tap(find.text('New label'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Cousins');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    // a new label opens straight on choosing its people
    expect(find.byType(LabelMembersScreen), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('Cousins'), findsOneWidget);

    await tester.tap(find.byTooltip('More').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Rename'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Parivar');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text('Parivar'), findsOneWidget);

    await tester.tap(find.byTooltip('More').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, 'Delete'));
    await tester.pumpAndSettle();
    expect(find.text('Parivar'), findsNothing);
    expect(svc.calls, ['create(Cousins)', 'rename(1, Parivar)', 'delete(1)']);
  });

  testWidgets('a label\'s people are ticked on and off', (tester) async {
    final svc = _FakeChat();
    await _pump(
        tester, LabelMembersScreen(chatService: svc, label: svc.labels.first));
    await tester.tap(find.text('Ravi'));
    await tester.pumpAndSettle();
    expect(svc.calls, ['members(1, {$_asha, $_ravi})']);
  });

  testWidgets('a contact\'s labels are picked from their info', (tester) async {
    final svc = _FakeChat();
    await _pump(tester,
        Scaffold(body: ContactLabelsTile(chatService: svc, userId: _asha)));
    expect(find.text('Family'), findsOneWidget);

    await tester.tap(find.text('Labels'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(CheckboxListTile, 'Close'));
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(svc.calls, ['contact($_asha, {1, 3})']);
  });

  testWidgets('a label chip on the chat list keeps the chats with its people',
      (tester) async {
    final svc = _FakeChat()
      ..channels = [
        _chat('d-asha', _contact(_asha, 'Asha')),
        _chat('d-ravi', _contact(_ravi, 'Ravi')),
      ];
    await _pump(
        tester,
        ChatsScreen(
            chatService: svc, authService: _Auth(), config: ConfigStore()));
    expect(find.text('Ravi'), findsOneWidget);

    await tester.tap(find.widgetWithText(ChoiceChip, 'Family'));
    await tester.pumpAndSettle();
    expect(find.text('Asha'), findsOneWidget);
    expect(find.text('Ravi'), findsNothing);

    await tester.tap(find.widgetWithText(ChoiceChip, 'Close'));
    await tester.pumpAndSettle();
    expect(find.text('No chats with people in Close'), findsOneWidget);
  });
}

ChannelListEntry _chat(String id, ContactRow peer) => ChannelListEntry(
      channelId: id,
      kind: 'one_to_one',
      name: null,
      avatarUrl: null,
      lastActivityMs: 1,
      unreadCount: 0,
      lastMessagePreview: 'hi',
      lastMessageAuthor: peer.userId,
      lastMessageTombstoned: false,
      peerContact: peer,
    );

class _Auth implements AuthService {
  @override
  String? get currentUserId => _me;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

class _FakeChat implements ChatService {
  final calls = <String>[];
  List<TimelinePost> posts = const [];
  List<ChannelListEntry> channels = const [];
  Set<int>? lastAudience;
  List<Label> labels = [
    const Label(labelId: 1, name: 'Family', userIds: {_asha}),
    const Label(labelId: 2, name: 'Friends', userIds: {_ravi}),
    const Label(labelId: 3, name: 'Close'),
  ];
  final _labelChanges = StreamController<List<Label>>.broadcast();

  void _setLabels(List<Label> next) {
    labels = next;
    _labelChanges.add(next);
  }

  @override
  Stream<List<Label>> watchLabels() async* {
    yield labels;
    yield* _labelChanges.stream;
  }

  @override
  Future<List<Label>> fetchLabels() async => labels;

  @override
  Future<int> createLabel(String name) async {
    calls.add('create($name)');
    _setLabels([...labels, Label(labelId: 9, name: name)]);
    return 9;
  }

  @override
  Future<void> renameLabel(int labelId, String name) async {
    calls.add('rename($labelId, $name)');
    _setLabels([
      for (final l in labels)
        l.labelId == labelId
            ? Label(labelId: labelId, name: name, userIds: l.userIds)
            : l
    ]);
  }

  @override
  Future<void> deleteLabel(int labelId) async {
    calls.add('delete($labelId)');
    _setLabels([
      for (final l in labels)
        if (l.labelId != labelId) l
    ]);
  }

  @override
  Future<void> setLabelMembers(int labelId, Set<String> userIds) async =>
      calls.add('members($labelId, $userIds)');

  @override
  Future<void> setContactLabels(String userId, Set<int> labelIds) async =>
      calls.add('contact($userId, $labelIds)');

  @override
  Future<List<ContactRow>> discoverContacts({
    List<String> normalizedPhones = const [],
    Map<String, String> contactBookNamesByPhone = const {},
    bool cooldown = false,
  }) async =>
      [_contact(_asha, 'Asha'), _contact(_ravi, 'Ravi')];

  @override
  Stream<List<InviteRow>> watchInvites() => Stream.value(const []);

  @override
  Stream<List<ChannelListEntry>> watchChannels({int limit = 100}) =>
      Stream.value(channels);

  bool offline = false;
  bool hasNew = false;

  @override
  Future<List<TimelinePost>> loadTimeline() async {
    calls.add('load');
    if (offline) throw Exception('offline');
    return posts;
  }

  @override
  Future<bool> timelineHasNew() async => hasNew;

  @override
  Future<Set<int>?> lastTimelineAudience() async => lastAudience;

  @override
  Future<List<String>> timelineAudience(Set<int>? labelIds) async => [
        for (final l in labels)
          if (labelIds == null || labelIds.contains(l.labelId)) ...l.userIds
      ].toSet().toList();

  (int?, String?)? style;
  Map<String, (int, int)>? trims;

  @override
  Future<TimelinePost> postToTimeline({
    String? body,
    List<String> photoPaths = const [],
    Set<int>? labelIds,
    int? color,
    String? font,
    Map<String, (int, int)> trims = const {},
  }) async {
    calls.add('post($body, $photoPaths, $labelIds)');
    style = (color, font);
    this.trims = trims;
    return const TimelinePost(postId: 'p', author: _me, createdAt: 3);
  }

  @override
  Future<void> reactToPost(TimelinePost post, String? emoji) async =>
      calls.add('react(${post.postId}, $emoji)');

  @override
  Future<void> deletePost(TimelinePost post) async =>
      calls.add('delete(${post.postId})');

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

const _png = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk'
    'YPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==';
