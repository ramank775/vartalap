/// Headless golden path, run against the strict mock server.
///
/// Boots the real service graph the way `lib/main.dart initializeApp()`
/// does — real [ChatStore] on a temp file (WAL path, not `:memory:`),
/// real [WsTransport] / [RestTransport] / [AuthClient] / [SyncScheduler]
/// / [InboundReceiver], the app's own [AuthService] + [ChatService] —
/// and drives it through the nine steps of the v3.0 golden path against
/// `tools/mock_server.dart` in strict mode.
///
/// This test is EXPECTED TO FAIL today. The mock enforces
/// docs/SYNC_PROTOCOL.md and docs/AUTH_CONTRACT.md; the client violates
/// four clauses of them. Each red assertion names the clause. Do not
/// "fix" the test — fix the client.
///
/// Each step is its own `test()` inside one ordered group sharing a
/// single harness, so one red step does not hide the eight others.
library vartalap.golden_path_test;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:vartalap/main.dart' show freshSyncPointer, pullPendingPages;
import 'package:vartalap/services/message_crypto.dart';
import 'package:vartalap/services/asset_cache.dart';
import 'package:vartalap/services/auth_service.dart';
import 'package:vartalap/services/chat_service.dart';
import 'package:vartalap/services/push_service.dart';
import 'package:vartalap_crypto/vartalap_crypto.dart';
import 'package:vartalap_proto/vartalap_proto.dart' as pb;
import 'package:vartalap_store/vartalap_store.dart';
import 'package:vartalap_sync/vartalap_sync.dart';
import 'package:vartalap_transport/vartalap_transport.dart';

import '../tools/mock_server.dart';
import 'core_process.dart';
import 'fake_unified_push.dart';

const String phoneA = '+15550100001';
const String phoneB = '+15550100002';
const String peerPhone = '+10000000000'; // the mock's seed peer
const String usernameA = 'golden_alice';
const String usernameB = 'golden_bob';

/// A real 1x1 PNG, so the mock signs `image/png` and the bytes that
/// come back out of the blob store can be compared to what went in.
final Uint8List onePixelPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmM'
  'IQAAAABJRU5ErkJggg==',
);

String attachmentChannelId = '';
String attachmentMessageId = '';
const Duration budget = Duration(seconds: 10);

/// A send the server accepted. `sent` OR any later lifecycle state:
/// the simulated recipient's phone sends its delivery receipt as soon
/// as it opens the message (decision 218, mock_server `_peerReceive`),
/// and SPIKE_A_SCHEMA §5.1 makes the lifecycle monotonic, so
/// `applyAckSuccess` must not pull the row back down to `sent`.
/// `rejected` is deliberately excluded.
final Matcher isAcked = isIn(const [
  MessageState.sent,
  MessageState.delivered,
  MessageState.read,
]);

late _Harness h;
late String userIdA;
late ChatStore storeA;
late String peerUserId;
String dmChannel = '';
String groupChannelId = '';
String peerCreatedChannelId = '';
String extraMemberId = '';
String keyedDmChannel = '';
String peerMessageId = '';
String rolesChannelId = '';
String succeededChannelId = '';

void main() => goldenPath();

