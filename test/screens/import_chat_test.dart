/// A WhatsApp export shared to us (decision 342), from the share sheet to
/// the chat it lands in, and everything that must never leave the phone.
library vartalap.screens.import_chat_test;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:vartalap/screens/chat/chat.dart';
import 'package:vartalap/screens/chat/share_to.dart';
import 'package:vartalap/services/asset_cache.dart';
import 'package:vartalap/services/auth_service.dart';
import 'package:vartalap/services/chat_service.dart';
import 'package:vartalap/services/whatsapp_import.dart';
import 'package:vartalap_proto/vartalap_proto.dart' as pb;
import 'package:vartalap_store/vartalap_store.dart';
import 'package:vartalap_sync/vartalap_sync.dart';
import 'package:vartalap_transport/vartalap_transport.dart';

const me = 'aaaaaaaaa';
const peer = 'bbbbbbbbb';
const channel = MethodChannel('vartalap/share');

const chatText = '''
13/03/24, 21:57 - Messages and calls are end-to-end encrypted.
13/03/24, 21:58 - Asha Iyer: Hi Ravi
13/03/24, 21:58 - Ravi: Hello
13/03/24, 21:58 - Asha Iyer: IMG-20240313-WA0001.jpg (file attached)
at the beach
13/03/24, 22:10 - Asha Iyer: PTT-20240313-WA0002.opus (file attached)
13/03/24, 22:11 - Ravi: <Media omitted>
''';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(sqfliteFfiInit);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final dm = dmChannelId(me, peer);

  late Directory tmp;
  late ChatStore store;
  late ChatService chat;
  late List<http.Request> requests;
  late List<MethodCall> calls;
  Object? Function(Map<Object?, Object?> args)? unpack;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('import_chat_test');
    AssetCache.dirProvider = () async => Directory('${tmp.path}/assets');
    requests = [];
    calls = [];
    // WhatsAppExport.kt: copies each file it is asked for, if it has it.
    unpack = (args) => [
          for (final n in args['names'] as List)
            if (n == 'IMG-20240313-WA0001.jpg' ||
                n == 'PTT-20240313-WA0002.opus')
              {
                'name': n,
                'bytes': (File('${args['dir']}/$n')
                      ..createSync(recursive: true)
                      ..writeAsBytesSync([1, 2, 3]))
                    .lengthSync(),
                if ('$n'.endsWith('.jpg')) ...{'width': 640, 'height': 480},
                if ('$n'.endsWith('.opus')) 'durationMs': 4000,
              },
        ];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return call.method == 'unpack' ? unpack!(call.arguments as Map) : null;
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    tmp.deleteSync(recursive: true);
  });

  Future<void> openStore() async {
    store = await ChatStore.open(path: inMemoryDatabasePath, selfUserId: me);
    final auth = AuthClient(
      baseUrl: Uri.parse('https://example.invalid'),
      httpClient: MockClient((r) async {
        requests.add(r);
        return http.Response('{}', 200);
      }),
    )..restoreSession(accesskey: 'a', userId: me);
    chat = ChatService(
      store: store,
      scheduler: SyncScheduler(
        store: store,
        wsTransport: _Offline(),
        restTransport: _Offline(),
        backoff: const FixedBackoff(Duration(milliseconds: 10)),
      ),
      authClient: auth,
      wsTransport: WsTransport(
          endpoint: Uri.parse('ws://example.invalid'), auth: auth),
      uuidGen: Uuid7Gen(userIdBits: 0xAAAAAAAAA),
      clock: Clock.system,
    );
    await store.upsertContact(userId: peer, username: 'asha', nowMs: 1);
    await store.setContactBookName(peer, 'Asha Iyer');
    await store.upsertContact(userId: 'ccccccccc', username: 'other', nowMs: 1);
    await store.replaceConnections(
        connected: [peer, 'ccccccccc'], blocked: [], invites: []);
  }

  /// sqflite_ffi, isolates and files answer on the real event loop.
  /// [until]: longer on a busy machine, until it is there.
  Future<void> settle(WidgetTester tester, [Finder? until]) async {
    for (var i = 0;
        i < 8 || (i < 80 && until != null && until.evaluate().isEmpty);
        i++) {
      await tester.pump(const Duration(milliseconds: 100));
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 60)));
    }
    await tester.pump();
  }

  SharedItems export(String text, {String name = 'WhatsApp Chat with Asha Iyer.zip'}) {
    final file = File('${tmp.path}/share/chat.txt')
      ..createSync(recursive: true)
      ..writeAsStringSync(text);
    return SharedItems.fromMap({
      'dir': file.parent.path,
      'export': {'name': name, 'text': file.path},
    });
  }

  Future<void> start(WidgetTester tester, SharedItems share) async {
    await tester.runAsync(openStore);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await settle(tester);
      await store.close();
    });
    await tester.pumpWidget(MaterialApp(
      navigatorObservers: [chatRouteObserver],
      home: Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () => sendShared(Navigator.of(context), share,
                chatService: chat, authService: _Auth()),
            child: const Text('chat list'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('chat list'));
    await settle(tester);
  }

  Future<List<MessageRow>> rows(WidgetTester tester) async =>
      (await tester.runAsync(() => store.fetchChannelMessages(dm)))!
          .reversed
          .toList();

  testWidgets(
      'the export says whose chat it is and who the user is: one tap '
      'imports it, in order, with its photos and voice notes', (tester) async {
    final share = export(chatText);
    await start(tester, share);
    expect(find.text('5 messages'), findsOneWidget);
    expect(find.text('Asha Iyer'), findsNWidgets(2),
        reason: 'the person, and one of the two names');
    expect(
        tester.widget<RadioGroup<String>>(find.byType(RadioGroup<String>))
            .groupValue,
        'Ravi');

    await tester.tap(find.text('Import'));
    await settle(tester, find.textContaining('Imported from WhatsApp.'));
    expect(find.byType(ChatScreen), findsOneWidget);
    expect(find.text('Imported 5 messages'), findsOneWidget);
    expect(find.textContaining('Imported from WhatsApp.'), findsOneWidget);

    final got = await rows(tester);
    expect([for (final m in got) (m.authorUserId, m.body, m.contentType)], [
      (peer, 'Hi Ravi', 'text/plain'),
      (me, 'Hello', 'text/plain'),
      (peer, 'at the beach', 'image/jpeg'),
      (peer, '', kVoiceNoteType),
      (me, '<Media omitted>', 'text/plain'),
    ]);
    final photo =
        pb.ChatPayload.fromBuffer(got[2].attachments!).attachments.single;
    expect((photo.width, photo.height, photo.sizeBytes.toInt()), (640, 480, 3));
    expect(photo.url,
        '${tmp.path}/assets/imported/$me/$dm/IMG-20240313-WA0001.jpg');
    expect(Directory(share.dir!).existsSync(), isFalse);
    expect(find.byIcon(Icons.check), findsNothing, reason: 'no ticks');
    // What WhatsApp left out reads as a note, and goes nowhere.
    expect(find.textContaining('Photo or file not in the WhatsApp export'),
        findsOneWidget);
    expect(find.textContaining('<Media omitted>'), findsNothing);
    expect(ChatService.canForward(got[4]), isFalse);
    expect(ChatService.canForward(got[0]), isTrue);
    // The chat is still marking itself read, on a busy computer.
    await settle(tester);
  });

  testWidgets('nothing of it leaves the phone', (tester) async {
    await start(tester, export(chatText));
    await tester.tap(find.text('Import'));
    await settle(tester);

    // Opening the chat reads it: no receipt goes out for it.
    expect(await tester.runAsync(() => store.db.query('outbound_ops')),
        isEmpty);
    final hello = find.textContaining('Hello', findRichText: true);
    await tester.longPress(hello);
    await settle(tester);
    expect(find.text('1'), findsOneWidget, reason: 'selected');
    expect(find.byTooltip('Reply'), findsNothing);
    expect(find.text('👍'), findsNothing, reason: 'no reaction bar');
    expect(find.byTooltip('Star'), findsOneWidget);
    await tester.tap(find.byTooltip('More options'));
    await settle(tester);
    expect(find.text('Edit'), findsNothing);
    expect(find.text('Info'), findsNothing);
    expect(find.text('Copy'), findsOneWidget);

    await tester.runAsync(() => chat.report(peer, channelId: dm));
    final sent = jsonDecode(requests.last.body) as Map<String, dynamic>;
    expect(jsonEncode(sent), isNot(contains('Hello')));
  });

  testWidgets(
      'first without media, then with: the files fill in, nothing doubles; '
      'clearing the chat deletes them', (tester) async {
    await tester.runAsync(openStore);
    final bare = chatText
        .replaceAll(RegExp(r'\S+ \(file attached\)'), '<Media omitted>');
    Future<int> import(String text) async {
      final file = File('${tmp.path}/x.txt')..writeAsStringSync(text);
      return importWhatsAppChat(
        chat,
        (await readWhatsAppChat(file.path))!,
        self: me,
        peer: peer,
        peerName: 'Asha Iyer',
        mine: 'Ravi',
      );
    }

    await tester.runAsync(() async {
      expect(await import(bare), 5);
      expect(calls, isEmpty, reason: 'no files to copy');
      expect(await import(chatText), 2);
      expect(await import(chatText), 0);
      expect(calls, hasLength(1), reason: 'their files are here already');
      expect(await store.fetchChannelMessages(dm), hasLength(5));

      final dir = await AssetCache.importedDir(me, dm);
      expect(dir.listSync(), hasLength(2));
      await chat.clearMessages(dm);
      expect(dir.existsSync(), isFalse);
      await store.close();
    });
  });

  testWidgets('no room on the phone: said so, and nothing is added',
      (tester) async {
    unpack = (_) => throw PlatformException(code: 'no_space');
    await start(tester, export(chatText));
    await tester.tap(find.text('Import'));
    await settle(tester);
    expect(find.textContaining("There isn't enough space"), findsOneWidget);
    expect(find.text('Import'), findsOneWidget, reason: 'still here');
    expect(await rows(tester), isEmpty);
  });

  testWidgets('what the export does not say is asked', (tester) async {
    await start(
        tester,
        export('03/04/24, 10:00 - Ash: x\n03/04/24, 10:01 - Ravi: y',
            name: 'WhatsApp Chat.txt'));
    FilledButton button() => tester.widget(find.byType(FilledButton));
    expect(button().onPressed, isNull);

    await tester.tap(find.text('Choose a person'));
    await settle(tester);
    expect(find.text('Message yourself'), findsNothing);
    await tester.tap(find.text('Asha Iyer'));
    await settle(tester);
    await tester.tap(find.text('Ravi'));
    await tester.pump();
    expect(button().onPressed, isNull, reason: 'the date reads either way');
    await tester.ensureVisible(find.text('March 4, 2024'));
    await tester.tap(find.text('March 4, 2024'));
    await settle(tester);
    expect(find.textContaining('March 4, 2024 to March 4, 2024'),
        findsOneWidget);

    await tester.tap(find.text('Import'));
    await settle(tester);
    final got = await rows(tester);
    expect([for (final m in got) m.authorUserId], [peer, me]);
    expect(DateTime.fromMillisecondsSinceEpoch(got.first.displayTimestampMs),
        DateTime(2024, 3, 4, 10));
  });

  testWidgets('a group, or no chat at all, can still go as a file',
      (tester) async {
    await start(
        tester,
        export('13/03/24, 10:00 - A: x\n13/03/24, 10:01 - B: y\n'
            '13/03/24, 10:02 - C: z'));
    expect(find.textContaining('This is a group chat'), findsOneWidget);
    await tester.tap(find.text('Send it as a file instead'));
    await settle(tester);
    expect(calls.single.arguments, containsPair('asFiles', true));
  });
}

class _Auth extends AuthService {
  _Auth()
      : super(
          client: AuthClient(baseUrl: Uri.parse('https://example.invalid')),
          storage: _NoStorage(),
        );

  @override
  String? get currentUserId => me;
}

class _NoStorage implements FlutterSecureStorage {
  @override
  dynamic noSuchMethod(Invocation invocation) async => null;
}

class _Offline implements Transport {
  @override
  TransportState get currentState => TransportState.disconnected;

  @override
  Stream<TransportState> get state => const Stream.empty();

  @override
  Stream<AckFrame> get acks => const Stream.empty();

  @override
  Future<void> send(OutboundFrame frame) async {}
}
