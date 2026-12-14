/// Live location's bubble and the chat-info switch (SYNC_PROTOCOL §21).
library;

import 'package:fixnum/fixnum.dart' as fixnum;
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:vartalap/screens/chat/live_location.dart';
import 'package:vartalap/screens/chat/rich_messages.dart';
import 'package:vartalap/screens/chat_info/live_location_controls.dart';
import 'package:vartalap/services/live_location.dart';
import 'package:vartalap/utils/rich_message.dart';
import 'package:vartalap/widgets/location_map.dart';
import 'package:vartalap_proto/vartalap_proto.dart' as pb;
import 'package:vartalap_store/vartalap_store.dart';
import 'package:vartalap_sync/vartalap_sync.dart';
import 'package:vartalap_transport/vartalap_transport.dart'
    show InboundEnvelope, uuidBytes;

const _self = 'aaaaaaaaa';
const _peer = 'bbbbbbbbb';

class _FakePlatform extends LiveLocationPlatform {
  @override
  Future<String> start(
          {bool background = false,
          String? refusedTitle,
          String? title}) async =>
      'started';

  @override
  Future<void> changed() async {}
}

void main() {
  setUpAll(sqfliteFfiInit);

  late ChatStore store;
  late LiveLocation live;
  final dm = dmChannelId(_self, _peer);

  /// sqflite_ffi answers off the widget-test clock: a real-time breather
  /// between pumps.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 4; i++) {
      await tester.pump();
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)));
    }
    await tester.pump();
  }

  Future<T> q<T>(WidgetTester tester, Future<T> Function() body) async =>
      (await tester.runAsync(body)) as T;

  Future<void> open(WidgetTester tester) async {
    await tester.runAsync(() async {
      store = await ChatStore.open(path: inMemoryDatabasePath);
      await store.insertChannel(
          channelId: dm, kind: 'one_to_one', ownerUserId: _self, createdAt: 1);
      live = LiveLocation(
          store: store,
          selfUserId: _self,
          tick: () {},
          platform: _FakePlatform());
    });
    LiveLocation.instance = live;
    addTearDown(() async {
      LiveLocation.instance = null;
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(store.close);
    });
  }

  Widget card(String body, {bool mine = false, String? messageId}) =>
      MaterialApp(
        home: Scaffold(
          body: RichMessageView(
            contentType: kLiveLocationType,
            body: body,
            tint: Colors.black,
            messageId: messageId,
            mine: mine,
          ),
        ),
      );

  group('bubble', () {
    testWidgets("someone else's share: until when, how fresh, View",
        (tester) async {
      await open(tester);
      final now = DateTime.now().millisecondsSinceEpoch;
      await tester.pumpWidget(card(
        LiveShare(
          untilMs: now + 3600000,
          point: const GeoPoint(12.9, 77.6),
          atMs: now - 2 * 60000 - 5000,
        ).encode(),
        messageId: 'm1',
      ));
      expect(find.text('Live location'), findsOneWidget);
      expect(find.textContaining('Live until '), findsOneWidget);
      expect(find.text('Updated 2 min ago'), findsOneWidget);
      expect(find.text('View'), findsOneWidget);
      expect(find.text('Stop sharing'), findsNothing);
      final map = tester.widget<MapThumbnail>(find.byType(MapThumbnail));
      expect((map.point.lat, map.point.lng, map.ended), (12.9, 77.6, false));
      expect(find.text(kOsmAttribution), findsOneWidget);
    });

    testWidgets('ended, waiting and unreadable shares say so', (tester) async {
      await open(tester);
      final now = DateTime.now().millisecondsSinceEpoch;
      await tester.pumpWidget(card(
          LiveShare(untilMs: now + 60000, endedMs: now).encode(),
          messageId: 'm1'));
      expect(find.text('Live location ended'), findsOneWidget);
      expect(find.text('View'), findsNothing, reason: 'nothing to show');
      expect(find.byType(MapThumbnail), findsNothing);

      await tester.pumpWidget(card(
          LiveShare(
                  untilMs: now + 60000,
                  endedMs: now,
                  point: const GeoPoint(12.9, 77.6),
                  atMs: now)
              .encode(),
          messageId: 'm4'));
      expect(tester.widget<MapThumbnail>(find.byType(MapThumbnail)).ended,
          isTrue,
          reason: 'the last position, greyed');

      await tester.pumpWidget(
          card(LiveShare(untilMs: now + 60000).encode(), messageId: 'm2'));
      expect(find.text('Waiting for the first position'), findsOneWidget);

      await tester.pumpWidget(card('{oops', messageId: 'm3'));
      expect(find.text('Unreadable location'), findsOneWidget);
    });

    testWidgets('our own share: Stop sharing, after a confirm, ends it',
        (tester) async {
      await open(tester);
      await q(tester, () => live.share(dm, const Duration(hours: 1)));
      final s = (await q(tester, live.shares)).single;
      await tester.pumpWidget(
          card(s.share.encode(), mine: true, messageId: s.messageId));
      expect(find.textContaining('Updated'), findsNothing,
          reason: "WhatsApp's own bubble says only until when");

      await tester.tap(find.text('Stop sharing'));
      await tester.pumpAndSettle();
      expect(find.text('Stop sharing live location?'), findsOneWidget);
      await tester.tap(find.text('Stop'));
      await settle(tester);
      expect(await q(tester, live.shares), isEmpty);
    });

    testWidgets('View opens the position with Open in Maps', (tester) async {
      await open(tester);
      final now = DateTime.now().millisecondsSinceEpoch;
      final id = await q(tester, () async {
        const id = '0190aaaa-bbbb-7ccc-8ddd-000000000001';
        await store.applyInboundMessage(
          localUserId: _self,
          channelId: dm,
          opId: '0190aaaa-bbbb-7ccc-8ddd-000000000002',
          messageId: id,
          senderUserId: _peer,
          body: LiveShare(
                  untilMs: now + 3600000,
                  point: const GeoPoint(12.9, 77.6, accuracyM: 20),
                  atMs: now)
              .encode(),
          contentType: kLiveLocationType,
          attachments: null,
          forwardSource: null,
          replyToMessageId: null,
          clientTimestampMs: now,
          serverTimestampMs: now,
          nowMs: now,
        );
        return id;
      });
      final body = (await q(tester, () => store.fetchMessage(id)))!.body!;
      await tester.pumpWidget(card(body, messageId: id));
      await tester.tap(find.text('View'));
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);
      expect(find.text('Open in Maps'), findsOneWidget);
      expect(find.textContaining('Updated just now'), findsOneWidget);
      expect(find.text('Stop sharing'), findsNothing);

      // A newer position moves the pin, and the map follows it.
      LatLng pin() => tester
          .widget<MarkerLayer>(find.byType(MarkerLayer))
          .markers
          .single
          .point;
      expect(pin(), const LatLng(12.9, 77.6));
      await q(
          tester,
          () => live.apply(
                InboundEnvelope(
                  opId: '0190aaaa-bbbb-7ccc-8ddd-000000000003',
                  channelId: dm,
                  senderUserId: _peer,
                  payload: const [],
                  serverTimestampMs: now + 60000,
                ),
                pb.ChatPayload(
                  type: pb.ChatPayloadType.TYPE_LIVE_LOCATION_UPDATE,
                  messageId: uuidBytes(id),
                  liveLocationPoint: pb.LiveLocationPoint(
                      lat: 12.95,
                      lng: 77.65,
                      atMs: fixnum.Int64(now + 60000)),
                ),
              ));
      await settle(tester);
      expect(pin(), const LatLng(12.95, 77.65));
      expect(
          MapCamera.of(tester.element(find.byType(MarkerLayer))).center,
          const LatLng(12.95, 77.65));
    });
  });

  group("the chat's map", () {
    const group = '0190aaaa-bbbb-7ccc-8ddd-eeeeffff0000';
    const asha = 'ccccccccc';
    final names = {_peer: 'Rahul', asha: 'Asha'};

    /// [from]'s running share in the group, at [lat].
    Future<String> theirs(WidgetTester tester, String from, double lat,
            String id) =>
        q(tester, () async {
          final now = DateTime.now().millisecondsSinceEpoch;
          await store.applyInboundMessage(
            localUserId: _self,
            channelId: group,
            opId: id.replaceRange(35, 36, 'f'),
            messageId: id,
            senderUserId: from,
            body: LiveShare(
                    untilMs: now + 3600000,
                    point: GeoPoint(lat, 77.6),
                    atMs: now - 2 * 60000 - 5000)
                .encode(),
            contentType: kLiveLocationType,
            attachments: null,
            forwardSource: null,
            replyToMessageId: null,
            clientTimestampMs: now,
            serverTimestampMs: now,
            nowMs: now,
          );
          return id;
        });

    testWidgets(
        'everyone sharing, you first, each as their photo; a row centres '
        'on them; Show everyone fits them all; Stop sharing stops ours',
        (tester) async {
      await open(tester);
      await q(
          tester,
          () => store.insertChannel(
              channelId: group,
              kind: 'group',
              ownerUserId: _self,
              createdAt: 1,
              name: 'Family'));
      final rahul = await theirs(
          tester, _peer, 12.90, '0190aaaa-bbbb-7ccc-8ddd-000000000011');
      await theirs(tester, asha, 12.95, '0190aaaa-bbbb-7ccc-8ddd-000000000021');
      await q(
          tester,
          () => live.share(group, const Duration(minutes: 15),
              point: const GeoPoint(12.92, 77.6)));
      final mine = (await q(tester, live.shares)).single.messageId;

      // A phone's screen: 360 x 760.
      tester.view.physicalSize = const Size(1080, 2280);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
          home: LiveLocationScreen(
              messageId: rahul,
              live: live,
              nameOf: (id) => names[id] ?? '?',
              photoOf: (_) => null)));
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);

      final pins = tester.widgetList<PersonPin>(find.byType(PersonPin));
      expect(pins.map((p) => p.name).toSet(), {'You', 'Rahul', 'Asha'});
      double top(String name) =>
          tester.getTopLeft(find.widgetWithText(ListTile, name)).dy;
      expect(top('You'), lessThan(top('Rahul')), reason: 'you first');
      expect(top('Rahul'), lessThan(top('Asha')));
      expect(find.textContaining('Live until '), findsNWidgets(3));
      expect(find.textContaining('Updated 2 min ago'), findsNWidgets(2));
      expect(find.textContaining('Updated just now'), findsOneWidget);

      MapCamera camera() =>
          MapCamera.of(tester.element(find.byType(MarkerLayer)));
      bool everyoneInView() => [12.90, 12.92, 12.95]
          .every((lat) => camera().visibleBounds.contains(LatLng(lat, 77.6)));
      expect(everyoneInView(), isTrue, reason: 'it opens on everyone');

      // Three people's rows scroll under the map.
      await tester.ensureVisible(find.widgetWithText(ListTile, 'Asha'));
      await tester.tap(find.widgetWithText(ListTile, 'Asha'));
      await settle(tester);
      expect(camera().center, const LatLng(12.95, 77.6));

      await tester.tap(find.byTooltip('Show everyone'));
      await settle(tester);
      expect(everyoneInView(), isTrue);

      await tester.tap(find.text('Stop sharing'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Stop'));
      await settle(tester);
      final ended = LiveShare.parse(
          (await q(tester, () => store.fetchMessage(mine)))!.body)!;
      expect(ended.endedMs, isNotNull);
      expect(find.text('Stop sharing'), findsNothing);
    });

    testWidgets("the bubble's pin is its sharer's photo, and it moves",
        (tester) async {
      await open(tester);
      final now = DateTime.now().millisecondsSinceEpoch;
      Widget bubble(double lat) => MaterialApp(
            home: Scaffold(
              body: RichMessageView(
                contentType: kLiveLocationType,
                body: LiveShare(
                        untilMs: now + 3600000,
                        point: GeoPoint(lat, 77.6),
                        atMs: now)
                    .encode(),
                tint: Colors.black,
                messageId: 'm1',
                authorUserId: _peer,
                nameOf: (id) => names[id] ?? '?',
                photoOf: (_) => null,
              ),
            ),
          );
      await tester.pumpWidget(bubble(12.9));
      expect(tester.widget<PersonPin>(find.byType(PersonPin)).name, 'Rahul');
      expect(find.text('R'), findsOneWidget, reason: 'initials, no photo');
      LatLng pin() => tester
          .widget<MarkerLayer>(find.byType(MarkerLayer))
          .markers
          .single
          .point;
      expect(pin(), const LatLng(12.9, 77.6));
      final map = tester.state(find.byType(FlutterMap));
      await tester.pumpWidget(bubble(12.91));
      expect(pin(), const LatLng(12.91, 77.6));
      expect(tester.state(find.byType(FlutterMap)), same(map),
          reason: 'the same map moves: a new one shows blank tiles first');
      expect(
          MapCamera.of(tester.element(find.byType(MarkerLayer))).center,
          const LatLng(12.91, 77.6),
          reason: 'the bubble map follows');
    });
  });

  group('chat info', () {
    Widget controls({required Future<bool> Function() ask}) => MaterialApp(
          home: Scaffold(
            body: ListView(children: [
              LiveLocationControls(
                channelId: dm,
                peerUserId: _peer,
                peerName: 'Rahul',
                live: live,
                askAllTheTime: ask,
              ),
            ]),
          ),
        );

    Future<List<pb.ChatPayload>> queued(WidgetTester tester) => q(
        tester,
        () async => [
              for (final r
                  in await store.db.query('outbound_ops', orderBy: 'rowid'))
                pb.ChatPayload.fromBuffer(r['payload'] as List<int>)
            ]);

    testWidgets(
        'the switch asks for "all the time", then allows Rahul and '
        'tells his phone; off revokes', (tester) async {
      await open(tester);
      var asked = 0;
      await tester.pumpWidget(controls(ask: () async {
        asked++;
        return true;
      }));
      await settle(tester);
      final tile = find.text('Let Rahul turn on my live location');
      expect(tile, findsOneWidget);
      expect(tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
          isFalse);

      await tester.tap(tile);
      await tester.pumpAndSettle();
      expect(find.textContaining('Allow all the time'), findsOneWidget);
      await tester.tap(find.text('Continue'));
      await settle(tester);
      expect(asked, 1);
      expect(tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
          isTrue);
      expect(await q(tester, () => live.allows(_peer)), isTrue);
      final [permission] = await queued(tester);
      expect(permission.liveLocationAllowed, isTrue);

      await tester.tap(tile);
      await settle(tester);
      expect(await q(tester, () => live.allows(_peer)), isFalse);
      expect((await queued(tester)).last.liveLocationAllowed, isFalse);
    });

    testWidgets('without "all the time" the switch stays off', (tester) async {
      await open(tester);
      await tester.pumpWidget(controls(ask: () async => false));
      await settle(tester);
      await tester.tap(find.text('Let Rahul turn on my live location'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Continue'));
      await settle(tester);
      expect(tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
          isFalse);
      expect(await q(tester, () => live.allows(_peer)), isFalse);
      expect(await queued(tester), isEmpty);
    });

    testWidgets(
        'when Rahul allows us: Turn on asks his phone for the time '
        'picked', (tester) async {
      await open(tester);
      await q(tester, () async {
        final allow = pb.ChatPayload(
            version: 1,
            type: pb.ChatPayloadType.TYPE_LIVE_LOCATION_PERMISSION,
            liveLocationAllowed: true);
        await live.apply(
            InboundEnvelope(
              opId: '0190aaaa-bbbb-7ccc-8ddd-000000000003',
              channelId: dm,
              senderUserId: _peer,
              payload: allow.writeToBuffer(),
            ),
            allow);
      });
      await tester.pumpWidget(controls(ask: () async => true));
      await settle(tester);
      expect(find.text("Rahul's live location"), findsOneWidget);
      await tester.tap(find.text('Turn on'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('1 hour'));
      await settle(tester);
      final [control] = await queued(tester);
      expect(control.type, pb.ChatPayloadType.TYPE_LIVE_LOCATION_CONTROL);
      expect(control.liveLocationDurationSec, 3600);
    });
  });

  group('location request (§21.6)', () {
    testWidgets(
        "the receiver's card shares with its mode; the asker's only says "
        'what they asked', (tester) async {
      final shared = <bool>[];
      Widget request(String type, {bool mine = false}) => MaterialApp(
            home: Scaffold(
              body: RichMessageView(
                contentType: type,
                body: locationRequestBody(live: type != kLocationRequestType),
                tint: Colors.black,
                mine: mine,
                authorUserId: _peer,
                nameOf: (id) => id == _peer ? 'Rahul' : '?',
                onShareLocation: shared.add,
              ),
            ),
          );

      await tester.pumpWidget(request(kLiveLocationRequestType));
      expect(find.text('Rahul asked for your live location'), findsOneWidget);
      await tester.tap(find.text('Share live location'));
      expect(shared, [true]);

      await tester.pumpWidget(request(kLocationRequestType));
      expect(find.text('Rahul asked for your location'), findsOneWidget);
      await tester.tap(find.text('Share location'));
      await tester.tap(find.text('Rahul asked for your location'));
      expect(shared, [true, false, false], reason: 'the whole card is Share');

      await tester.pumpWidget(request(kLocationRequestType, mine: true));
      expect(find.text('You asked for their location'), findsOneWidget);
      expect(find.text('Share location'), findsNothing);
      await tester.tap(find.text('You asked for their location'));
      expect(shared, hasLength(3));
    });

    Future<void> ask(WidgetTester tester, List<bool> sent) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => askForLocation(context,
                  peerUserId: _peer,
                  peerName: 'Rahul',
                  send: (live) async => sent.add(live)),
              child: const Text('ask'),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('ask'));
      await settle(tester);
      await tester.pumpAndSettle();
    }

    testWidgets('Request location asks for now or live', (tester) async {
      await open(tester);
      final sent = <bool>[];
      await ask(tester, sent);
      expect(find.text('Current location'), findsOneWidget);
      expect(find.textContaining('Turn on'), findsNothing,
          reason: 'Rahul has not allowed it');
      await tester.tap(find.text('Live location'));
      await tester.pumpAndSettle();
      await ask(tester, sent);
      await tester.tap(find.text('Current location'));
      await tester.pumpAndSettle();
      expect(sent, [true, false]);
    });

    testWidgets('a contact who lets us turn theirs on is offered that too',
        (tester) async {
      await open(tester);
      await q(tester, () async {
        final allow = pb.ChatPayload(
            version: 1,
            type: pb.ChatPayloadType.TYPE_LIVE_LOCATION_PERMISSION,
            liveLocationAllowed: true);
        await live.apply(
            InboundEnvelope(
              opId: '0190aaaa-bbbb-7ccc-8ddd-000000000003',
              channelId: dm,
              senderUserId: _peer,
              payload: allow.writeToBuffer(),
            ),
            allow);
      });
      final sent = <bool>[];
      await ask(tester, sent);
      await tester.tap(find.text("Turn on Rahul's live location"));
      await tester.pumpAndSettle();
      await tester.tap(find.text('1 hour'));
      await settle(tester);
      expect(sent, isEmpty, reason: 'no request message: it just turns on');
      final ops = await q(tester, () => store.db.query('outbound_ops'));
      final control = pb.ChatPayload.fromBuffer(
          ops.single['payload'] as List<int>);
      expect(control.type, pb.ChatPayloadType.TYPE_LIVE_LOCATION_CONTROL);
      expect(control.liveLocationDurationSec, 3600);
    });
  });
}