/// [rust]: the phone sends by way of the Rust core (golden_path_rust_test.dart).
void goldenPath({bool rust = false}) {
  _rust = rust;
  group('golden path (strict mock)', skip: rust ? skipCore : null, () {
    setUpAll(() async {
      h = await _Harness.boot();
    });

    tearDownAll(() async {
      await h.shutdown();
    });

    // ---- 1 --------------------------------------------------------------
    test('1. OTP send → verify → logged in', () async {
      await h.login(phoneA);

      expect(
        h.authService.isLoggedIn,
        isTrue,
        reason: 'AUTH_CONTRACT §3.2: a successful otp/verify must leave '
            'AuthService logged in (accesskey + user_id in memory).',
      );
      userIdA = h.authService.currentUserId ?? '';
      expect(
        RegExp(r'^[0-9a-f]{9}$').hasMatch(userIdA),
        isTrue,
        reason: 'AUTH_CONTRACT §2: user_id is exactly 9 lowercase hex '
            'characters (36 bits). Got "$userIdA".',
      );
    });

    // ---- 1b -------------------------------------------------------------
    test('1b. USERNAME_REQUIRED gate blocks channels until username set',
        () async {
      expect(
        h.authService.username,
        isNull,
        reason: 'AUTH_CONTRACT §3.2: otp/verify never picks a username; a '
            'fresh signup comes back with username: null.',
      );

      // Every non-exempt authenticated route is 403 while the handle is
      // unset — contact discovery is the one the picker hits first.
      AuthClientException? blocked;
      try {
        await h.chat.discoverContacts(
          normalizedPhones: const [peerPhone],
          contactBookNamesByPhone: const {peerPhone: 'Seed Peer'},
        );
      } on AuthClientException catch (e) {
        blocked = e;
      }
      expect(
        blocked?.statusCode,
        403,
        reason: 'AUTH_CONTRACT §2.4: every authenticated route except the '
            'users/me + username/check + auth/* exempt list must answer '
            '403 USERNAME_REQUIRED while username is null. Got '
            '${blocked?.statusCode} ${blocked?.errorCode}.',
      );
      expect(blocked?.errorCode, 'USERNAME_REQUIRED');

      // The mandatory step: PATCH /v3.0/users/me. It is on the exempt
      // list, so it works from inside the gate.
      await h.authService.setUsername(usernameA);
      expect(h.authService.username, usernameA);
      final patches = h.mock.requests
          .where((r) => r.method == 'PATCH' && r.path == '/v3.0/users/me')
          .toList();
      expect(
        patches.map((r) => r.body['username']),
        contains(usernameA),
        reason: 'AUTH_CONTRACT §4.5: PATCH /v3.0/users/me is the only path '
            'that writes username.',
      );

      // …and the gate is down.
      final contacts = await h.chat.discoverContacts(
        normalizedPhones: const [peerPhone],
        contactBookNamesByPhone: const {peerPhone: 'Seed Peer'},
      );
      expect(
        contacts,
        isNotEmpty,
        reason: 'AUTH_CONTRACT §2.4: with a username set the gate lifts and '
            'the previously-403 route succeeds.',
      );
    });

    // ---- 2 --------------------------------------------------------------
    test('2. discover peer → start DM → the id is derived, nothing is created',
        () async {
      final contacts = await h.chat.discoverContacts(
        normalizedPhones: const [peerPhone],
        contactBookNamesByPhone: const {peerPhone: 'Seed Peer'},
      );
      peerUserId = h.mock.seedPeer.userId;
      expect(
        contacts.map((c) => c.userId),
        contains(peerUserId),
        reason: 'AUTH_CONTRACT §7.2: POST /v3.0/contacts/lookup must return '
            'the peer for the submitted SHA-256 phone hash.',
      );

      dmChannel = await h.chat.startDirectMessage(
        localUserId: userIdA,
        peerUserId: peerUserId,
        peerName: 'Seed Peer',
      );
      expect(
        dmChannel,
        dmChannelId(userIdA, peerUserId),
        reason: 'SYNC_PROTOCOL §11.3 (trim 4): the DM id is derived from the '
            'pair — "d" + sha256(min || 0x00 || max)[0:31] — so both sides '
            'compute it without asking anyone.',
      );
      final local = await h.channelRow(dmChannel);
      expect(
        local?['kind'],
        'one_to_one',
        reason: 'the local projection still calls a DM a one_to_one; only '
            'the id scheme and the server-side row changed.',
      );

      await _pump();
      expect(
        h.channelPosts(dmChannel),
        isEmpty,
        reason: 'SYNC_PROTOCOL §11.3 (trim 4): a DM is never created. '
            'Opening one must not touch the network at all — no '
            'POST /v3.0/channels, ever.',
      );
      expect(
        h.mock.state.channels.containsKey(dmChannel),
        isFalse,
        reason: 'and the server holds no row for it: membership is a pure '
            'function of the id.',
      );
    });

    // ---- 2b -------------------------------------------------------------
    test('2b. find peer by @username (keyed) → contact upserted → DM',
        () async {
      // No key supplied: the handle exists but is gated (§4.5/§7.6).
      AuthClientException? gated;
      try {
        await h.chat.findByUsername(keyedPeerUsername);
      } on AuthClientException catch (e) {
        gated = e;
      }
      expect(
        gated?.errorCode,
        'USERNAME_KEY_REQUIRED',
        reason: 'CONTRACT ADDITION (mock_server._handleGetUserByUsername): a '
            '*missing* key answers 404 USERNAME_KEY_REQUIRED so the picker '
            'knows to show its Key field. Got ${gated?.errorCode}.',
      );

      // Wrong key: indistinguishable from "no such handle" (§7.6).
      AuthClientException? wrong;
      try {
        await h.chat.findByUsername(keyedPeerUsername, key: '0000');
      } on AuthClientException catch (e) {
        wrong = e;
      }
      expect(
        wrong?.errorCode,
        'USER_NOT_FOUND',
        reason: 'AUTH_CONTRACT §7.6: a wrong key MUST NOT be reported '
            'differently from a nonexistent username.',
      );

      final found =
          await h.chat.findByUsername(keyedPeerUsername, key: keyedPeerKey);
      expect(found.userId, keyedPeerUserId);
      expect(found.username, keyedPeerUsername);
      expect(
        found.displayLabel,
        'Keyed Peer (@$keyedPeerUsername)',
        reason: 'AUTH_CONTRACT §2.4: with no contact-book entry the label '
            'is their own name and handle. Never a phone number.',
      );

      final cached = (await h.store.fetchContacts())
          .where((c) => c.userId == keyedPeerUserId)
          .toList();
      expect(
        cached,
        isNotEmpty,
        reason: 'AUTH_CONTRACT §7.6 + §2.2: the client caches the resolved '
            '(username → user_id) pair as a local contact row.',
      );

      keyedDmChannel = await h.chat.startDirectMessage(
        localUserId: userIdA,
        peerUserId: keyedPeerUserId,
        peerName: found.displayLabel,
      );
      final local = await h.channelRow(keyedDmChannel);
      expect(local?['kind'], 'one_to_one');
      expect(keyedDmChannel, dmChannelId(userIdA, keyedPeerUserId));
      await _pump();
      expect(
        h.channelPosts(keyedDmChannel),
        isEmpty,
        reason: 'the username key gates the LOOKUP (§7.6) and nothing else: '
            'once the handle resolves to a user_id the DM is derived like '
            'any other, with no create to gate.',
      );
    });

    // ---- 2c -------------------------------------------------------------
    test('2c. invite the peer → the peer accepts → connected (decision 219)',
        () async {
      await h.chat.sendInvite(peerUserId);
      final posted = h.mock.requests
          .where((r) => r.path == '/v3.0/channels/invites')
          .toList();
      expect(posted.map((r) => r.status), [200],
          reason: 'SYNC_PROTOCOL §23.2: POST /v3.0/channels/invites');
      expect(h.mock.state.invitedTo(dmChannel), [peerUserId]);
      expect((await h.store.fetchInvites()).map((i) => i.toUser),
          [peerUserId]);

      expect(h.mock.acceptInvite(dmChannel, peerUserId), isTrue);
      await h.waitForAsync(
          () async => (await h.chat.connectedUsers())?.contains(peerUserId) ?? false);
      expect(await h.store.fetchInvites(), isEmpty,
          reason: 'INVITE_ANSWERED accepted takes the invite away and '
              'connects the pair on the phone');
    });

    // ---- 3 --------------------------------------------------------------
    test('3. send text → ACK_SUCCESS → message_state=sent, the wire carries '
        'only ciphertext and the peer opens the proto',
        () async {
      // Nothing to reconcile: there is no server-side DM row to line up
      // with, and the derivation check the server runs instead needs
      // only the `peer` the envelope already carries.
      final msg = await h.sendAndSettle(dmChannel, 'hello from golden path');

      expect(
        msg?.state,
        isAcked,
        reason: 'SYNC_PROTOCOL §5.3 + §8.1: a WS_OP must be answered '
            'ACK_SUCCESS and the local row promoted pending→sending→sent. '
            'State is ${msg?.state}. ${await h.opDebug(dmChannel)}',
      );

      final envs = h.mock.envelopes
          .where((e) => e.channelId == dmChannel)
          .toList();
      expect(
        envs,
        isNotEmpty,
        reason: 'SYNC_PROTOCOL §5.2: the message must reach the server as a '
            'WS_OP envelope.',
      );
      final wire = envs.last.payload;
      expect(
        [wire.first, _contains(wire, utf8.encode('hello from golden path'))],
        [kSealedMarker, isFalse],
        reason: 'Decision 188: a client payload is sealed (0x45 marker), never '
            'readable on the wire: ${_preview(wire)}. Server answered '
            '"${envs.last.rejectReason}".',
      );
      await h.waitFor(() => h.peerSaw(pb.ChatPayloadType.TYPE_MESSAGE_CREATE,
          body: 'hello from golden path'));
      expect(
        h.peerSaw(pb.ChatPayloadType.TYPE_MESSAGE_CREATE,
            body: 'hello from golden path'),
        isTrue,
        reason: 'SYNC_PROTOCOL §6a.1: inside the ciphertext the peer finds a '
            'ChatPayload protobuf.',
      );
    });

    // ---- 4 --------------------------------------------------------------
    test('4. two more messages on the same channel → all ACK_SUCCESS',
        () async {
      final second = await h.sendAndSettle(dmChannel, 'second message');
      final third = await h.sendAndSettle(dmChannel, 'third message');

      final outcomes = h.mock.envelopes
          .where((e) => e.channelId == dmChannel)
          .map((e) => e.rejectReason ?? 'ok')
          .join(', ');

      expect(
        [second?.state, third?.state],
        everyElement(isAcked),
        reason: 'SYNC_PROTOCOL §6a.3 step 5 (payload must be a ChatPayload '
            'proto) must hold for consecutive sends on one channel. '
            'Observed outcomes for this channel: $outcomes. '
            '${await h.opDebug(dmChannel)}',
      );
      final bodies = (await h.store.fetchChannelMessages(dmChannel))
          .reversed
          .map((m) => m.body)
          .where((b) => b == 'second message' || b == 'third message');
      expect(
        bodies,
        ['second message', 'third message'],
        reason: 'SYNC_PROTOCOL §6: the channel reads in server-timestamp '
            "order, and our own messages take the ACK's stamp.",
      );
      expect(
        [second!.serverTimestampMs, third!.serverTimestampMs],
        everyElement(isNotNull),
        reason: 'the ACK carries server_timestamp_ms and the sender stores '
            'it as the ordering key.',
      );
    });

    // ---- 5 --------------------------------------------------------------
    test('5. peer inbound → message, chat-list preview, op_id_seen', () async {
      final seen = <List<MessageRow>>[];
      final sub = h.chat.watchMessages(dmChannel).listen(seen.add);
      addTearDown(sub.cancel);
      await _pump();

      final injected = await h.mock.injectPeerMessage(
        channelId: dmChannel,
        body: 'ping from the peer',
      );
      peerMessageId = injected.messageId;

      // Wait on the EMISSION, not on the row. The row lands one
      // transaction before `_notify` fires, and the watcher's re-query
      // then crosses sqflite's background isolate — so polling
      // fetchMessage returns true while the emit is still in flight,
      // and under `flutter test`'s parallel files the assertion below
      // used to win that race. The stream only emits after the row is
      // there, so this subsumes the old wait.
      await h.waitFor(() => seen.any((batch) =>
          batch.any((m) => m.messageId == injected.messageId)));

      expect(
        seen.any((batch) =>
            batch.any((m) => m.messageId == injected.messageId)),
        isTrue,
        reason: 'SYNC_PROTOCOL §10.1: an inbound WS_PUSH must be projected '
            'into messages and surface on watchChannelMessages.',
      );

      final list = await h.store.fetchChannelList();
      final entry =
          list.where((e) => e.channelId == dmChannel).firstOrNull;
      expect(
        entry?.lastMessagePreview,
        'ping from the peer',
        reason: 'SPIKE_A_SCHEMA §13.1: the chat-list preview must follow the '
            'newest message. Got "${entry?.lastMessagePreview}".',
      );

      expect(
        await h.store.hasSeenOpId(dmChannel, injected.opId),
        isTrue,
        reason: 'SYNC_PROTOCOL §7.2: the receiver records the applied op_id '
            'in the channel op_id_seen set so a re-fanout is dropped.',
      );
    });

    // ---- 6 --------------------------------------------------------------
    test('6. group create → member added → group message ACK_SUCCESS',
        () async {
      groupChannelId = await h.chat.createGroup(
        name: 'Golden Group',
        creatorUserId: userIdA,
        memberUserIds: [peerUserId],
      );
      await h.waitFor(() => h.channelPosts(groupChannelId).isNotEmpty);
      final post = h.channelPosts(groupChannelId).firstOrNull;
      expect(
        post?.status,
        201,
        reason: 'SYNC_PROTOCOL §11.3: POST /v3.0/channels with kind="group" '
            'must be accepted. Got ${post?.status} (${post?.body}).',
      );
      // Decision 221: the peer is invited, and a member once it accepts,
      // which the server announces as ChannelMemberAdded.
      expect(h.mock.state.channels[groupChannelId]!.members, {userIdA});
      expect(h.mock.state.invitedTo(groupChannelId), [peerUserId]);
      expect(h.mock.acceptInvite(groupChannelId, peerUserId), isTrue);
      await h.waitForAsync(() async => (await h.store
              .fetchChannelMembers(groupChannelId))
          .any((m) => m.userId == peerUserId));

      // §10.2 ChannelCreated fanout: a channel somebody else created.
      // A group id is a UUID: 16 bytes on the wire (decision 218).
      peerCreatedChannelId = h.mock.state.generateUuid();
      h.mock.ensureChannel(
        channelId: peerCreatedChannelId,
        kind: 'group',
        ownerUserId: peerUserId,
        members: [peerUserId, userIdA],
        name: 'Peer Group',
        announce: true,
      );
      await h.waitForAsync(
          () async => (await h.channelRow(peerCreatedChannelId)) != null);
      expect(
        await h.channelRow(peerCreatedChannelId),
        isNotNull,
        reason: 'SYNC_PROTOCOL §10.2: a ChannelCreated server event '
            '(payload[0]==0x53) must materialize the channel locally.',
      );

      // §10.2 ChannelMemberAdded fanout.
      extraMemberId = h.mock.state.getOrCreateUser('+15550199999').userId;
      h.mock.addChannelMember(groupChannelId, extraMemberId);
      await h.waitForAsync(() async => (await h.store
              .fetchChannelMembers(groupChannelId))
          .any((m) => m.userId == extraMemberId));
      final members = await h.store.fetchChannelMembers(groupChannelId);
      expect(
        members.map((m) => m.userId),
        contains(extraMemberId),
        reason: 'SYNC_PROTOCOL §10.2: a ChannelMemberAdded server event must '
            'be applied to channel_members. Have '
            '${members.map((m) => m.userId).toList()}.',
      );

      final groupMsg = await h.sendAndSettle(groupChannelId, 'group hello');
      final outcomes = h.mock.envelopes
          .where((e) => e.channelId == groupChannelId)
          .map((e) => e.rejectReason ?? 'ok')
          .join(', ');
      expect(
        groupMsg?.state,
        isAcked,
        reason: 'SYNC_PROTOCOL §6a.3: the first group message after the '
            'group-create REST op must be accepted. '
            'Envelope outcomes: $outcomes. ${await h.opDebug(groupChannelId)}',
      );

      // Decision 188: one Sender Key ciphertext for the whole group, its
      // key handed to each member first over their 1:1 channel.
      final wire = h.mock.envelopes
          .lastWhere((e) => e.channelId == groupChannelId)
          .payload;
      expect([wire[0], wire[2], _contains(wire, utf8.encode('group hello'))],
          [kSealedMarker, 3, isFalse],
          reason: 'A group op is sealed once with Sender Keys (kind 3).');
      await h.waitFor(() =>
          h.peerSaw(pb.ChatPayloadType.TYPE_MESSAGE_CREATE, body: 'group hello'));
      expect(
          h.peerSaw(pb.ChatPayloadType.TYPE_MESSAGE_CREATE, body: 'group hello'),
          isTrue,
          reason: 'Every member opens that one ciphertext.');
      expect(
          h.mock.envelopes.where((e) =>
              e.channelId == dmChannelId(userIdA, extraMemberId)),
          isNotEmpty,
          reason: 'The added member got the group key on their 1:1 channel.');

      // Decision 218: each member's phone acknowledges over its 1:1
      // channel with us, naming the group, and the tick turns once every
      // member is past it (decision 202).
      await h.waitForAsync(() async =>
          (await h.store.fetchMessage(groupMsg!.messageId))?.state ==
          MessageState.delivered);
      expect((await h.store.fetchMessage(groupMsg!.messageId))?.state,
          MessageState.delivered);

      // And ours go only to the author, over 1:1, naming the group.
      h.peerInbox();
      final fromPeer = await h.mock
          .injectPeerMessage(channelId: groupChannelId, body: 'from the peer');
      await h.waitFor(() => h.peerSaw(pb.ChatPayloadType.TYPE_DELIVERY_RECEIPT,
          messageId: fromPeer.messageId));
      final ours = h.mock.peerOpened.lastWhere((o) =>
          o.userId == peerUserId &&
          pb.ChatPayload.fromBuffer(o.payload).type ==
              pb.ChatPayloadType.TYPE_DELIVERY_RECEIPT);
      expect(
          [
            ours.env.channelId,
            uuidText(pb.ChatPayload.fromBuffer(ours.payload).groupId),
          ],
          [dmChannelId(userIdA, peerUserId), groupChannelId]);
      expect(
          h.mock.peerOpened.where((o) =>
              o.userId == extraMemberId &&
              pb.ChatPayload.fromBuffer(o.payload).type ==
                  pb.ChatPayloadType.TYPE_DELIVERY_RECEIPT),
          isEmpty,
          reason: 'the other member wrote nothing it acknowledges');
    });

    // ---- 6b -------------------------------------------------------------
    test(
      '6b. stranger opens a DM with us (decision 79) → chat list shows '
      '@handle instead of Unknown',
      () async {
        // A peer we have never discovered — no contacts row for them
        // exists locally yet.
        final stranger = h.mock.state.getOrCreateUser('+15550177777');
        stranger.username = 'stranger_pat';
        expect(
          (await h.store.fetchContacts())
              .where((c) => c.userId == stranger.userId),
          isEmpty,
          reason: 'sanity: the stranger must not already be a local contact.',
        );

        // Trim 4: there is no ChannelCreated for a DM, so the message
        // IS the introduction — the client derives nothing from an
        // announcement it will never get and materializes the channel
        // from the first frame that lands on the derived id.
        final strangerDmChannel = dmChannelId(userIdA, stranger.userId);
        // Decision 219: nobody reaches us before an invite is accepted
        // (stand-in: we would have accepted theirs).
        h.mock.connect(userIdA, stranger.userId);
        await h.mock.injectPeerMessage(
          channelId: strangerDmChannel,
          body: 'hi, found you via search',
          senderUserId: stranger.userId,
        );

        await h.waitForAsync(
            () async => (await h.channelRow(strangerDmChannel)) != null);

        String? title;
        await h.waitForAsync(() async {
          final list = await h.store.fetchChannelList();
          title = list
              .where((e) => e.channelId == strangerDmChannel)
              .firstOrNull
              ?.title;
          return title == '@${stranger.username}';
        });

        expect(
          title,
          '@${stranger.username}',
          reason: 'decision 79: a materialized DM carries no name for a '
              'peer we\'ve never discovered — the client must fetch '
              'GET /v3.0/users/{user_id} and upsert a contacts row so '
              'ChannelListEntry.title resolves to "@handle" instead of '
              'falling back to "Unknown". Got "$title".',
        );
      },
    );

    // ---- 7 --------------------------------------------------------------
    test('7. leave group → the chat stays, read only + DELETE members/{self}',
        () async {
      final leavePath = '/v3.0/channels/$groupChannelId/members/$userIdA';
      await h.chat.leaveGroup(groupChannelId, selfUserId: userIdA);

      expect(await h.channelRow(groupChannelId), isNotNull,
          reason: 'the leaver keeps the chat (WhatsApp)');
      expect(
          (await h.store.fetchChannelMembers(groupChannelId))
              .map((m) => m.userId),
          isNot(contains(userIdA)),
          reason: 'read only: we are no longer a member');
      expect(
          (await h.store.fetchChannelMessages(groupChannelId))
              .any((m) => m.body == 'group hello'),
          isTrue,
          reason: 'and its history');
      expect(await _groupEventKinds(h, groupChannelId),
          contains(GroupEventKind.left),
          reason: '"You left"');

      await h.waitFor(() => h.mock.requests
          .any((r) => r.method == 'DELETE' && r.path == leavePath));
      final del = h.mock.requests
          .where((r) => r.method == 'DELETE' && r.path == leavePath)
          .toList();
      expect(
        del.map((r) => r.status),
        [200],
        reason: 'decision 80: every leave, the owner\'s included, is '
            'DELETE $leavePath — DELETE /v3.0/channels/{id} is now the '
            'owner-only hard delete. Requests seen: '
            '${h.mock.requests.map((r) => '${r.method} ${r.path}').toList()}.',
      );
    });

    // ---- 7a -------------------------------------------------------------
    test('7a. invited back and accepting → a member again, the kept history '
        'with it (decision 221)', () async {
      await h.waitFor(() =>
          !h.mock.state.channels[groupChannelId]!.members.contains(userIdA));
      h.mock.inviteToGroup(groupChannelId, peerUserId, [userIdA]);
      await h.waitForAsync(() async => (await h.store.fetchInvites())
          .any((i) => i.channelId == groupChannelId));
      final invite = (await h.store.fetchInvites())
          .singleWhere((i) => i.channelId == groupChannelId);

      expect(await h.chat.acceptInvite(invite), groupChannelId);
      expect(h.mock.state.channels[groupChannelId]!.members,
          contains(userIdA));
      expect(
          (await h.store.fetchChannelMembers(groupChannelId))
              .map((m) => m.userId),
          containsAll([userIdA, peerUserId]),
          reason: 'our own accept brings no ChannelMemberAdded here: the '
              "answer's roster puts us back in the chat we kept");
      expect(
          (await h.store.fetchChannelMessages(groupChannelId))
              .any((m) => m.body == 'group hello'),
          isTrue);
    });

    // ---- 7b -------------------------------------------------------------
    test('7b. react on the peer message → REACTION_ADD reaches the peer; '
        'a peer reaction lands locally', () async {
      h.peerInbox(); // drop anything queued by earlier steps
      await h.chat.reactToMessage(
        channelId: dmChannel,
        messageId: peerMessageId,
        userId: userIdA,
        emoji: '\u{1F44D}',
        add: true,
      );
      await h.waitForAsync(() async =>
          (await h.reactionsOf(peerMessageId)).isNotEmpty);
      expect(
        await h.reactionsOf(peerMessageId),
        contains('$userIdA:\u{1F44D}'),
        reason: 'SPIKE_A_SCHEMA §6: a local reaction writes the reactions '
            'row optimistically, same as the inbound path does for a peer.',
      );

      await h.waitFor(() => h.mock.envelopes.any((e) =>
          e.channelId == dmChannel &&
          _openedType(h, e) == pb.ChatPayloadType.TYPE_REACTION_ADD));
      final sent = h.mock.envelopes.lastWhere((e) =>
          _openedType(h, e) == pb.ChatPayloadType.TYPE_REACTION_ADD);
      expect(
        sent.rejectReason,
        isNull,
        reason: 'SYNC_PROTOCOL §6a: REACTION_ADD is an ordinary opaque '
            'ChatPayload — the server relays and ACKs it exactly like a '
            'create. Got "${sent.rejectReason}".',
      );
      await h.waitFor(() => h.peerSaw(pb.ChatPayloadType.TYPE_REACTION_ADD,
          messageId: peerMessageId));
      expect(
        h.peerSaw(pb.ChatPayloadType.TYPE_REACTION_ADD,
            messageId: peerMessageId),
        isTrue,
        reason: 'SYNC_PROTOCOL §10.1: the reaction must be fanned out to '
            'the other channel member.',
      );

      // …and the reverse direction.
      await h.mock.injectPeerReaction(
        channelId: dmChannel,
        messageId: peerMessageId,
        emoji: '\u{2764}\u{FE0F}',
      );
      await h.waitForAsync(() async =>
          (await h.reactionsOf(peerMessageId)).length > 1);
      expect(
        await h.reactionsOf(peerMessageId),
        contains('$peerUserId:\u{2764}\u{FE0F}'),
        reason: 'SPIKE_A_SCHEMA §5.4: an inbound TYPE_REACTION_ADD is '
            'applied to the reactions table.',
      );

      // Toggling our own reaction off removes the row and sends REMOVE.
      await h.chat.reactToMessage(
        channelId: dmChannel,
        messageId: peerMessageId,
        userId: userIdA,
        emoji: '\u{1F44D}',
        add: false,
      );
      await h.waitForAsync(() async => !(await h.reactionsOf(peerMessageId))
          .contains('$userIdA:\u{1F44D}'));
      expect(
        await h.reactionsOf(peerMessageId),
        isNot(contains('$userIdA:\u{1F44D}')),
        reason: 'Toggling an existing own-reaction is a REACTION_REMOVE, '
            'not a second add.',
      );
    });

    // ---- 7c -------------------------------------------------------------
    test('7c. edit own message → MESSAGE_UPDATE reaches the peer, row is '
        'marked edited', () async {
      h.peerInbox();
      final original = await h.sendAndSettle(dmChannel, 'draft text');
      expect(original?.state, isAcked);

      await h.chat.editMessage(
        channelId: dmChannel,
        messageId: original!.messageId,
        newBody: 'corrected text',
      );
      await h.waitForAsync(() async =>
          (await h.store.fetchMessage(original.messageId))?.body ==
          'corrected text');

      final edited = await h.store.fetchMessage(original.messageId);
      expect(edited?.body, 'corrected text');
      expect(
        edited?.isEdited,
        isTrue,
        reason: 'docs/proto/v3-chat-payload.proto TYPE_MESSAGE_UPDATE: the '
            'edit is marked so every client can render the "edited" label.',
      );
      expect(
        edited?.serverTimestampMs,
        original.serverTimestampMs,
        reason: "An edit must not restamp its target's server_timestamp_ms "
            '— that would move the message in the channel ordering.',
      );

      await h.waitFor(() => h.peerSaw(
            pb.ChatPayloadType.TYPE_MESSAGE_UPDATE,
            messageId: original.messageId,
          ));
      expect(
        h.peerSaw(pb.ChatPayloadType.TYPE_MESSAGE_UPDATE,
            messageId: original.messageId, body: 'corrected text'),
        isTrue,
        reason: 'SYNC_PROTOCOL §6a: the peer receives the UPDATE verbatim '
            'and applies it because we are the author (§6a.3).',
      );

      // Inbound edit of the peer's own message (§6a.3 authorship holds).
      await h.mock.injectPeerEdit(
        channelId: dmChannel,
        messageId: peerMessageId,
        body: 'ping from the peer (fixed)',
      );
      await h.waitForAsync(() async =>
          (await h.store.fetchMessage(peerMessageId))?.body ==
          'ping from the peer (fixed)');
      expect(
        (await h.store.fetchMessage(peerMessageId))?.isEdited,
        isTrue,
        reason: 'SPIKE_A_SCHEMA §5.4: an inbound update from the author is '
            'applied and flagged.',
      );
    });

    // ---- 7c2 ------------------------------------------------------------
    test('7c2. a timed message: the envelope\'s ttl_sec is its timer, sealed '
        'with it, and the peer opens it with its timer (decision 222)',
        () async {
      await h.chat.sendMessage(
        channelId: dmChannel,
        body: 'OTP 424242',
        authorUserId: h.authService.currentUserId!,
        timerSec: 300,
      );
      await h.waitFor(() =>
          h.peerSaw(pb.ChatPayloadType.TYPE_MESSAGE_CREATE, body: 'OTP 424242'));
      expect(
        h.peerInboxSeen
            .where((p) => p.body == 'OTP 424242')
            .map((p) => p.timerSec),
        [300],
        reason: 'the peer could open it only if the seal bound the same '
            'ttl_sec the envelope carries',
      );
      final mine = (await h.store.fetchChannelMessages(dmChannel))
          .firstWhere((m) => m.body == 'OTP 424242');
      expect(mine.timerSec, 300);
      expect(h.mock.envelopes.where((e) => e.ttlSec == 300), hasLength(1),
          reason: 'the server drops a copy still undelivered at its time');
    });

    // ---- 7c3 ------------------------------------------------------------
    test('7c3. a secure message: the peer gets the sealed box and its key '
        'inside the end-to-end payload, and the box opens (decision 222)',
        () async {
      await h.chat.sendSecure(
        channelId: dmChannel,
        secret: 'vault 7788',
        authorUserId: h.authService.currentUserId!,
      );
      await h.waitFor(() {
        h.peerInbox();
        return h.peerInboxSeen.any((p) => p.contentType == kSecureType);
      });
      final p = h.peerInboxSeen.lastWhere((p) => p.contentType == kSecureType);
      expect(p.hasBody(), isFalse);
      expect(openSecret(p.secureBox, key: p.secureKey), 'vault 7788');
    });

    // ---- 7d -------------------------------------------------------------
    test('7d. delete own: undo inside the window sends nothing; letting it '
        'elapse sends MESSAGE_DELETE', () async {
      h.peerInbox();
      final undone = await h.sendAndSettle(dmChannel, 'deleted then undone');

      await h.chat.deleteMessage(messageId: undone!.messageId);
      expect(
        (await h.store.fetchMessage(undone.messageId))?.tombstoned,
        isTrue,
        reason: 'V3_ARCHITECTURE decision 11: delete commits locally as a '
            'tombstone immediately.',
      );
      await h.chat.undoDelete(undone.messageId);
      final restored = await h.store.fetchMessage(undone.messageId);
      expect(restored?.tombstoned, isFalse);
      expect(restored?.body, 'deleted then undone');
      // Not a total count: an unrelated op (a receipt) may drain meanwhile.
      expect(
        await h.store.db.rawQuery(
            'SELECT 1 FROM outbound_ops WHERE kind = ?',
            [OpKind.messageDelete]),
        isEmpty,
        reason: 'Decision 11: an Undo inside the 5s window must enqueue no '
            'outbound op at all.',
      );

      // Now the same thing, committed.
      final gone = await h.sendAndSettle(dmChannel, 'deleted for real');
      await h.chat.deleteMessage(
        messageId: gone!.messageId,
        undoWindow: Duration.zero,
      );
      final committed = await h.chat.commitDelete(
        channelId: dmChannel,
        messageId: gone.messageId,
      );
      expect(committed, isTrue);
      await h.waitFor(() => h.peerSaw(pb.ChatPayloadType.TYPE_MESSAGE_DELETE,
          messageId: gone.messageId));
      expect(
        h.peerSaw(pb.ChatPayloadType.TYPE_MESSAGE_DELETE,
            messageId: gone.messageId),
        isTrue,
        reason: 'Decision 11: once the window elapses the tombstone is '
            'queued for sync and the peer tombstones its copy too.',
      );
      expect(
        h.peerSaw(pb.ChatPayloadType.TYPE_MESSAGE_DELETE,
            messageId: undone.messageId),
        isFalse,
        reason: 'delivery is in order, so an undone delete would have '
            'reached the peer before this one.',
      );
      // The ACK clears the body — the deleted content does not linger.
      await h.waitForAsync(() async =>
          (await h.store.fetchMessage(gone.messageId))?.body == null);
      expect((await h.store.fetchMessage(gone.messageId))?.tombstoned, isTrue);

      // Inbound delete of the peer's own message.
      await h.mock.injectPeerDelete(
        channelId: dmChannel,
        messageId: peerMessageId,
      );
      await h.waitForAsync(() async =>
          (await h.store.fetchMessage(peerMessageId))?.tombstoned == true);
      expect(
        (await h.store.fetchMessage(peerMessageId))?.body,
        isNull,
        reason: 'SPIKE_A_SCHEMA §5.4: an inbound delete tombstones the row '
            'and drops its content.',
      );
    });

    // ---- 7e -------------------------------------------------------------
    test('7e. forced permanent reject → failure surfaces on watchFailures, '
        'manualRetry re-sends and the message lands', () async {
      h.peerInbox();
      h.mock.rejectNextChatOps = 1;

      final failures = <List<OutboundOpRow>>[];
      final sub = h.chat.watchFailures().listen(failures.add);
      addTearDown(sub.cancel);

      final doomed = await h.sendAndSettle(dmChannel, 'rejected once');
      expect(
        doomed?.state,
        MessageState.rejected,
        reason: 'SPIKE_B_SYNC.md §8: an ACK_PERMANENT rolls the optimistic '
            'projection back to `rejected` so the bubble can offer Retry.',
      );

      await h.waitFor(() => failures.isNotEmpty && failures.last.isNotEmpty);
      final failed = failures.last
          .where((o) => o.targetMessageId == doomed!.messageId)
          .toList();
      expect(
        failed,
        isNotEmpty,
        reason: 'SPIKE_B_SYNC.md §10: the terminal op must surface on '
            'watchFailures so the UI can attach a Retry to that bubble.',
      );
      expect(failed.single.status, OpStatus.rejected);

      await h.chat.retryFailedOp(failed.single.opId);
      await h.waitForAsync(() async {
        final m = await h.store.fetchMessage(doomed!.messageId);
        return m != null &&
            m.state != MessageState.pending &&
            m.state != MessageState.sending &&
            m.state != MessageState.rejected;
      });
      expect(
        (await h.store.fetchMessage(doomed!.messageId))?.state,
        isAcked,
        reason: 'SPIKE_B_SYNC.md §10: manualRetry clones the failed op under '
            'a fresh op_id and the message completes. '
            '${await h.opDebug(dmChannel)}',
      );
      await h.waitFor(() => h.peerSaw(pb.ChatPayloadType.TYPE_MESSAGE_CREATE,
          body: 'rejected once'));
      expect(
        h.peerInboxSeen
            .where((p) => p.body == 'rejected once')
            .length,
        1,
        reason: 'SPIKE_B_SYNC.md §10: the rejected op never reached the '
            'peer, and the retry reaches it exactly once.',
      );
    });

    // ---- 7f -------------------------------------------------------------
    test('7f. read receipt + typing ride the ChatPayload schema; a '
        'client-authored 0x53 is refused (decision 56)', () async {
      h.peerInbox();

      // Step 7d tombstoned the only peer message, so seed a live one —
      // markRead's marker is the newest NON-tombstoned peer message.
      final unread = await h.mock.injectPeerMessage(
        channelId: dmChannel,
        body: 'read this',
      );
      await h.waitForAsync(
          () async => await h.store.fetchMessage(unread.messageId) != null);

      // Storing a peer message sends a delivery receipt on its own (one
      // per burst per channel), so the author's tick goes grey ✓✓.
      await h.waitFor(() => h.peerSaw(
          pb.ChatPayloadType.TYPE_DELIVERY_RECEIPT,
          messageId: unread.messageId));

      // Outbound receipt: a normal WS op naming the newest peer message.
      await h.chat.markRead(dmChannel);
      await h.waitFor(() => h.peerSaw(pb.ChatPayloadType.TYPE_READ_RECEIPT,
          messageId: unread.messageId));
      expect(
        h.peerSaw(pb.ChatPayloadType.TYPE_READ_RECEIPT,
            messageId: unread.messageId),
        isTrue,
        reason: 'Decision 56: markRead enqueues a '
            'ChatPayload{TYPE_READ_RECEIPT} naming the read-up-to message, '
            'and the server fans it to the channel like any other op.',
      );
      expect(
        h.peerInboxSeen
            .where((p) => p.type == pb.ChatPayloadType.TYPE_READ_RECEIPT)
            .map((p) => [p.hasMessageId(), p.hasGroupId()]),
        everyElement([false, false]),
        reason: 'decision 218: a DM receipt carries only its marker, the '
            "message's server timestamp, so a recipient that does not hold "
            'that message can still apply it.',
      );
      expect(
        h.mock.envelopes.where((e) =>
            e.rejectReason != null && e.rejectReason != 'forced_reject'),
        isEmpty,
        reason: 'Decision 56: the receipt rides the normal op path, so it '
            'passes §6a.3 step 5 like any other op.',
      );

      // Inbound receipt is read-UP-TO: both of these flip, not just the
      // one the marker names.
      final older = await h.sendAndSettle(dmChannel, 'read me 1');
      final newer = await h.sendAndSettle(dmChannel, 'read me 2');
      await h.mock.injectPeerReadReceipt(
        channelId: dmChannel,
        messageId: newer!.messageId,
      );
      await h.waitForAsync(() async =>
          (await h.store.fetchMessage(older!.messageId))?.state ==
          MessageState.read);
      expect(
        [
          (await h.store.fetchMessage(older!.messageId))?.state,
          (await h.store.fetchMessage(newer.messageId))?.state,
        ],
        everyElement(MessageState.read),
        reason: 'v3-chat-payload.proto: message_id on a TYPE_READ_RECEIPT '
            'is a read-up-to marker, and the §6a.3 authorship gate limits '
            'the flip to the local user\'s own rows.',
      );

      // Inbound delivery receipt is delivered-UP-TO too, and never moves
      // a read message back.
      final d1 = await h.sendAndSettle(dmChannel, 'deliver me 1');
      final d2 = await h.sendAndSettle(dmChannel, 'deliver me 2');
      await h.mock.injectPeerDeliveryReceipt(
        channelId: dmChannel,
        messageId: d2!.messageId,
      );
      // The peer's phone also sends its own receipts as each lands
      // (decision 218): wait for the marker to reach both.
      await h.waitForAsync(() async => [
            for (final d in [d1!, d2])
              (await h.store.fetchMessage(d.messageId))?.state
          ].every((s) => s == MessageState.delivered));
      expect(
        [
          (await h.store.fetchMessage(d1!.messageId))?.state,
          (await h.store.fetchMessage(d2.messageId))?.state,
          (await h.store.fetchMessage(newer.messageId))?.state,
        ],
        [MessageState.delivered, MessageState.delivered, MessageState.read],
        reason: 'TYPE_DELIVERY_RECEIPT flips own messages up to the marker '
            'to delivered; the already-read ones stay read.',
      );

      // Outbound typing: an ephemeral ChatPayload, never a 0x53 forgery.
      h.chat.notifyTyping(channelId: dmChannel, isTyping: true);
      await h.waitFor(() => h.mock.ephemeralEnvelopes.isNotEmpty);
      expect(h.mock.ephemeralEnvelopes.last.payload.first, kSealedMarker,
          reason: 'Decision 188: typing is end-to-end encrypted too.');
      await h.waitFor(() => h.mock.peerOpened
          .any((o) => o.userId == peerUserId && o.env.ephemeral));
      final typed = pb.ChatPayload.fromBuffer(h.mock.peerOpened
          .lastWhere((o) => o.userId == peerUserId && o.env.ephemeral)
          .payload);
      expect(
        [typed.type, typed.isTyping],
        [pb.ChatPayloadType.TYPE_TYPING, true],
        reason: 'Decision 56: typing is a ChatPayload on an '
            'ephemeral=true envelope, not a client-authored Typing event.',
      );

      // Inbound typing reaches the UI side-channel.
      final typings = <TypingEvent>[];
      final typingSub = h.chat.typingEvents.listen(typings.add);
      addTearDown(typingSub.cancel);
      await _pump();
      await h.mock.injectPeerTyping(channelId: dmChannel, isTyping: true);
      await h.waitFor(() =>
          typings.any((t) => t.channelId == dmChannel && t.isTyping));
      expect(
        typings.map((t) => '${t.userId}:${t.isTyping}'),
        contains('$peerUserId:true'),
        reason: 'InboundReceiver must decode a ChatPayload{TYPE_TYPING} on '
            'an ephemeral envelope onto the typing side-channel.',
      );

      // And the forged server event the gateway refuses (§10.2).
      final forgedOpId = Uuid7Gen(userIdBits: Uuid7Gen.parseUserIdHex(userIdA))
          .next(nowMs: DateTime.now().millisecondsSinceEpoch);
      h.ws.sendEphemeral(
        opId: forgedOpId,
        channelId: dmChannel,
        peer: peerUserId,
        payload: Uint8List.fromList([
          0x53,
          ...pb.ServerEventPayload(
            version: 1,
            type: pb.ServerEventType.TYPING,
            typing: pb.Typing(isTyping: true),
          ).writeToBuffer(),
        ]),
      );
      await h.waitFor(() => h.mock.envelopes.any((e) => e.opId == forgedOpId));
      expect(
        h.mock.envelopes
            .firstWhere((e) => e.opId == forgedOpId)
            .rejectReason,
        'validation_failed',
        reason: 'SYNC_PROTOCOL §10.2 / decision 56: server events are '
            'server-authored. A client payload starting 0x53 is refused.',
      );
    });

    // ---- 7g -------------------------------------------------------------
    test('7g. peer ops that beat their message here are applied when it '
        'lands (SYNC_PROTOCOL §6b)', () async {
      // The server keeps no order: an edit, a delete and a reaction can
      // reach us before the message they target. The mock delivers them
      // first, stamped after their creates, the way a stateless server
      // with a slow create path would.
      final t = DateTime.now().millisecondsSinceEpoch;
      final edited = h.mock.state.generateUuid();
      final deleted = h.mock.state.generateUuid();
      final reacted = h.mock.state.generateUuid();
      await h.mock.injectPeerEdit(
          channelId: dmChannel,
          messageId: edited,
          body: 'edited before it arrived',
          serverTimestampMs: t + 2);
      await h.mock.injectPeerDelete(
          channelId: dmChannel, messageId: deleted, serverTimestampMs: t + 4);
      await h.mock.injectPeerReaction(
          channelId: dmChannel,
          messageId: reacted,
          emoji: '\u{1F525}',
          serverTimestampMs: t + 6);
      Future<int> parked() async => (await h.store.db
              .rawQuery('SELECT COUNT(*) c FROM pending_ops'))
          .single['c'] as int;
      await h.waitForAsync(() async => await parked() == 3);
      expect(await parked(), 3,
          reason: '§6b: an op on a message we do not hold is kept, not '
              'dropped.');

      for (final (id, ts) in [(edited, t + 1), (deleted, t + 3), (reacted, t + 5)]) {
        await h.mock.injectPeerMessage(
            channelId: dmChannel,
            body: 'original $id',
            messageId: id,
            serverTimestampMs: ts);
      }
      await h.waitForAsync(
          () async => await h.store.fetchMessage(reacted) != null);

      final e = await h.store.fetchMessage(edited);
      expect([e?.body, e?.isEdited], ['edited before it arrived', true],
          reason: '§6b: the parked edit applies once the create lands.');
      final d = await h.store.fetchMessage(deleted);
      expect([d?.tombstoned, d?.body], [true, null],
          reason: '§6b: a delete that came first stores the message '
              'already tombstoned.');
      expect(await h.reactionsOf(reacted), ['$peerUserId:\u{1F525}'],
          reason: '§6b: the parked reaction applies once the create lands.');
      expect(await parked(), 0);
    });

    // ---- 8 --------------------------------------------------------------
    test('8. logout closes the account store without wiping it', () async {
      storeA = h.store;
      expect((await h.counts())['messages'], greaterThan(0));
      await h.authService.logout();
      await _pump();

      expect(
        storeA.db.isOpen,
        isFalse,
        reason: 'AUTH_CONTRACT §8.4: logout stops everything writing to the '
            "account's store and closes it; its file is kept.",
      );
    });

    // ---- 9 --------------------------------------------------------------
    test('9. login as a different phone → its own empty store, new user_id',
        () async {
      await h.login(phoneB);
      final userIdB = h.authService.currentUserId ?? '';
      // The steps from here chat with the peer as B (decision 219;
      // stand-in for the invite step 2c walks through).
      h.mock.connect(userIdB, peerUserId);

      expect(
        userIdB,
        isNot(userIdA),
        reason: 'AUTH_CONTRACT §2: a different phone maps to a different '
            'user_id.',
      );
      expect(h.store, isNot(same(storeA)));
      final counts = await h.counts();
      expect(
        counts,
        {'channels': 0, 'messages': 0, 'contacts': 0},
        reason: 'AUTH_CONTRACT §8.4: a second account must never see the '
            "first account's data. The store holds $counts from $userIdA.",
      );
    });

    // ---- 9b -------------------------------------------------------------
    test('9b. a fresh account database starts its pull pointer at sign-in, '
        'in server time less a minute', () async {
      final signedInAt = h.authClient.signedInAt;
      expect(signedInAt, isNotNull,
          reason: 'the otp/verify response carries a Date header');
      expect(
        await h.store.syncPointer(),
        signedInAt!.millisecondsSinceEpoch - 60000,
        reason: 'not 0 — a new install does not replay the 30 days the '
            'server keeps — and nothing for this account was stamped since',
      );
    });

    // ---- 10 -------------------------------------------------------------
    test('10. send an image attachment → upload op ACKs → MESSAGE_CREATE '
        'carries the fileId → peer receives it and can resolve a download',
        () async {
      // No platform channel for path_provider under `flutter test`.
      AssetCache.dirProvider =
          () async => Directory('${h.tmpDir.path}/assets');
      await h.authService.setUsername(usernameB);
      final userId = h.authService.currentUserId!;
      await h.chat.discoverContacts(
        normalizedPhones: const [peerPhone],
        contactBookNamesByPhone: const {peerPhone: 'Seed Peer'},
      );
      peerUserId = h.mock.seedPeer.userId;
      attachmentChannelId = await h.chat.startDirectMessage(
        localUserId: userId,
        peerUserId: peerUserId,
        peerName: 'Seed Peer',
      );
      await h.waitFor(() => h.channelPosts(attachmentChannelId).isNotEmpty);

      final picked = File('${h.tmpDir.path}/holiday.png')
        ..writeAsBytesSync(onePixelPng);
      attachmentMessageId = await h.chat.sendAttachment(
        channelId: attachmentChannelId,
        authorUserId: userId,
        path: picked.path,
        width: 1,
        height: 1,
      );

      // One op at first — the upload. The MESSAGE_CREATE cannot exist
      // until media-ms has minted a fileId.
      await h.waitForAsync(() async {
        final m = await h.store.fetchMessage(attachmentMessageId);
        return m != null &&
            m.state != MessageState.pending &&
            m.state != MessageState.sending;
      });
      final row = await h.store.fetchMessage(attachmentMessageId);
      expect(
        row?.state,
        isAcked,
        reason: 'V3_RELEASE_PLAN §4.2: presign → PUT → status → '
            'MESSAGE_CREATE, all through the outbound queue. '
            '${await h.opDebug(attachmentChannelId)}',
      );

      final stored =
          pb.ChatPayload.fromBuffer(row!.attachments!).attachments.single;
      expect(
        stored.url,
        isNot(picked.path),
        reason: 'Once the upload ACKs the local path is replaced by the '
            'media-ms fileId — that is what the peer can resolve.',
      );
      expect(stored.mimeType, 'image/png');
      expect(stored.sizeBytes.toInt(), onePixelPng.length);
      final (:object, :key) = parseAttachmentUrl(stored.url);
      expect(key, hasLength(32),
          reason: 'Decision 188: the file key rides the url fragment, inside '
              'the encrypted message only.');
      expect(
        h.mock.assets.containsKey(object),
        isTrue,
        reason: 'The fileId in the message must be one media-ms actually '
            'issued (decision 36).',
      );

      // The peer's copy carries the same fileId.
      await h.waitFor(() => h.peerSaw(
            pb.ChatPayloadType.TYPE_MESSAGE_CREATE,
            messageId: attachmentMessageId,
          ));
      final seen = h.peerInboxSeen
          .where((p) => _idOf(p) == attachmentMessageId)
          .single;
      expect(
        seen.attachments.single.url,
        stored.url,
        reason: 'SYNC_PROTOCOL §6a.1: the recipient gets the same '
            'Attachment the sender stored.',
      );

      // …and resolving it yields the bytes that went up. The seed peer
      // has no client in this harness, so we exercise the same
      // authenticated presign-download the peer would.
      final assetClient = AssetClient(
        baseUrl: h.mock.apiUrl,
        auth: h.authClient,
      );
      final url = await assetClient.downloadUrl(object);
      expect(url, startsWith('http'));
      final inBucket = await assetClient.download(url);
      expect(
        [inBucket.length, _contains(inBucket, onePixelPng.sublist(8, 24))],
        [onePixelPng.length + sealedAttachmentOverhead, isFalse],
        reason: 'Decision 188: the bucket holds only the sealed file.',
      );
      expect(openSealedAttachment(key!, inBucket), onePixelPng,
          reason: 'which opens to exactly the bytes that were picked.');
      // A phone with nothing cached resolves the url the same way.
      final fresh = AssetCache(client: assetClient);
      AssetCache.dirProvider =
          () async => Directory('${h.tmpDir.path}/fresh-assets');
      expect(await fresh.bytes(seen.attachments.single.url), onePixelPng);
      AssetCache.dirProvider =
          () async => Directory('${h.tmpDir.path}/assets');
      assetClient.dispose();

      // A caption edit is a full-replace UPDATE: it must carry the
      // attachment it keeps, or the peer is left with text only.
      await h.chat.editMessage(
        channelId: attachmentChannelId,
        messageId: attachmentMessageId,
        newBody: 'holiday!',
      );
      await h.waitFor(() => h.peerSaw(
            pb.ChatPayloadType.TYPE_MESSAGE_UPDATE,
            messageId: attachmentMessageId,
          ));
      final update = h.peerInboxSeen.lastWhere((p) =>
          p.type == pb.ChatPayloadType.TYPE_MESSAGE_UPDATE &&
          _idOf(p) == attachmentMessageId);
      expect(update.body, 'holiday!');
      expect(update.contentType, 'image/png');
      expect(update.attachments.single.url, stored.url);
    });

    // ---- 10a ------------------------------------------------------------
    test('10a. the same photo shared again is stored once: the second send '
        'reuses the upload (decision 190)', () async {
      final blobPuts = () => h.mock.requests
          .where((r) => r.method == 'PUT' && r.path.startsWith('/v3.0/_blob/'))
          .length;
      final before = blobPuts();
      final copy = File('${h.tmpDir.path}/again/holiday.png')
        ..createSync(recursive: true)
        ..writeAsBytesSync(onePixelPng);
      final again = await h.chat.sendAttachment(
        channelId: attachmentChannelId,
        authorUserId: h.authService.currentUserId!,
        path: copy.path,
        width: 1,
        height: 1,
      );
      await h.waitForAsync(() async {
        final m = await h.store.fetchMessage(again);
        return m != null &&
            m.state != MessageState.pending &&
            m.state != MessageState.sending;
      });
      String urlOf(MessageRow? m) =>
          pb.ChatPayload.fromBuffer(m!.attachments!).attachments.single.url;
      expect((await h.store.fetchMessage(again))?.state, isAcked);
      expect(urlOf(await h.store.fetchMessage(again)),
          urlOf(await h.store.fetchMessage(attachmentMessageId)),
          reason: 'same bytes, same key, same stored copy');
      expect(blobPuts(), before, reason: 'nothing was uploaded the second time');
    });

    // ---- 10b ------------------------------------------------------------
    test('10b. a voice note uploads although media-ms types .m4a its own '
        'way: the PUT carries the content-type the server signed', () async {
      final note = File('${h.tmpDir.path}/voice.m4a')
        ..writeAsBytesSync(List.filled(64, 7));
      final id = await h.chat.sendAttachment(
        channelId: attachmentChannelId,
        authorUserId: h.authService.currentUserId!,
        path: note.path,
        durationMs: 3000,
        voiceNote: true,
      );
      await h.waitForAsync(() async {
        final m = await h.store.fetchMessage(id);
        return m != null &&
            m.state != MessageState.pending &&
            m.state != MessageState.sending;
      });
      expect(
        (await h.store.fetchMessage(id))?.state,
        isAcked,
        reason: 'The mock, like S3, signs the type it derives from ext '
            '(octet-stream for m4a) and 403s any other content-type; the '
            "client must use the presign response's contentType, not its "
            'own audio/mp4. ${await h.opDebug(attachmentChannelId)}',
      );
      await h.waitFor(() => h.peerSaw(pb.ChatPayloadType.TYPE_MESSAGE_CREATE,
          messageId: id));
      expect(
        h.peerInboxSeen.lastWhere((p) => _idOf(p) == id).contentType,
        kVoiceNoteType,
        reason: 'The peer tells a voice note from an audio file by it.',
      );
    });

    // ---- 11 -------------------------------------------------------------
    test('11. set profile photo → PATCH /v3.0/users/me → ProfileEdited '
        'fanout carries the avatarUrl', () async {
      // Trim 4 left the server with no row for a DM, so "users who
      // share a channel with the editor" is now exactly "group
      // co-members". A DM-only peer hears nothing — the client already
      // resolves a DM peer's profile on demand (decision 79). Give the
      // fanout the shared group it now needs.
      final editorId = h.authService.currentUserId!;
      h.mock.ensureChannel(
        channelId: h.mock.state.generateUuid(),
        kind: 'group',
        ownerUserId: editorId,
        members: [editorId, peerUserId],
        name: 'Profile fanout',
      );
      final picked = File('${h.tmpDir.path}/me.png')
        ..writeAsBytesSync(onePixelPng);
      final edits = <pb.ProfileEdited>[];

      await h.chat.setOwnAvatar(picked.path);
      await h.waitFor(() {
        edits.addAll(_peerProfileEdits(h));
        return edits.any((e) => e.avatarUrl.isNotEmpty);
      });

      final patch = h.mock.requests
          .where((r) =>
              r.method == 'PATCH' &&
              r.path == '/v3.0/users/me' &&
              r.body.containsKey('avatarUrl'))
          .lastOrNull;
      expect(
        patch,
        isNotNull,
        reason: 'V3_RELEASE_PLAN §4.2 / AUTH_CONTRACT §4.5: the photo is '
            'set by PATCH /v3.0/users/me {avatarUrl}, enqueued as an '
            'ordinary REST op once the upload ACKs.',
      );
      final fileId = patch!.body['avatarUrl'] as String;
      expect(
        fileId,
        isNot(picked.path),
        reason: 'The server is told the fileId, never a path on our disk.',
      );
      expect(h.mock.assets.containsKey(fileId), isTrue);
      expect(
        await h.chat.ownAvatarUrl(),
        anyOf(isNull, fileId),
        reason: 'The local pointer follows the upload (null only where '
            'shared_preferences has no platform channel).',
      );
      expect(
        edits.map((e) => e.avatarUrl),
        contains(fileId),
        reason: 'SYNC_PROTOCOL §10.2: every user sharing a channel with the '
            'editor gets a ProfileEdited carrying the new avatarUrl. '
            'After trim 4 that means every GROUP co-member — a DM has no '
            'server-side row to share.',
      );
    });

    // ---- 12 -------------------------------------------------------------
    test('12. push: the VAPID key goes to register, and the endpoint with '
        'its Web Push keys reaches POST /v3.0/push/topic', () async {
      // AUTH_CONTRACT §2.4: push/vapid and push/topic sit behind the
      // USERNAME_REQUIRED gate, so the handle comes first — same order
      // the app uses (main.dart registers off usernameChange).
      await h.authService.setUsername('golden_bob');
      SharedPreferences.setMockInitialValues({});

      // One push app and no Google: used without asking.
      final storage = _InMemoryStorage();
      final distributor = FakeUnifiedPush(distributors: const [_ntfy]);
      final push = PushService(
        authClient: h.authClient,
        unifiedPush: distributor,
        storage: storage,
        requestPermission: () async {},
      );
      await push.start();
      expect(distributor.registerVapids, [kMockVapidPublicKey],
          reason: 'AUTH_CONTRACT §5.0: the key from GET /v3.0/push/vapid is '
              'handed to the distributor on register.');

      const endpoint = 'https://ntfy.example/u/goldenpath32chars';
      // RFC 8291 sizes, base64url without padding: a 65-byte P-256
      // point and a 16-byte secret. The strict mock checks both.
      final p256dh = base64Url
          .encode([4, ...List.filled(64, 7)])
          .replaceAll('=', '');
      final auth = base64Url.encode(List.filled(16, 9)).replaceAll('=', '');
      await distributor.emitEndpoint(endpoint, p256dh: p256dh, auth: auth);
      // The distributor callback is fire-and-forget (`void Function`),
      // so the POST it kicks off settles on its own schedule.
      await h.waitFor(() => push.state.value == PushState.registered);

      final posts = h.mock.requests
          .where((r) => r.method == 'POST' && r.path == '/v3.0/push/topic')
          .toList();
      expect(
        posts.map((r) => r.body),
        [
          {'endpoint': endpoint, 'p256dh': p256dh, 'auth': auth}
        ],
        reason: 'AUTH_CONTRACT §5.1: the endpoint and keys the connector '
            'hands the client are posted verbatim.',
      );
      expect(posts.single.status, 200);

      // Survives a restart: a fresh service on the same storage finds
      // the endpoint and does not re-post it.
      final restarted = PushService(
        authClient: h.authClient,
        unifiedPush: FakeUnifiedPush(distributors: const [_ntfy]),
        storage: storage,
        requestPermission: () async {},
      );
      await restarted.start();
      expect(restarted.endpoint, endpoint);
      expect(restarted.state.value, PushState.registered);
      expect(
        h.mock.requests
            .where((r) => r.path == '/v3.0/push/topic')
            .length,
        1,
        reason: 'the stored endpoint is already registered for this user',
      );

      // AUTH_CONTRACT §5.1: null deregisters, and the mock validates it
      // the way notification-ms does.
      await push.deregister();
      final last = h.mock.requests
          .lastWhere((r) => r.path == '/v3.0/push/topic');
      expect(last.body, {'endpoint': null});
      expect(last.status, 200);

      push.dispose();
      restarted.dispose();
    });

    // ---- 13 -------------------------------------------------------------
    test('13. promote a member → PATCH members/{id} → the row reads Admin',
        () async {
      final selfId = h.authService.currentUserId!;
      rolesChannelId = await h.chat.createGroup(
        name: 'Roles Group',
        creatorUserId: selfId,
        memberUserIds: [peerUserId],
      );
      await h.waitFor(() => h.channelPosts(rolesChannelId).isNotEmpty);
      expect(h.channelPosts(rolesChannelId).firstOrNull?.status, 201);
      // decision 221: a member once they accept
      expect(h.mock.acceptInvite(rolesChannelId, peerUserId), isTrue);
      await h.waitForAsync(() async => (await h.store
              .fetchChannelMembers(rolesChannelId))
          .any((m) => m.userId == peerUserId));

      await h.chat.setMemberRole(
        channelId: rolesChannelId,
        userId: peerUserId,
        role: 'admin',
      );
      final patchPath = '/v3.0/channels/$rolesChannelId/members/$peerUserId';
      await h.waitFor(() => h.mock.requests
          .any((r) => r.method == 'PATCH' && r.path == patchPath));
      expect(
        h.mock.requests
            .where((r) => r.method == 'PATCH' && r.path == patchPath)
            .map((r) => r.status),
        [200],
        reason: 'decision 80: an owner promoting a member is PATCH '
            '$patchPath with {role: "admin"} and the usual op envelope. '
            '${await h.opDebug(rolesChannelId)}',
      );

      await h.waitForAsync(() async =>
          (await h.memberRole(rolesChannelId, peerUserId)) == 'admin');
      expect(
        await h.memberRole(rolesChannelId, peerUserId),
        'admin',
        reason: 'decision 80: the local projection carries the new role, '
            'optimistically and again when the server re-announces it as '
            'ChannelMemberAdded{role}.',
      );
    });

    // ---- 14 -------------------------------------------------------------
    test('14. the owner of somebody else\'s group leaves → the successor is '
        're-announced and the local channel owner follows', () async {
      final selfId = h.authService.currentUserId!;
      succeededChannelId = h.mock.state.generateUuid();
      h.mock.ensureChannel(
        channelId: succeededChannelId,
        kind: 'group',
        ownerUserId: peerUserId,
        members: [peerUserId, selfId],
        name: 'Succession Group',
        announce: true,
      );
      await h.waitForAsync(
          () async => (await h.channelRow(succeededChannelId)) != null);

      // The owner walks out. We are the only member left, so decision 9
      // makes us the owner — no admin exists to take precedence.
      h.mock.leaveChannel(succeededChannelId, peerUserId);

      await h.waitForAsync(() async =>
          (await h.memberRole(succeededChannelId, selfId)) == 'owner');
      expect(
        await h.memberRole(succeededChannelId, selfId),
        'owner',
        reason: 'decision 80: succession fans out as a re-announced '
            'ChannelMemberAdded{members:[heir], role:"owner"}, which the '
            'member projection must UPSERT rather than ignore.',
      );
      expect(
        (await h.channelRow(succeededChannelId))?['owner_user_id'],
        selfId,
        reason: 'decision 80: a role="owner" announce also moves the '
            "channel's owner_user_id, otherwise the group-info screen "
            'never offers the new owner "Delete group".',
      );
    });

    // ---- 15 -------------------------------------------------------------
    test('15. owner deletes the group → DELETE /v3.0/channels/{id} → the '
        'local row is tombstoned and the others get ChannelDeleted',
        () async {
      // Someone else is in the room to receive the fanout.
      h.mock.addChannelMember(succeededChannelId, extraMemberId);
      await h.waitForAsync(() async =>
          (await h.store.fetchChannelMembers(succeededChannelId))
              .any((m) => m.userId == extraMemberId));

      await h.chat.deleteGroup(succeededChannelId);
      expect(
        (await h.channelRow(succeededChannelId))?['tombstoned'],
        1,
        reason: 'decision 9: the owner-delete path tombstones locally (the '
            'same write the inbound ChannelDeleted makes), it does not '
            'hard-delete the way a leave does.',
      );

      final path = '/v3.0/channels/$succeededChannelId';
      await h.waitFor(() => h.mock.requests
          .any((r) => r.method == 'DELETE' && r.path == path));
      expect(
        h.mock.requests
            .where((r) => r.method == 'DELETE' && r.path == path)
            .map((r) => r.status),
        [200],
        reason: 'decision 80: DELETE /v3.0/channels/{id} is the owner-only '
            'hard delete. ${await h.opDebug(succeededChannelId)}',
      );
      expect(
        h.mock.state.channels.containsKey(succeededChannelId),
        isFalse,
        reason: 'decision 9: the delete is hard server-side — nobody can '
            'rejoin a group that is gone.',
      );
      expect(
        _peerChannelDeletes(h, extraMemberId),
        contains(succeededChannelId),
        reason: 'decision 9: every remaining member is told with a §10.2 '
            'ChannelDeleted so their local row is tombstoned too.',
      );
    });

    // ---- 16 -------------------------------------------------------------
    test('16. rename a group and set its photo → PATCH {name} and '
        '{avatar_url} both land → our own lines are written', () async {
      final picked = File('${h.tmpDir.path}/group.png')
        ..writeAsBytesSync(onePixelPng);
      await h.chat.renameGroup(rolesChannelId, 'Roles Renamed');
      await h.chat.setChannelAvatar(channelId: rolesChannelId, path: picked.path);

      final path = '/v3.0/channels/$rolesChannelId';
      Iterable<RecordedRequest> patches() => h.mock.requests
          .where((r) => r.method == 'PATCH' && r.path == path);
      await h.waitFor(() => patches().length >= 2);
      expect(
        patches().map((r) => r.status),
        [200, 200],
        reason: 'SYNC_PROTOCOL §11.3 spells the body snake_case; the real '
            'route 400s {avatarUrl}, which once kept every group photo '
            'from reaching anyone. ${await h.opDebug(rolesChannelId)}',
      );
      final server = h.mock.state.channels[rolesChannelId]!;
      expect(server.name, 'Roles Renamed');
      expect(h.mock.assets.containsKey(server.avatarUrl), isTrue,
          reason: 'the server is told the uploaded fileId');
      expect(
        await _groupEventKinds(h, rolesChannelId),
        containsAllInOrder([
          GroupEventKind.created,
          GroupEventKind.renamed,
          GroupEventKind.photo,
        ]),
        reason: 'the fanout skips the device that acted, so it writes its '
            'own "You …" lines',
      );
    });

    // ---- 17 -------------------------------------------------------------
    test('17. added to a group this device has never seen → GET '
        '/v3.0/channels/{id} → the roster lands with its roles', () async {
      final selfId = h.authService.currentUserId!;
      final channelId = h.mock.state.generateUuid();
      h.mock.ensureChannel(
        channelId: channelId,
        kind: 'group',
        ownerUserId: peerUserId,
        members: [peerUserId, extraMemberId],
        name: 'Late Join',
      );
      h.mock.state.channels[channelId]!.admins.add(extraMemberId);
      h.mock.addChannelMember(channelId, selfId, actorUserId: extraMemberId);

      // The channel row lands before its members (separate writes), so
      // wait on the roster, not the row.
      await h.waitForAsync(() async =>
          (await h.store.fetchChannelMembers(channelId)).length == 3);
      expect(
        h.mock.requests
            .any((r) => r.method == 'GET' && r.path == '/v3.0/channels/$channelId'),
        isTrue,
        reason: 'a ChannelMemberAdded naming us, for a group with no '
            'ChannelCreated here, is answered by fetching the group',
      );
      expect(
        {
          for (final m in await h.store.fetchChannelMembers(channelId))
            m.userId: m.role,
        },
        {peerUserId: 'owner', extraMemberId: 'admin', selfId: 'member'},
        reason: 'decision 150: GET carries roles, so the newcomer sees the '
            'same owner and admins as everyone else',
      );
      expect(await _groupEventKinds(h, channelId), [GroupEventKind.added]);
    });

    // ---- 18 -------------------------------------------------------------
    test('18. a group the server has and this device lost is adopted at '
        'login (§15.6)', () async {
      final selfId = h.authService.currentUserId!;
      final channelId = h.mock.state.generateUuid();
      h.mock.ensureChannel(
        channelId: channelId,
        kind: 'group',
        ownerUserId: selfId,
        members: [selfId, peerUserId],
        name: 'Adopted',
      );
      expect(await h.channelRow(channelId), isNull);

      await h.rebuildInboundReceiverForUser(selfId);

      expect((await h.channelRow(channelId))?['name'], 'Adopted');
      expect(await h.memberRole(channelId, selfId), 'owner');
    });

    // ---- 19 -------------------------------------------------------------
    test('19. frames received live move the pointer, so the next pull brings '
        'only the pointer\'s own millisecond (§10.6)', () async {
      final selfId = h.authService.currentUserId!;
      final channelId = dmChannelId(selfId, peerUserId);
      // Caught up: from here on the socket's frames are all there is.
      await h.pullPendingSync();
      final sent = await h.mock
          .injectPeerMessage(channelId: channelId, body: 'live and stored');
      final stamp = h.mock.messageStamps[sent.messageId]!;

      await h.waitFor(() => h.inbound!.syncPointer == stamp);
      expect(h.inbound!.syncPointer, stamp);
      expect(await h.store.syncPointer(), stamp);
      expect(await h.pullPendingSync(), 1,
          reason: '`since` is inclusive: the frame at the pointer comes '
              'back, nothing before it');
      expect(
        (await h.bodiesIn(channelId)).where((b) => b == 'live and stored'),
        hasLength(1),
        reason: 'and dedup absorbs it',
      );
    });

    // ---- 20 -------------------------------------------------------------
    test('20. the app dies between the socket and the database → the pointer '
        'never passed the push, so the next pull stores it once (§15.4a)',
        () async {
      final selfId = h.authService.currentUserId!;
      final channelId = dmChannelId(selfId, peerUserId);
      final before = await h.store.syncPointer();
      // The receiver is gone (the process died) while the socket still
      // takes the push.
      final receiver = h.inbound!;
      h.inbound = null;
      await receiver.stop();
      final arrived = <String>[];
      final sub = h.ws.pushes.listen((env) => arrived.add(env.opId));
      final sent = await h.mock
          .injectPeerMessage(channelId: channelId, body: 'lost in transit');
      await h.waitFor(() => arrived.contains(sent.opId));
      await sub.cancel();
      expect(await h.bodiesIn(channelId), isNot(contains('lost in transit')));
      expect(await h.store.syncPointer(), before);

      // Next start: a fresh receiver, then the pull.
      await h.rebuildInboundReceiverForUser(selfId);
      await h.pullPendingSync();
      expect(
        (await h.bodiesIn(channelId)).where((b) => b == 'lost in transit'),
        hasLength(1),
      );
      expect(
          await h.store.syncPointer(), h.mock.messageStamps[sent.messageId]);
    });

    // ---- 20b ------------------------------------------------------------
    test('20b. an envelope past its sender\'s ttl_sec is gone from the '
        'timeline: a pull after it expires does not bring it (§10.6)',
        () async {
      final selfId = h.authService.currentUserId!;
      final channelId = dmChannelId(selfId, peerUserId);
      // The app is away (no receiver), so only a pull could bring them.
      final receiver = h.inbound!;
      h.inbound = null;
      await receiver.stop();
      await h.mock.injectPeerMessage(
          channelId: channelId, body: 'gone in a second', ttlSec: 1);
      await h.mock.injectPeerMessage(channelId: channelId, body: 'kept a month');
      // Real time on purpose: the mock reads its own clock, as the
      // server does.
      await Future<void>.delayed(const Duration(milliseconds: 1200));

      await h.rebuildInboundReceiverForUser(selfId);
      await h.pullPendingSync();
      final bodies = await h.bodiesIn(channelId);
      expect(bodies, contains('kept a month'));
      expect(bodies, isNot(contains('gone in a second')));
    });

    // ---- 21 -------------------------------------------------------------
    test('21. a pulled frame that fails to apply keeps the pointer before it '
        'and comes back on the next pull (§10.6)', () async {
      final selfId = h.authService.currentUserId!;
      final channelId = h.mock.state.generateUuid();
      h.mock.ensureChannel(
        channelId: channelId,
        kind: 'group',
        ownerUserId: peerUserId,
        members: [peerUserId, selfId],
        name: 'Unfetched',
      );
      // Offline, so only a pull can bring it.
      await h.ws.stop();
      final before = await h.store.syncPointer();
      final sent = await h.mock
          .injectPeerMessage(channelId: channelId, body: 'needs its group');

      h.failGroupFetch = true;
      await h.pullPendingSync();
      expect(await h.channelRow(channelId), isNull);
      expect(h.inbound!.syncPointer, before,
          reason: 'its group could not be fetched, so it was not handled');
      expect(await h.store.syncPointer(), before);

      h.failGroupFetch = false;
      await h.pullPendingSync();
      expect(await h.bodiesIn(channelId), ['needs its group']);
      expect(
          await h.store.syncPointer(), h.mock.messageStamps[sent.messageId]);
    });

    // ---- 22 -------------------------------------------------------------
    test('22. a frame stamped in the pointer\'s own millisecond, written '
        'after the pull that set it, is not missed (§10.6)', () async {
      final selfId = h.authService.currentUserId!;
      final channelId = dmChannelId(selfId, peerUserId);
      final first =
          await h.mock.injectPeerMessage(channelId: channelId, body: 'same ms one');
      final stamp = h.mock.messageStamps[first.messageId]!;
      await h.pullPendingSync();
      expect(await h.store.syncPointer(), stamp);

      await h.mock.injectPeerMessage(
        channelId: channelId,
        body: 'same ms two',
        serverTimestampMs: stamp,
      );
      await h.pullPendingSync();
      final bodies = await h.bodiesIn(channelId);
      expect(bodies.where((b) => b == 'same ms one'), hasLength(1));
      expect(bodies.where((b) => b == 'same ms two'), hasLength(1),
          reason: '`since` is inclusive, so the pointer\'s millisecond is '
              'asked for again');
    });

    // ---- 23 -------------------------------------------------------------
    test('23. more than a page stored → the pull loop takes every page and '
        'the pointer ends at the newest stamp (§10.6)', () async {
      final selfId = h.authService.currentUserId!;
      final channelId = dmChannelId(selfId, peerUserId);
      late ({String messageId, String opId}) last;
      for (var i = 0; i < 520; i++) {
        last = await h.mock.injectPeerMessage(channelId: channelId, body: 'bulk $i');
      }

      expect(await h.pullPendingSync(), greaterThan(500),
          reason: 'one page is at most 500 frames: the loop pulled again');
      final rows = await h.store.db.rawQuery(
        "SELECT COUNT(*) c FROM messages WHERE channel_id = ? "
        "AND body LIKE 'bulk %'",
        [channelId],
      );
      expect(rows.single['c'], 520);
      expect(
          await h.store.syncPointer(), h.mock.messageStamps[last.messageId]);
    });

    // ---- 24 -------------------------------------------------------------
    test('24. the pointer lives with the account database: after logout and '
        'login it is kept, and a pull brings nothing new (§10.6)', () async {
      final selfId = h.authService.currentUserId!;
      final pointer = await h.store.syncPointer();
      final messages = (await h.counts())['messages'];
      await h.authService.logout();
      await _pump();

      await h.authService.sendOtp(phoneB);
      await h.authService.verifyOtp(phoneB, h.mock.sendOtpCodeFor(phoneB));
      expect(h.authService.currentUserId, selfId);
      expect(h.inbound!.syncPointer, pointer,
          reason: 'read back from the reopened account database, not '
              'restarted at this sign-in');
      await h.ws.start();
      await h.waitFor(() => h.ws.currentState == TransportState.connected);
      expect(await h.pullPendingSync(), 1,
          reason: 'only the frame at the pointer\'s own millisecond');
      expect((await h.counts())['messages'], messages);
    });

    // ---- 25 -------------------------------------------------------------
    test('25. a message that will not decrypt reads "Waiting for this '
        'message"; the phone asks, and the re-send takes its place '
        '(decision 188)', () async {
      final selfId = h.authService.currentUserId!;
      final channelId = dmChannelId(selfId, peerUserId);
      Future<int> unread() async => (await h.store.fetchChannelList())
              .where((c) => c.channelId == channelId)
              .firstOrNull
              ?.unreadCount ??
          0;
      final unreadBefore = await unread();
      h.mock.holdResends = true;
      await h.mock.injectPeerMessage(channelId: channelId, body: 'just before');
      final lost = await h.mock.injectPeerMessage(
          channelId: channelId, body: 'lost, then re-sent', corrupt: true);
      await h.mock.injectPeerMessage(channelId: channelId, body: 'just after');
      await h.pullPendingSync();
      final placeholderId = undecryptedMessageId(peerUserId, lost.opId);
      await h.waitForAsync(
          () async => (await h.store.fetchMessage(placeholderId)) != null);
      final placeholder = (await h.store.fetchMessage(placeholderId))!;
      expect(placeholder.contentType, kUndecryptedType);
      expect(await h.store.syncPointer(),
          greaterThanOrEqualTo(placeholder.serverTimestampMs!),
          reason: 'handled: the pointer moves on past it');

      // The phone asked the sender, on their 1:1 channel, without the
      // request itself being readable as chat content.
      await h.waitFor(() => h.mock.peerResendRequests.isNotEmpty);
      final ask = h.mock.peerResendRequests.last.env;
      expect([ask.channelId, ask.payload.sublist(0, 3)],
          [channelId, [kSealedMarker, kSealedVersion, 5]]);

      // The sender re-sent it; it lands where the placeholder was.
      await h.mock.releaseResends();
      await h.waitForAsync(() async =>
          (await h.bodiesIn(channelId)).contains('lost, then re-sent'));
      expect(await h.store.fetchMessage(placeholderId), isNull);
      final bodies = await h.bodiesIn(channelId);
      expect(bodies.sublist(bodies.length - 3),
          ['just before', 'lost, then re-sent', 'just after']);
      expect(bodies.where((b) => b == 'lost, then re-sent'), hasLength(1));
      expect(await unread(), unreadBefore + 3,
          reason: 'the placeholder leaves the unread count with its row');
    });
  });
}

