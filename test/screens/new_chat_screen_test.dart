/// New chat › Contacts: the people on Vartalap, then WhatsApp's "Invite
/// to Vartalap" (the address book's others), each invited over WhatsApp,
/// SMS, a copy or any other app; one search over both.
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vartalap/screens/new_chat/new_chat.dart';
import 'package:vartalap/services/auth_service.dart';
import 'package:vartalap/services/chat_service.dart';
import 'package:vartalap/services/tester_log.dart';
import 'package:vartalap_store/vartalap_store.dart';
import 'package:vartalap_transport/vartalap_transport.dart';

const _asha = '+919800000001';
const _ashaLandline = '+912000000001';
const _bina = '+919800000002';
const _unnamed = '+919800000003';

String _hash(String phone) => sha256.convert(utf8.encode(phone)).toString();

void main() {
  /// The `launch` calls url_launcher made.
  final launched = <String>[];

  /// Whether an app takes them.
  var launches = true;

  /// What went to `MainActivity`'s intents, and the clipboard.
  final intents = <MethodCall>[];
  String? copied;

  setUp(() {
    launched.clear();
    launches = true;
    intents.clear();
    copied = null;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    // contacts permission: granted
    messenger.setMockMethodCallHandler(
        const MethodChannel('flutter.baseflow.com/permissions/methods'),
        (call) async => 1);
    messenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/url_launcher'), (call) async {
      launched.add((call.arguments as Map)['url'] as String);
      return launches;
    });
    messenger.setMockMethodCallHandler(
        const MethodChannel('vartalap/intents'), (call) async {
      intents.add(call);
      return call.method == 'whatsApps' ? ['com.whatsapp 2.26.1'] : true;
    });
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String;
      }
      return null;
    });
  });

  Future<void> pump(WidgetTester tester,
      {List<String>? phones,
      Map<String, String>? names,
      _FakeChat? chat}) async {
    await tester.pumpWidget(MaterialApp(
      home: NewChatScreen(
        chatService: chat ?? _FakeChat(),
        authService: _FakeAuth(),
        readContacts: () async => (
          phones ?? [_asha, _ashaLandline, _bina, _unnamed],
          names ??
              {_asha: 'Asha', _ashaLandline: 'Asha', _bina: 'Bina Aunty'},
        ),
      ),
    ));
    await tester.pumpAndSettle();
  }

  testWidgets('people not on Vartalap are listed under Invite to Vartalap',
      (tester) async {
    await pump(tester);
    expect(find.text('Asha'), findsOneWidget, reason: 'on Vartalap');
    expect(find.text('Invite to Vartalap'), findsOneWidget);
    expect(find.text('Bina Aunty'), findsOneWidget);
    expect(find.text(_bina), findsOneWidget, reason: 'the number under it');
    expect(find.text(_unnamed), findsOneWidget, reason: 'no name: the number');
    expect(find.text(_ashaLandline), findsNothing,
        reason: 'Asha is on Vartalap by her other number');
    expect(find.widgetWithText(TextButton, 'Invite'), findsNWidgets(2));
  });

  testWidgets(
      'a row says "Name (@username)", with the number saved for them '
      'under it (decision 287)', (tester) async {
    await pump(tester, chat: _FakeChat(username: 'asha'));
    expect(find.text('Asha (@asha)'), findsOneWidget);
    expect(find.text(_asha), findsOneWidget, reason: 'as saved, under it');
  });

  Future<void> inviteBina(WidgetTester tester, String way) async {
    await tester.tap(find.widgetWithText(TextButton, 'Invite').first);
    await tester.pumpAndSettle();
    expect(find.text('Invite Bina Aunty'), findsOneWidget);
    await tester.tap(find.text(way));
    await tester.pumpAndSettle();
    expect(find.text('Invite Bina Aunty'), findsNothing, reason: 'closed');
  }

  testWidgets('Invite over WhatsApp opens the chat with that number',
      (tester) async {
    await pump(tester);
    await inviteBina(tester, 'WhatsApp');
    final uri = Uri.parse(launched.single);
    expect((uri.host, uri.path), ('wa.me', '/919800000002'),
        reason: 'digits only: WhatsApp does not know a number with a +');
    expect(uri.queryParameters, {'text': kInviteText});
    expect(launched.single, isNot(contains('+')),
        reason: 'spaces as %20, not +');
    expect(kInviteText, contains('https://vartalap.one9x.org'));
  });

  testWidgets('no WhatsApp: its own link is tried too, then it says so',
      (tester) async {
    launches = false;
    await pump(tester);
    await inviteBina(tester, 'WhatsApp');
    expect(launched, hasLength(2));
    final uri = Uri.parse(launched.last);
    expect(uri.scheme, 'whatsapp');
    expect(uri.queryParameters, {'phone': '919800000002', 'text': kInviteText});
    expect(find.text("WhatsApp isn't on this phone"), findsOneWidget);
  });

  testWidgets('tester mode: the log says how an invite went, without the '
      'number', (tester) async {
    final dir = Directory.systemTemp.createTempSync('invite_log');
    TesterLog.instance = TesterLog(dir)..enabled.value = true;
    addTearDown(() {
      TesterLog.instance = null;
      dir.deleteSync(recursive: true);
    });
    launches = false;
    await pump(tester);
    await inviteBina(tester, 'WhatsApp');
    await inviteBina(tester, 'Text message');
    final lines = File('${dir.path}/log-0.txt').readAsStringSync();
    expect(
        [for (final l in lines.trim().split('\n')) l.split('] ').last],
        [
          'WhatsApp on this phone: com.whatsapp 2.26.1; to 91…, 12 digits',
          'https://wa.me: no app took it',
          'whatsapp://send: no app took it',
          'sms: opened',
        ]);
    expect(lines, isNot(contains('9800000002')));
    expect(lines, isNot(contains('Bina')));
  });

  testWidgets('Invite by text message goes to the SMS app, to that number',
      (tester) async {
    await pump(tester);
    await inviteBina(tester, 'Text message');
    expect(launched, isEmpty, reason: 'an sms: link offers WhatsApp too');
    expect(intents.single.method, 'sms');
    expect(intents.single.arguments, {'phone': _bina, 'body': kInviteText});
  });

  testWidgets(
      'Invite a friend, from the list or the menu: copy the invite, or send '
      'it in any app', (tester) async {
    await pump(tester);
    await tester.tap(find.text('Invite a friend'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Copy invite'));
    await tester.pumpAndSettle();
    expect(copied, kInviteText);
    expect(find.text('Invite copied'), findsOneWidget);

    await tester.tap(find.byTooltip('More options'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Invite a friend').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Other apps'));
    await tester.pumpAndSettle();
    expect(intents.single.method, 'share');
    expect((intents.single.arguments as Map)['body'], kInviteText);

    // with no one named, WhatsApp asks who
    await tester.tap(find.text('Invite a friend'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('WhatsApp'));
    await tester.pumpAndSettle();
    expect(launched.single, startsWith('https://wa.me/?text=Let'));
  });

  testWidgets(
      'opening keeps the lookup cooldown; ⋮ › Refresh and pulling the '
      'list down skip it', (tester) async {
    final chat = _FakeChat();
    await pump(tester, chat: chat);
    expect(chat.cooldowns, [true]);

    await tester.tap(find.byTooltip('More options'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Refresh'));
    await tester.pump();
    expect(find.text('Asha'), findsOneWidget,
        reason: 'the list stays up while it refreshes');
    await tester.pumpAndSettle();
    expect(chat.cooldowns, [true, false]);

    await tester.fling(find.text('Asha'), const Offset(0, 400), 1000);
    await tester.pumpAndSettle();
    expect(chat.cooldowns, [true, false, false]);
    expect(find.text('Asha'), findsOneWidget);
  });

  testWidgets('search filters both sections, by name or number',
      (tester) async {
    await pump(tester);
    await tester.enterText(find.byType(TextField).first, 'bina');
    await tester.pumpAndSettle();
    expect(find.text('Bina Aunty'), findsOneWidget);
    expect(find.text('Asha'), findsNothing);
    expect(find.text(_unnamed), findsNothing);

    await tester.enterText(find.byType(TextField).first, '0003');
    await tester.pumpAndSettle();
    expect(find.text(_unnamed), findsOneWidget);
    expect(find.text('Bina Aunty'), findsNothing);

    await tester.enterText(find.byType(TextField).first, 'ash');
    await tester.pumpAndSettle();
    expect(find.text('Asha'), findsOneWidget);
    expect(find.text('Invite to Vartalap'), findsNothing,
        reason: 'no invitee matches');
  });

  testWidgets(
      'one search box: a typed username is looked up on Vartalap once '
      'typing pauses, as Telegram\'s global search (decision 291)',
      (tester) async {
    final chat = _FakeChat(username: 'asha')
      ..lookupAnswers.addAll([
        ContactRow(
            userId: '00000000r',
            username: 'ravi',
            displayName: 'Ravi',
            lastRefreshedMs: 0),
        ContactRow(
            userId: '00000000a',
            username: 'asha',
            contactBookName: 'Asha',
            lastRefreshedMs: 0),
        const AuthClientException('GET', 404, 'USERNAME_KEY_REQUIRED', null),
        const AuthClientException('GET', 404, 'USER_NOT_FOUND', null),
        const AuthClientException('GET', 404, 'USER_NOT_FOUND', null),
      ]);
    await pump(tester, chat: chat);
    expect(find.byType(TextField), findsOneWidget, reason: 'no second box');

    await tester.enterText(find.byType(TextField), 'Bina Aunty');
    await tester.pump(const Duration(seconds: 1));
    expect(chat.lookups, isEmpty, reason: 'a name with a space is no username');
    expect(find.text('Global search'), findsNothing);
    expect(find.text('Refresh contact list'), findsOneWidget);

    // someone not in the address book
    await tester.enterText(find.byType(TextField), '@Ravi');
    await tester.pump(const Duration(milliseconds: 100));
    expect(chat.lookups, isEmpty, reason: 'not while typing');
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();
    expect(chat.lookups, [('ravi', null)]);
    expect(find.text('No contacts match \u201c@Ravi\u201d'), findsOneWidget);
    expect(find.text('Global search'), findsOneWidget);
    expect(find.text('Ravi (@ravi)'), findsOneWidget,
        reason: 'not in the address book: the name they gave themselves');

    // a contact is not shown twice
    await tester.enterText(find.byType(TextField), 'asha');
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pumpAndSettle();
    expect(chat.lookups.last, ('asha', null));
    expect(find.text('Asha (@asha)'), findsOneWidget);
    expect(find.text('Global search'), findsNothing);

    // a handle behind a key
    await tester.enterText(find.byType(TextField), 'zed_q');
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Asks for a 4-digit key. Tap to enter it.'));
    await tester.pumpAndSettle();
    expect(find.text('@zed_q asks for a 4-digit key'), findsOneWidget);
    await tester.enterText(find.byType(TextField).last, '1234');
    await tester.tap(find.text('Find'));
    await tester.pumpAndSettle();
    expect(chat.lookups.sublist(2), [('zed_q', null), ('zed_q', '1234')]);
    expect(
        find.text('No match \u2014 check the handle and the key'), findsOneWidget);

    // Enter searches without waiting
    await tester.enterText(find.byType(TextField), 'zed');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(chat.lookups.last, ('zed', null));
    expect(find.text('No one on Vartalap uses @zed'), findsOneWidget);
  });

  testWidgets('a search offers Refresh contact list, past the cooldown',
      (tester) async {
    final chat = _FakeChat();
    await pump(tester, chat: chat);
    await tester.enterText(find.byType(TextField), 'ash');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Refresh contact list'));
    await tester.pumpAndSettle();
    expect(chat.cooldowns, [true, false]);
    expect(find.text('Asha'), findsOneWidget);
  });

  testWidgets('Message yourself: our @username when we set no name',
      (tester) async {
    await pump(tester, chat: _FakeChat());
    expect(find.text('@raman (You)'), findsOneWidget);
  });

  testWidgets('2,000 contacts: only the rows on screen are built',
      (tester) async {
    final phones = [
      for (var i = 0; i < 2000; i++) '+9197${i.toString().padLeft(8, '0')}'
    ];
    await pump(tester,
        phones: phones, names: {for (final p in phones) p: 'Person $p'});
    expect(find.text('Invite to Vartalap'), findsOneWidget);
    expect(find.byType(ListTile).evaluate().length, lessThan(30));
  });
}

class _FakeChat implements ChatService {
  _FakeChat({this.username});

  /// Asha's username, when she has one.
  final String? username;

  /// Each lookup's `cooldown`.
  final cooldowns = <bool>[];

  @override
  Future<List<ContactRow>> discoverContacts({
    List<String> normalizedPhones = const [],
    Map<String, String> contactBookNamesByPhone = const {},
    bool cooldown = false,
  }) async =>
      (cooldowns..add(cooldown)).isEmpty ? const [] : [
        ContactRow(
          userId: '00000000a',
          phoneHash: _hash(_asha),
          contactBookName: 'Asha',
          username: username,
          lastRefreshedMs: 0,
        ),
      ];

  /// What each `findByUsername` answers (a row) or throws, in turn, and
  /// what it was asked.
  final lookupAnswers = <Object>[];
  final lookups = <(String, String?)>[];

  @override
  Future<ContactRow> findByUsername(String username, {String? key}) async {
    lookups.add((username, key));
    final answer = lookupAnswers.removeAt(0);
    if (answer is ContactRow) return answer;
    throw answer;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

class _FakeAuth extends AuthService {
  _FakeAuth()
      : super(
          client: AuthClient(baseUrl: Uri.parse('https://example.invalid')),
          storage: _NoopStorage(),
        );

  @override
  String? get currentUserId => 'abcdef012';

  @override
  String? get username => 'raman';
}

class _NoopStorage implements FlutterSecureStorage {
  @override
  dynamic noSuchMethod(Invocation invocation) async => null;
}