/// The [GroupEvent] kinds written into [channelId], oldest first.
Future<List<GroupEventKind>> _groupEventKinds(
  _Harness h,
  String channelId,
) async =>
    [
      for (final r in await h.store.db.query(
        'messages',
        where: 'channel_id = ? AND content_type = ?',
        whereArgs: [channelId, kGroupEventType],
        orderBy: 'server_timestamp_ms, message_id',
      ))
        GroupEvent.parse(r['body'] as String?)!.kind,
    ];

/// Channel ids in the §10.2 `ChannelDeleted` events fanned to [userId].
List<String> _peerChannelDeletes(_Harness h, String userId) {
  final out = <String>[];
  for (final frame in h.mock.state.newFramesFor(userId)) {
    try {
      final env = pb.WsEnvelope.fromBuffer(frame);
      if (env.type != pb.WsType.WS_PUSH) continue;
      final payload = env.push.payload;
      if (payload.isEmpty || payload[0] != 0x53) continue;
      final sep = pb.ServerEventPayload.fromBuffer(payload.sublist(1));
      if (sep.type == pb.ServerEventType.CHANNEL_DELETED) {
        out.add(sep.channelDeleted.channelId);
      }
    } catch (_) {
      // Not a server event — not our business here.
    }
  }
  return out;
}

/// Server-authored §10.2 events fanned to the seed peer. Reads what is
/// new, like [_Harness.peerInbox], and keeps only the profile edits.
List<pb.ProfileEdited> _peerProfileEdits(_Harness h) {
  final out = <pb.ProfileEdited>[];
  for (final frame in h.mock.state.newFramesFor(peerUserId)) {
    try {
      final env = pb.WsEnvelope.fromBuffer(frame);
      if (env.type != pb.WsType.WS_PUSH) continue;
      final payload = env.push.payload;
      if (payload.isEmpty || payload[0] != 0x53) continue;
      final sep = pb.ServerEventPayload.fromBuffer(payload.sublist(1));
      if (sep.type == pb.ServerEventType.PROFILE_EDITED) {
        out.add(sep.profileEdited);
      }
    } catch (_) {
      // Not a server event — not our business here.
    }
  }
  return out;
}

const _ntfy = 'io.heckel.ntfy';

// ---------------------------------------------------------------------------
// Harness — the lib/main.dart initializeApp() wiring, minus the widgets.
// ---------------------------------------------------------------------------

bool _rust = false;

class _Harness {
  final MockServer mock;
  final Directory tmpDir;
  final AuthClient authClient;
  final AuthService authService;
  final WsTransport ws;
  final RestTransport rest;
  // The signed-in account's, like AppServices: built by [openAccount].
  late ChatStore store;
  late SyncScheduler scheduler;
  late ChatService chat;
  E2eeRecordStore? records;
  MessageCrypto? crypto;
  CoreProcess? core;
  Future<AskCore>? coreOpening;
  InboundReceiver? inbound;
  late final StreamSubscription<TransportState> _wsStateSub;

  _Harness._({
    required this.mock,
    required this.tmpDir,
    required this.authClient,
    required this.authService,
    required this.ws,
    required this.rest,
  });

  static Future<_Harness> boot() async {
    final mock = await MockServer.start(); // strict: true, seed peer on
    // tmpDir is still the scratch space for picked attachments and the
    // asset cache; the stores themselves are in-memory (see
    // [openAccount]) so nothing survives the file and no two test files
    // can ever meet on a path.
    // The WAL pragma has its own file-backed check in
    // packages/vartalap_store/test/schema_boot_test.dart.
    final tmpDir = await Directory.systemTemp.createTemp('vartalap_golden');

    final authClient = AuthClient(baseUrl: mock.apiUrl);
    final authService =
        AuthService(client: authClient, storage: _InMemoryStorage());
    await authService.init();

    final ws = WsTransport(endpoint: mock.wsUrl, auth: authClient);
    final rest = RestTransport(baseUrl: mock.apiUrl, auth: authClient);
    await ws.start(); // no accesskey yet → stays disconnected

    final h = _Harness._(
      mock: mock,
      tmpDir: tmpDir,
      authClient: authClient,
      authService: authService,
      ws: ws,
      rest: rest,
    );
    // main.dart initializeApp: the account's half opens at login and
    // closes at logout.
    authService.onLogin = h.openAccount;
    authService.onLogout = h.closeAccount;
    // main.dart App.initState: keys go up once the username lands.
    authService.usernameChange.listen((u) {
      if (u != null) unawaited(h.publishKeys());
    });
    // main.dart App.initState: re-pull on every WS reconnect.
    h._wsStateSub = ws.state.listen((s) {
      if (s == TransportState.connected) unawaited(h.pullPendingSync());
    });
    return h;
  }

  /// AppServices.openAccount, with an in-memory store standing in for
  /// the account's file.
  Future<void> openAccount(String userId) async {
    // A `memdb` database named by the account's path, which lives as
    // long as any connection does: the keeper holds it across a logout
    // and the next login, as the file would (account_db_test's trick;
    // the empty file spares sqflite making a parent dir for the URI).
    // The Rust core opens the same one, in a process beside: a file then.
    final path = '${tmpDir.path}/vartalap_v3_$userId.db';
    File(path).createSync();
    final uri = _rust ? path : 'file:$path?vfs=memdb';
    if (!_rust) {
      _keepers[uri] ??= await databaseFactoryFfi.openDatabase(uri,
          options: OpenDatabaseOptions(singleInstance: false));
    }
    store =
        await patient(await ChatStore.open(path: uri, selfUserId: userId));
    final records = this.records =
        await authService.openCryptoRecords(store.db, userId);
    await store.initSyncPointer(freshSyncPointer(authClient.signedInAt));
    final crypto = this.crypto = MessageCrypto(
      crypto: E2eeCrypto(
        db: store.db,
        records: records,
        selfUserId: userId,
        selfDeviceId: authClient.deviceId!,
        directory: authClient.getDeviceKeys,
        claim: (user, device, generation) => authClient
            .claimDeviceKeys(user, deviceId: device, generation: generation),
      ),
      store: store,
      ws: ws,
      selfUserId: userId,
    );
    scheduler = SyncScheduler(
      store: store,
      wsTransport: ws,
      restTransport: rest,
      backoff: const FixedBackoff(Duration(milliseconds: 50)),
      clock: Clock.system,
    )
      ..selfUserId = userId
      ..seal = crypto.seal;
    crypto.tick = scheduler.tickSoon;
    if (_rust) {
      final opening = coreOpening = CoreProcess.open(
              db: path,
              user: userId,
              device: authClient.deviceId!,
              key: records.wrappingKey)
          .then((core) => crypto.core = (this.core = core).ask);
      scheduler.sendBy(opening, authClient.ask);
    }
    await scheduler.start();
    chat = ChatService(
      store: store,
      scheduler: scheduler,
      authClient: authClient,
      wsTransport: ws,
      uuidGen: Uuid7Gen(userIdBits: Uuid7Gen.parseUserIdHex(userId)),
      clock: Clock.system,
    )..crypto = crypto;
    await rebuildInboundReceiverForUser(userId);
    if (authService.username != null) await publishKeys();
  }

  /// AppServices.publishKeys: best effort, a logout may close the store
  /// under it.
  Future<void> publishKeys() async {
    try {
      await ensureKeysPublished(store.db, records!, authClient,
          core: !_rust
              ? null
              : ({required bool more}) async {
                  final said = await (await coreOpening!)({
                    'keys': {
                      'now': DateTime.now().millisecondsSinceEpoch,
                      'more': more
                    }
                  });
                  return E2eeKeyUpload.fromJson(
                      said['upload'] as Map<String, dynamic>);
                });
    } catch (_) {}
  }

  /// AppServices.closeAccount.
  Future<void> closeAccount({bool erase = false}) async {
    if (!store.db.isOpen) return;
    await ws.stop();
    final prev = inbound;
    inbound = null;
    chat.bindTypingSource(null);
    chat.bindDeliverySource(null);
    await prev?.stop();
    await scheduler.stop();
    await core?.close();
    core = null;
    await crypto?.crypto.close();
    crypto = null;
    await store.close();
  }

  final Map<String, Database> _keepers = {};

  Future<void> shutdown() async {
    await _wsStateSub.cancel();
    await closeAccount();
    for (final k in _keepers.values) {
      await k.close();
    }
    await ws.dispose();
    await rest.dispose();
    await authService.dispose();
    await mock.stop();
    try {
      tmpDir.deleteSync(recursive: true);
    } catch (_) {}
  }

  /// AppServices.pullPendingSync.
  Future<int> pullPendingSync() => pullPendingPages(rest, ws, inbound);

  /// While set, [InboundReceiver.resolveGroup] fails the way it does
  /// offline: the frame that needed the group is not stored.
  bool failGroupFetch = false;

  /// AppServices.rebuildInboundReceiverForUser.
  Future<void> rebuildInboundReceiverForUser(String userIdHex) async {
    final prev = inbound;
    inbound = null;
    chat.bindTypingSource(null);
    chat.bindDeliverySource(null);
    await prev?.stop();
    final next = InboundReceiver(
      store: store,
      pushes: ws.pushes,
      localUserId: userIdHex,
      resolveProfile: (userId) => _resolveContactProfile(authClient, userId),
      resolveGroup: (channelId) async {
        if (failGroupFetch) throw const SocketException('offline');
        final json = await authClient.getChannel(channelId);
        return json == null ? null : groupRosterFromJson(json);
      },
      open: crypto!.open,
      applied: crypto!.applied,
      undecryptable: crypto!.requestResend,
      core: coreOpening,
      server: (path, body) {
        if (failGroupFetch) throw const SocketException('offline');
        return authClient.ask(path, body);
      },
      queued: scheduler.tickSoon,
    );
    await next.start();
    inbound = next;
    chat.adoptGroup = (channelId, json) =>
        next.adoptGroups({channelId: groupRosterFromJson(json)});
    // AppServices._adoptServerGroups, awaited here so a test can look;
    // best-effort there too (no username yet → 403, offline → throws).
    try {
      await next.adoptGroups({
        for (final g in await authClient.getChannels())
          g['channel_id'] as String: groupRosterFromJson(g),
      });
    } catch (_) {}
    chat.bindTypingSource(next.typingEvents);
    chat.bindDeliverySource(next.peerMessagesStored);
  }

  /// AUTH_CONTRACT §3.1/§3.2 (verify opens the account through
  /// [openAccount]) plus the post-login wiring `App.initState` runs off
  /// authStateChange (connect the WS, pull the queue).
  Future<void> login(String phone) async {
    await authService.sendOtp(phone);
    await authService.verifyOtp(phone, mock.sendOtpCodeFor(phone));
    await ws.start();
    await waitFor(() => ws.currentState == TransportState.connected);
    await pullPendingSync();
    await _pump();
  }

  // ---- queries ---------------------------------------------------------

  Future<Map<String, Object?>?> channelRow(String channelId) async {
    final rows = await store.db.query(
      'channels',
      where: 'channel_id = ?',
      whereArgs: [channelId],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.single;
  }

  /// Bodies of [channelId]'s messages, oldest first.
  Future<List<String?>> bodiesIn(String channelId) async => [
        for (final r in await store.db.query(
          'messages',
          columns: const ['body'],
          where: 'channel_id = ?',
          whereArgs: [channelId],
          orderBy: 'server_timestamp_ms, message_id',
        ))
          r['body'] as String?,
      ];

  Future<Map<String, int>> counts() async {
    Future<int> count(String table) async {
      final r = await store.db.rawQuery('SELECT COUNT(*) c FROM $table');
      return (r.single['c'] as int?) ?? 0;
    }

    return {
      'channels': await count('channels'),
      'messages': await count('messages'),
      'contacts': await count('contacts'),
    };
  }

  /// Everything the mock has fanned to the seed peer since the last
  /// call, decoded to ChatPayloads. The peer has no client in this
  /// harness, so the stored fanout is exactly the "did the other side
  /// get it" question.
  final List<pb.ChatPayload> peerInboxSeen = [];

  /// Read first, then look: the store only fills as the server
  /// processes ops, so a poll that doesn't read never sees them.
  bool peerSaw(
    pb.ChatPayloadType type, {
    String? messageId,
    String? body,
  }) {
    peerInbox();
    // Decision 218: a message id is 16 bytes; a receipt carries none, only
    // its marker, the message's stamp.
    bool names(pb.ChatPayload p, String id) => p.messageId.isEmpty
        ? p.markerServerTimestampMs.toInt() == mock.messageStamps[id]
        : uuidText(p.messageId) == id;
    return peerInboxSeen.any((p) =>
        p.type == type &&
        (messageId == null || names(p, messageId)) &&
        (body == null || p.body == body));
  }

  /// What the seed peer's phone opened (decision 188: the wire carries
  /// only ciphertext), since the last call.
  List<pb.ChatPayload> peerInbox() {
    final out = <pb.ChatPayload>[];
    final opened = mock.peerOpened;
    for (final o in opened.skip(_peerRead)) {
      if (o.userId != peerUserId || o.env.ephemeral) continue;
      if (o.payload.isEmpty || o.payload[0] == 0x53) continue;
      try {
        out.add(pb.ChatPayload.fromBuffer(o.payload));
      } catch (_) {
        // Not a chat payload — not our business here.
      }
    }
    _peerRead = opened.length;
    peerInboxSeen.addAll(out);
    return out;
  }

  int _peerRead = 0;

  /// The role [userId] holds in [channelId], or null when there is no
  /// active membership row.
  Future<String?> memberRole(String channelId, String userId) async {
    final rows = await store.db.query(
      'channel_members',
      columns: const ['role'],
      where: 'channel_id = ? AND user_id = ? AND removed_at IS NULL',
      whereArgs: [channelId, userId],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.single['role'] as String?;
  }

  /// `user_id:emoji` for every reaction on [messageId].
  Future<List<String>> reactionsOf(String messageId) async {
    final rows = await store.db.query(
      'reactions',
      where: 'message_id = ?',
      whereArgs: [messageId],
    );
    return rows
        .map((r) => '${r['user_id']}:${r['emoji']}')
        .toList();
  }

  List<RecordedRequest> channelPosts(String channelId) => mock.requests
      .where((r) =>
          r.method == 'POST' &&
          r.path == '/v3.0/channels' &&
          r.body['channel_id'] == channelId)
      .toList();

  /// Dump the outbound queue for a resource — the detail that turns a
  /// bare "expected sent, got rejected" into a named contract breach.
  Future<String> opDebug(String resourceId) async {
    final rows = await store.db.query(
      'outbound_ops',
      where: 'resource_id = ?',
      whereArgs: [resourceId],
      orderBy: 'rowid',
    );
    final dump = rows
        .map((r) => 'status=${r['status']} '
            'err=${r['last_error']}')
        .join(' | ');
    return 'outbound_ops[$resourceId]: ${dump.isEmpty ? '<empty>' : dump}';
  }

  /// Send [body] and wait until the optimistic row leaves
  /// pending/sending (ACK or reject). Sequential by design: the
  /// scheduler is per-resource serial, so the next send would queue
  /// behind this one anyway.
  Future<MessageRow?> sendAndSettle(String channelId, String body) async {
    await chat.sendMessage(
      channelId: channelId,
      body: body,
      authorUserId: authService.currentUserId!,
    );
    String? messageId;
    await waitForAsync(() async {
      final rows = await store.fetchChannelMessages(channelId);
      final row = rows.where((m) => m.body == body).firstOrNull;
      messageId = row?.messageId;
      return row != null &&
          row.state != MessageState.pending &&
          row.state != MessageState.sending;
    });
    if (messageId == null) return null;
    return store.fetchMessage(messageId!);
  }

  // ---- waiting ---------------------------------------------------------

  /// Poll [cond] until true or [timeout]. Never throws — the caller's
  /// `expect` produces the failure message, so the spec reference stays
  /// attached to the assertion.
  Future<void> waitFor(bool Function() cond,
      {Duration timeout = budget}) async {
    final sw = Stopwatch()..start();
    while (!cond() && sw.elapsed < timeout) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  Future<void> waitForAsync(Future<bool> Function() cond,
      {Duration timeout = budget}) async {
    final sw = Stopwatch()..start();
    while (!(await cond()) && sw.elapsed < timeout) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }
}

Future<void> _pump() => Future<void>.delayed(const Duration(milliseconds: 50));

/// Mirrors lib/main.dart's `_resolveContactProfile` — the
/// [InboundReceiver.resolveProfile] wiring for decision 79's stranger-DM
/// backfill.
Future<ContactProfile?> _resolveContactProfile(
  AuthClient client,
  String userId,
) async {
  final json = await client.getUser(userId);
  return ContactProfile(
    username: json['username'] as String?,
    displayName: json['displayName'] as String?,
    avatarUrl: json['avatarUrl'] as String?,
  );
}

/// The ChatPayload type inside [e], as the seed peer's phone opened it:
/// the wire carries only ciphertext (decision 188).
/// [p]'s message id in text form (decision 218: 16 bytes inside).
String _idOf(pb.ChatPayload p) =>
    p.messageId.isEmpty ? '' : uuidText(p.messageId);

pb.ChatPayloadType? _openedType(_Harness h, RecordedEnvelope e) {
  for (final o in h.mock.peerOpened) {
    if (o.env.opId != e.opId) continue;
    try {
      return pb.ChatPayload.fromBuffer(o.payload).type;
    } catch (_) {
      return null;
    }
  }
  return null;
}

bool _contains(List<int> haystack, List<int> needle) {
  for (var i = 0; i + needle.length <= haystack.length; i++) {
    var same = true;
    for (var j = 0; j < needle.length && same; j++) {
      same = haystack[i + j] == needle[j];
    }
    if (same) return true;
  }
  return false;
}

String _preview(List<int> payload) {
  try {
    return '"${utf8.decode(payload)}"';
  } catch (_) {
    return '${payload.length} opaque bytes';
  }
}

/// flutter_secure_storage has no platform channel under `flutter test`;
/// same in-memory stand-in the existing auth_service_test uses.
class _InMemoryStorage implements FlutterSecureStorage {
  final Map<String, String> _data = {};

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async =>
      _data[key];

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (value == null) {
      _data.remove(key);
    } else {
      _data[key] = value;
    }
  }

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    _data.remove(key);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    throw UnsupportedError(
      '_InMemoryStorage.${invocation.memberName} — not implemented for tests',
    );
  }
}
