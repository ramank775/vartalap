import 'dart:async';
import 'dart:convert';
import 'dart:math' show max;
import 'dart:typed_data';

import 'package:vartalap_proto/vartalap_proto.dart' as pb;
import 'package:vartalap_store/vartalap_store.dart';
import 'package:vartalap_transport/vartalap_transport.dart'
    show
        FrameClass,
        InboundEnvelope,
        dmChannelId,
        isDmChannelId,
        kEnvelopeFlagAgain,
        kEnvelopeFlagSilent,
        uuidText;

import 'clock.dart';
import 'core_sender.dart' show AskCore, AskServer;
import 'uuid7.dart';

/// Public-profile fields needed to backfill a `contacts` row for a peer
/// we've never discovered (decision 79) — a subset of `GET
/// /v3.0/users/{user_id}`'s response, kept minimal so this pure-Dart
/// package doesn't need `vartalap_transport`'s JSON shape.
class ContactProfile {
  final String? username;
  final String? displayName;
  final String? avatarUrl;

  const ContactProfile({this.username, this.displayName, this.avatarUrl});
}

/// A group as `GET /v3.0/channels[/{id}]` describes it: every member
/// mapped to `owner`, `admin` or `member`.
typedef GroupRoster = ({
  String? name,
  String? avatarUrl,
  Map<String, String> roles,
  int createdAt,
});

/// One element of `GET /v3.0/channels` as a [GroupRoster]. A server
/// from before `roles` (decision 150) lists members only: all plain
/// members, until role events say otherwise.
GroupRoster groupRosterFromJson(Map<String, dynamic> json) => (
      name: json['name'] as String?,
      avatarUrl: json['avatar_url'] as String?,
      roles: {
        for (final id in (json['members'] as List? ?? const []).cast<String>())
          id: 'member',
        ...?(json['roles'] as Map?)?.cast<String, String>(),
      },
      createdAt: (json['created_at'] as num?)?.toInt() ?? 0,
    );

/// One typing-indicator event observed on the inbound WS stream. Emitted
/// from `InboundReceiver.typingEvents` when an envelope marked
/// `ephemeral=true` carries a `ChatPayload{TYPE_TYPING}` body (decision
/// 56) — or a server-authored `ServerEventPayload{Typing}`, which stays
/// decodable in case the gateway ever emits one. Lossy by design —
/// recipients should treat absence as "not typing" and expire any
/// active indicator after a short TTL.
class TypingEvent {
  final String channelId;
  final String userId;
  final bool isTyping;
  final int emittedAtMs;

  const TypingEvent({
    required this.channelId,
    required this.userId,
    required this.isTyping,
    required this.emittedAtMs,
  });
}

/// Inbound WS_PUSH receiver per SYNC_PROTOCOL.md §10.5 and
/// SPIKE_A_SCHEMA.md §5.4.
///
/// Consumes a stream of [InboundEnvelope]s (from `WsTransport.pushes`),
/// dedups against [ChatStore.hasSeenOpId], routes by `payload[0]`
/// (0x53 → ServerEventPayload, else → ChatPayload), and applies the
/// payload to the local projections via the inbound writer methods on
/// [ChatStore].
///
/// Runs independently of [SyncScheduler] — the two layers only meet at
/// the store. [stop] mirrors the scheduler's `_track`-based drain so a
/// caller doing `await receiver.stop(); await store.close()` won't race
/// an in-flight apply against a closed DB.
///
/// `ServerEventPayload` handling (SYNC_PROTOCOL.md §10.2) covers the
/// v3.0 channel/membership lifecycle (CHANNEL_CREATED,
/// CHANNEL_MEMBER_ADDED, CHANNEL_MEMBER_REMOVED, CHANNEL_EDITED,
/// CHANNEL_DELETED) and the user-profile fanout (PROFILE_EDITED,
/// USERNAME_CHANGED). Any remaining unhandled variants fall through to
/// [_logServerEventFallback] — `op_id_seen` is intentionally NOT
/// recorded for those so a later client release can apply them on
/// re-fanout.
/// What [InboundReceiver.open] hands back (decision 188).
typedef OpenedPayload = ({List<int> payload, String retryOf});

class InboundReceiver {
  final ChatStore store;
  final Stream<InboundEnvelope> pushes;
  final String localUserId;
  final Clock clock;

  /// Fetches a peer's public profile (`GET /v3.0/users/{user_id}`) for
  /// the decision-79 "stranger DM" backfill — injected so this pure-Dart
  /// package never depends on `vartalap_transport`. `null` disables the
  /// backfill (e.g. in tests that don't care about it).
  final Future<ContactProfile?> Function(String userId)? resolveProfile;

  /// Fetches a group this device has no row for (`GET
  /// /v3.0/channels/{id}`): one we were added to after it was created
  /// has no `ChannelCreated` to build it from. Injected for the same
  /// reason as [resolveProfile]; `null` drops such frames as before.
  final Future<GroupRoster?> Function(String channelId)? resolveGroup;

  /// End-to-end encryption (decision 188): the ChatPayload bytes sealed in
  /// a client envelope, and the op it re-sends ('' for none). An empty
  /// payload is a control frame the crypto took (a group key, a re-send
  /// request); null is an op that will never open here, which becomes a
  /// "Waiting for this message" row and an [undecryptable] call. A throw
  /// (the database) leaves the frame unhandled, the pull pointer before
  /// it. Unset: payloads are read as they are.
  final Future<OpenedPayload?> Function(InboundEnvelope env)? open;

  /// After an undecryptable op's placeholder is stored: ask its sender to
  /// re-send it.
  final Future<void> Function(InboundEnvelope env)? undecryptable;

  /// After a stored op applied, so [open] can drop what it staged for it.
  final Future<void> Function(InboundEnvelope env)? applied;

  /// Live location (SYNC_PROTOCOL §21): the app applies the
  /// TYPE_LIVE_LOCATION_* ops (a share itself is a message). Unset: they
  /// are recorded as seen and dropped.
  final Future<void> Function(InboundEnvelope env, pb.ChatPayload chat)?
      liveLocation;

  /// After a message from someone else is stored in [channelId]: the app
  /// puts its photos and videos in the gallery (Media visibility). Not
  /// awaited: a download must not hold up the frames behind it.
  final void Function(String channelId, pb.ChatPayload chat)? peerMessage;

  /// §28, decision 305: this phone lost some of its own messages in
  /// [channelId] (a receipt from [peer] covers one it does not hold): ask
  /// [peer] for its copies of ours stamped after [sinceMs] up to [upToMs].
  final void Function(String channelId, String peer, int sinceMs, int upToMs)?
      askOwnMessages;

  /// §28: [requester] lost some of its own messages in [channelId]: send
  /// back our copies of the ones it wrote stamped after [sinceMs] up to
  /// [upToMs].
  final void Function(
          String requester, String channelId, int sinceMs, int upToMs)?
      resendOwnMessages;

  /// Settings › Privacy › Read receipts (decision 223): while it says no,
  /// a DM peer's read receipt counts as delivered only (WhatsApp: who
  /// sends none sees none). A group's are applied as ever. Unset: on.
  final bool Function()? dmReadReceipts;

  /// Decision 285: someone whose number this phone looked up and did not
  /// find can be found now ([userId]). The app looks the address book up
  /// again. Not awaited: a lookup must not hold up the frames behind it.
  final void Function(String userId)? contactJoined;

  /// The Rust core, once it has the account open: it receives then, in place
  /// of everything here, and says what is left for the app to do
  /// (rust/vartalap/src/running.rs). Frames wait for it to open. If it does
  /// not, and for an op it fails on, [open] and the rest do it as before.
  final Future<AskCore>? core;

  /// Its questions to the server: a group this phone has no row for.
  final AskServer? server;

  /// The core has something to send or to ask of its own: a re-send, a request
  /// for one, someone's keys.
  final void Function()? queued;

  AskCore? _core;
  StreamSubscription<InboundEnvelope>? _sub;
  bool _running = false;

  /// §28: what we asked whom for, by `channel|peer`: a returned copy is
  /// kept only inside that range.
  ///
  /// ponytail: in memory, so an answer landing after a restart is
  /// dropped. Persist it if answers turn out to come that late.
  final Map<String, ({int since, int upTo})> _asked = {};

  /// Tests only: runs every apply, so that the Rust receiver (vartalap_core) can
  /// be held against this one, on the same op and database.
  static Future<void> Function(InboundReceiver receiver, InboundEnvelope env,
      Future<void> Function() apply)? check;
  Map<String, ({int since, int upTo})> get asked => _asked;

  final Set<Future<void>> _inFlight = <Future<void>>{};

  /// user_ids with a [resolveProfile] call currently in flight — a
  /// synchronous `add`/`remove` guard so a channel event that repeats
  /// the same unknown member (ChannelCreated then MemberAdded in quick
  /// succession) never fires a second fetch for it.
  final Set<String> _profileFetchInFlight = <String>{};

  /// Applies run one at a time, in arrival order. Two frames delivered
  /// in the same microtask batch would otherwise both clear the
  /// `hasSeenOpId` check before either wrote `op_id_seen`, and the
  /// loser blew up on the UNIQUE constraint — losing the apply. Serial
  /// also means a live message can never overtake the
  /// `ChannelCreated` it depends on.
  Future<void> _chain = Future<void>.value();

  /// Ephemeral typing-event fanout. Broadcast so multiple chat screens
  /// can subscribe; never replayed because typing is intentionally lossy
  /// (see Typing proto contract).
  final StreamController<TypingEvent> _typingCtrl =
      StreamController<TypingEvent>.broadcast();

  /// Subscribers (e.g. open chat screens) filter by `channelId` + ignore
  /// own-user events.
  Stream<TypingEvent> get typingEvents => _typingCtrl.stream;

  final StreamController<String> _peerMessageCtrl =
      StreamController<String>.broadcast();

  /// Channel ids that just stored a message from someone else. ChatService
  /// turns bursts of these into one TYPE_DELIVERY_RECEIPT per channel.
  Stream<String> get peerMessagesStored => _peerMessageCtrl.stream;

  /// Synchronous so a listener has every op_id before [drainPending]
  /// returns: the sync pull checks its page right after it.
  final StreamController<String> _handledCtrl =
      StreamController<String>.broadcast(sync: true);

  /// §10.6 — op_ids of the non-ephemeral envelopes this receiver has
  /// handled: stored, already seen, or dropped on purpose. Nothing is
  /// emitted for an apply that threw. The sync pull reads it to tell
  /// whether its whole page went in.
  Stream<String> get handled => _handledCtrl.stream;

  /// §10.6 — the pull pointer: the newest `server_timestamp_ms` among
  /// the envelopes handled, kept in the account's store, the next
  /// pull's `since`. Loaded by [start].
  int get syncPointer => _syncPointer;
  int _syncPointer = 0;

  /// While held, a handled frame does not move [syncPointer] on its own:
  /// something before it may be missing — a frame that failed, or what
  /// a pull still running has yet to bring. Only a pull that got
  /// through every page releases it ([advanceSyncPointer]); until the
  /// first one, nothing is known, so it starts held.
  bool _pointerHeld = true;

  /// Bumped by every hold, so a pull can tell whether one landed while
  /// it ran.
  int _holds = 0;

  InboundReceiver({
    required this.store,
    required this.pushes,
    required this.localUserId,
    this.clock = Clock.system,
    this.resolveProfile,
    this.resolveGroup,
    this.open,
    this.applied,
    this.undecryptable,
    this.liveLocation,
    this.peerMessage,
    this.askOwnMessages,
    this.resendOwnMessages,
    this.dmReadReceipts,
    this.contactJoined,
    this.core,
    this.server,
    this.queued,
  }) {
    // [start] deals with one that does not open, which may be known before
    core?.ignore();
  }

  /// Subscribe to inbound pushes. Idempotent — re-calling after [stop]
  /// is supported and re-subscribes.
  Future<void> start() async {
    if (_running) return;
    _running = true;
    _syncPointer = await store.syncPointer();
    if (core case final core?) {
      unawaited(_track(_chain = _chain.then((_) async {
        try {
          _core = await core;
        } catch (e) {
          // ignore: avoid_print
          print('InboundReceiver: the core did not open: $e');
        }
      })));
    }
    _sub = pushes.listen(
      (env) => _track(_chain = _chain.then((_) async {
            await (check?.call(this, env, () => _apply(env)) ?? _apply(env));
            // Not running: [stop] landed mid-apply, which returns early
            // without storing. Ephemeral envelopes are never stored
            // server-side, so no pull would bring them.
            if (!_running || env.ephemeral) return;
            if (env.opId.isNotEmpty && !_handledCtrl.isClosed) {
              _handledCtrl.add(env.opId);
            }
            if (!_pointerHeld) {
              await _moveSyncPointer(env.serverTimestampMs);
            }
          }).catchError(
            (Object e) {
              // Keep the chain alive: one bad frame must not stop every
              // later one from applying. It does stop the pointer, so
              // the next pull from there brings this frame back.
              holdSyncPointer();
              // ignore: avoid_print
              print('InboundReceiver: apply failed '
                  'channel=${env.channelId} op_id=${env.opId}: $e');
            },
          )),
      onError: (_) {},
    );
  }

  /// Stop listening and wait for every in-flight apply to finish. After
  /// this returns the caller can safely close [ChatStore] without
  /// racing a mid-transaction write.
  Future<void> stop() async {
    _running = false;
    await _sub?.cancel();
    _sub = null;
    while (_inFlight.isNotEmpty) {
      await Future.wait(_inFlight.toList());
    }
    if (!_typingCtrl.isClosed) await _typingCtrl.close();
    if (!_peerMessageCtrl.isClosed) await _peerMessageCtrl.close();
    if (!_handledCtrl.isClosed) await _handledCtrl.close();
  }

  Future<void> _track(Future<void> future) {
    _inFlight.add(future);
    future.whenComplete(() => _inFlight.remove(future));
    return future;
  }

  /// Wait for every currently-tracked apply to finish. Unlike [stop],
  /// keeps the subscription live — the receiver keeps consuming new
  /// frames after this returns. Used by the client-triggered sync pull
  /// to gate "WS buffer flush" on "pulled events fully applied" so a
  /// live message that depends on a pulled `ChannelCreated` never
  /// races ahead of it.
  Future<void> drainPending() async {
    // A frame just added to [pushes] reaches the listener in a later
    // microtask, so it is not tracked yet: let those deliveries run
    // first, or a pull that has just injected its page finds nothing
    // to wait for.
    await Future<void>(() {});
    while (_inFlight.isNotEmpty) {
      await Future.wait(_inFlight.toList());
    }
  }

  /// Stop single frames moving [syncPointer] until a pull has caught up
  /// ([advanceSyncPointer] with the returned token).
  int holdSyncPointer() {
    _pointerHeld = true;
    return ++_holds;
  }

  /// A pull handled every frame of a page, up to [ms]: move
  /// [syncPointer] there. With [release], the [holdSyncPointer] token
  /// the pull took when it began — passed on its last page — single
  /// frames move it again, unless something held it since. Queued
  /// behind the frames already arriving, like every apply.
  Future<void> advanceSyncPointer(int ms, {int? release}) => _track(
        _chain = _chain.then((_) async {
          if (!_running) return;
          await _moveSyncPointer(ms);
          if (release == _holds) _pointerHeld = false;
        }).catchError((Object e) {
          // ignore: avoid_print
          print('InboundReceiver: advanceSyncPointer failed: $e');
        }),
      );

  /// Never backwards: an envelope stamped earlier than one already
  /// handled leaves it alone.
  /// ponytail: one small write per live frame on top of its apply; fold
  /// it into the apply's transaction if that ever shows.
  Future<void> _moveSyncPointer(int ms) async {
    if (ms <= _syncPointer) return;
    _syncPointer = ms;
    await store.setSyncPointer(ms);
  }

  /// §15.6 — the groups the server lists that this device has no row
  /// for (a reinstall, or an add whose event never got here). Queued
  /// behind inbound frames, like every other channel write.
  Future<void> adoptGroups(Map<String, GroupRoster> groups) => _track(
        _chain = _chain.then((_) async {
          for (final MapEntry(:key, :value) in groups.entries) {
            await _adopt(key, value);
          }
        }).catchError((Object e) {
          // ignore: avoid_print
          print('InboundReceiver: adoptGroups failed: $e');
        }),
      );

  Future<void> _adopt(String channelId, GroupRoster group) async {
    if (_core case final core?) {
      try {
        return await _told(await core({
          'adopt': {
            'channel': channelId,
            'now': clock.nowMs(),
            'group': {
              'name': group.name,
              'avatar_url': group.avatarUrl,
              'roles': group.roles,
              'created_at': group.createdAt,
            },
          }
        }));
      } catch (e) {
        // ignore: avoid_print
        print('InboundReceiver: the core: $e');
      }
    }
    await _materializeGroup(channelId, group);
  }

  Future<void> _apply(InboundEnvelope env) async {
    if (!_running) return;
    final core = _core;
    if (core == null) return _applyHere(env);
    Map<String, Object?>? answer;
    while (true) {
      final Map<String, dynamic> said;
      try {
        said = await core({
          'receive': {
            'op': env.opId,
            'channel': env.channelId,
            'user': env.senderUserId,
            'device': env.senderDeviceId,
            'peer': env.peer,
            'payload': base64Encode(env.payload),
            'ephemeral': env.ephemeral,
            'ttl': env.ttlSec,
            'flags': env.flags,
            'at': env.serverTimestampMs,
            'now': clock.nowMs(),
            'readReceipts': dmReadReceipts?.call() ?? true,
            'answer': answer,
          }
        });
      } catch (e) {
        // it changed nothing
        // ignore: avoid_print
        print('InboundReceiver: the core, op_id=${env.opId}: $e');
        return _applyHere(env);
      }
      final path = said['ask'] as String?;
      if (path == null) return _told(said, env);
      if (answer != null) throw StateError('asked twice for $path');
      // no answer throws through, as in [_fetchGroup]
      final (status, body) = await server!(path, null);
      answer = {'path': path, 'status': status, 'answer': base64Encode(body)};
    }
  }

  /// What the core leaves for the app once it has stored [env], or a group.
  Future<void> _told(Map<String, dynamic> said, [InboundEnvelope? env]) async {
    for (final line in said['log'] as List) {
      // ignore: avoid_print
      print(line);
    }
    final changed = {...(said['changed'] as List).cast<String>()};
    if (changed.isNotEmpty) store.notifyChanged(changed);
    if (changed.contains('outbound_ops') || said['turn'] == true) {
      queued?.call();
    }
    for (final effect in said['effects'] as List) {
      switch (effect) {
        case ['new', final String channel]:
          if (!_peerMessageCtrl.isClosed) _peerMessageCtrl.add(channel);
        case ['media', final String channel, final String message]:
          final attachments = (await store.fetchMessage(message))?.attachments;
          if (attachments == null) break;
          peerMessage?.call(channel, pb.ChatPayload.fromBuffer(attachments));
        case ['unnamed', final String user]:
          _resolveUnknownMembers([user]);
        case [
            'typing',
            final String channel,
            final String user,
            final bool on,
            final int at
          ]:
          if (_typingCtrl.isClosed) break;
          _typingCtrl.add(TypingEvent(
              channelId: channel, userId: user, isTyping: on, emittedAtMs: at));
        // ponytail: seen already, so one cut off right here is not done again
        case ['live', final String payload]:
          await liveLocation?.call(
              env!, pb.ChatPayload.fromBuffer(base64Decode(payload)));
        case ['joined', final String user]:
          contactJoined?.call(user);
        case [
            'askOwn',
            final String channel,
            final String peer,
            final int since,
            final int upTo
          ]:
          askOwnMessages?.call(channel, peer, since, upTo);
        case [
            'sendBack',
            final String channel,
            final String peer,
            final int since,
            final int upTo
          ]:
          resendOwnMessages?.call(peer, channel, since, upTo);
      }
    }
  }

  /// [_apply] by the Dart code.
  Future<void> _applyHere(InboundEnvelope env) async {
    if (!_running) return;
    final channelId = env.channelId;
    final opId = env.opId;
    if (channelId.isEmpty || opId.isEmpty) {
      // Malformed envelope — server should never emit this. Drop.
      return;
    }

    final payload = env.payload;
    if (payload.isEmpty) {
      // Reserved for client-defined "ping" semantics per envelope
      // proto's comment on `payload`. Nothing to apply; don't record
      // dedup either (the envelope carries no idempotent intent).
      return;
    }

    // Ephemeral envelopes (typing, future presence) bypass dedup, the
    // op_id_seen table, and projection writes entirely. Decode and emit
    // on the side-channel.
    if (env.ephemeral) {
      await _handleEphemeral(env, payload);
      return;
    }

    if (await store.hasSeenOpId(channelId, opId)) return;
    if (!_running) return;

    if (payload[0] == 0x53) {
      // §10.2 wire distinguisher: server PREPENDS 0x53; strip before
      // proto decode (the proto's natural first byte is the tag for
      // `version`, 0x08 — never 0x53).
      await _handleServerEvent(env, payload.sublist(1));
      return;
    }

    // Trim 4 — a DM is never created and never announced, so there is
    // no ChannelCreated to depend on: the first op that lands on a
    // derived id IS the introduction. Materialize the channel here.
    //
    // The id must derive from us and the sender, which is the same
    // check the server makes from the other side. A frame that fails
    // it is either a bug or someone else's channel, and either way
    // there is nothing local it could belong to.
    final open = this.open;
    List<int> plain = payload;
    var retryOf = '';
    final dm = isDmChannelId(channelId);
    if (dm) {
      final sender = env.senderUserId;
      if (sender.isEmpty || dmChannelId(localUserId, sender) != channelId) {
        // ignore: avoid_print
        print('InboundReceiver: dropping DM frame whose channel_id does not '
            'derive from ($localUserId, $sender): channel=$channelId '
            'op_id=$opId');
        return;
      }
      // Decision 188: group keys ride 1:1 channels. Open first, so a key
      // hand-out (opened to nothing to apply) never makes a chat.
      if (open != null) {
        final opened = await open(env);
        if (!_running) return;
        if (opened == null) {
          if (_lossy(env)) return;
          if (env.flags & kEnvelopeFlagAgain == 0) {
            await _ensureDmChannel(channelId, sender, env);
          }
          await _placeholder(env);
          return;
        }
        if (opened.payload.isEmpty) return;
        (payload: plain, :retryOf) = opened;
      }
    } else if (!await store.channelExists(channelId) &&
        !await _fetchGroup(channelId)) {
      // A group we were added to whose event never reached us, and the
      // server says we cannot see it (or there is no resolver). There is
      // no row to store this in: dropped on purpose, which is handled.
      // ignore: avoid_print
      print('InboundReceiver: dropping frame for unknown group '
          'channel=$channelId op_id=$opId');
      return;
    }

    if (open != null && !dm) {
      final opened = await open(env);
      if (!_running) return;
      if (opened == null) {
        if (_lossy(env)) return;
        await _placeholder(env);
        return;
      }
      if (opened.payload.isEmpty) return;
      (payload: plain, :retryOf) = opened;
    }
    pb.ChatPayload chat;
    String messageId;
    try {
      chat = pb.ChatPayload.fromBuffer(plain);
      // Decision 218: ids travel as 16 bytes; text from here on.
      messageId = chat.messageId.isEmpty ? '' : uuidText(chat.messageId);
      // A reply id that is not one makes the payload malformed.
      if (chat.hasReplyToMessageId()) uuidText(chat.replyToMessageId);
    } catch (e) {
      // ignore: avoid_print
      print(
        'InboundReceiver: malformed ChatPayload '
        'channel=$channelId op_id=$opId: $e',
      );
      return;
    }
    // The re-send of an op this phone could not decrypt takes its place,
    // in the chat too: it applies at the placeholder's server time. A group's
    // receipt had one as well, in the DM it came over.
    if (retryOf.isNotEmpty) {
      final placeholderId = undecryptedMessageId(env.senderUserId, retryOf);
      final placeholder = await store.fetchMessage(placeholderId);
      if (placeholder != null) {
        await store.removeMessage(placeholderId);
        final at = placeholder.serverTimestampMs;
        if (at != null) env = env.at(at);
      }
    }
    if (dm) {
      // A group's receipt comes to its authors over 1:1 (decision 218):
      // it makes no chat here.
      if (chat.groupId.isNotEmpty) {
        await _groupReceipt(env, chat);
        return;
      }
      await _ensureDmChannel(channelId, env.senderUserId, env);
    }

    switch (chat.type) {
      case pb.ChatPayloadType.TYPE_MESSAGE_CREATE:
      case pb.ChatPayloadType.TYPE_MESSAGE_FORWARD:
        await _storeChat(env, chat, channelId, messageId,
            author: env.senderUserId,
            clientTimestampMs: env.clientTimestampMs,
            serverTimestampMs: env.serverTimestampMs);
        if (env.senderUserId != localUserId) {
          peerMessage?.call(channelId, chat);
          if (!_peerMessageCtrl.isClosed) _peerMessageCtrl.add(channelId);
        }
      case pb.ChatPayloadType.TYPE_MESSAGE_UPDATE:
        await store.applyInboundMessageUpdate(
          channelId: channelId,
          opId: opId,
          messageId: messageId,
          senderUserId: env.senderUserId,
          body: chat.hasBody() ? chat.body : null,
          contentType: chat.hasContentType() ? chat.contentType : null,
          attachments: chat.attachments.isEmpty
              ? null
              : Uint8List.fromList(
                  pb.ChatPayload(attachments: chat.attachments)
                      .writeToBuffer(),
                ),
          serverTimestampMs: env.serverTimestampMs,
          nowMs: clock.nowMs(),
        );
      case pb.ChatPayloadType.TYPE_MESSAGE_DELETE:
        await store.applyInboundMessageDelete(
          channelId: channelId,
          opId: opId,
          messageId: messageId,
          senderUserId: env.senderUserId,
          serverTimestampMs: env.serverTimestampMs,
          nowMs: clock.nowMs(),
          // Decision 222: judged by when the sender made it; a re-send
          // stands for the op it re-sends.
          madeAtMs: uuid7Ms(retryOf.isNotEmpty ? retryOf : opId),
        );
      case pb.ChatPayloadType.TYPE_REACTION_ADD:
        await store.applyInboundReactionAdd(
          channelId: channelId,
          opId: opId,
          messageId: messageId,
          senderUserId: env.senderUserId,
          emoji: chat.emoji,
          serverTimestampMs: env.serverTimestampMs,
          nowMs: clock.nowMs(),
        );
      case pb.ChatPayloadType.TYPE_REACTION_REMOVE:
        await store.applyInboundReactionRemove(
          channelId: channelId,
          opId: opId,
          messageId: messageId,
          senderUserId: env.senderUserId,
          emoji: chat.emoji,
          serverTimestampMs: env.serverTimestampMs,
          nowMs: clock.nowMs(),
        );
      case pb.ChatPayloadType.TYPE_EVENT_RSVP:
        if (chat.eventRsvp == pb.EventRsvp.EVENT_RSVP_UNSPECIFIED) {
          await store.markOpIdSeen(channelId, opId, clock.nowMs());
        } else {
          await store.applyInboundRsvp(
            channelId: channelId,
            opId: opId,
            messageId: messageId,
            senderUserId: env.senderUserId,
            going: chat.eventRsvp == pb.EventRsvp.EVENT_RSVP_GOING,
            serverTimestampMs: env.serverTimestampMs,
            nowMs: clock.nowMs(),
          );
        }
      case pb.ChatPayloadType.TYPE_READ_RECEIPT:
        final shown = !dm || (dmReadReceipts?.call() ?? true);
        await _handleReceipt(env, chat,
            shown ? MessageState.read : MessageState.delivered, channelId);
      case pb.ChatPayloadType.TYPE_DELIVERY_RECEIPT:
        await _handleReceipt(env, chat, MessageState.delivered, channelId);
      case pb.ChatPayloadType.TYPE_MESSAGE_RESEND_REQUEST:
      case pb.ChatPayloadType.TYPE_MESSAGE_RESENT:
        await _ownMessages(env, chat, channelId);
      case pb.ChatPayloadType.TYPE_LIVE_LOCATION_UPDATE:
      case pb.ChatPayloadType.TYPE_LIVE_LOCATION_STOP:
      case pb.ChatPayloadType.TYPE_LIVE_LOCATION_CONTROL:
      case pb.ChatPayloadType.TYPE_LIVE_LOCATION_PERMISSION:
        await liveLocation?.call(env, chat);
        await store.markOpIdSeen(channelId, opId, clock.nowMs());
      case pb.ChatPayloadType.TYPE_TYPING:
        // Typing must ride `ephemeral=true`; on the persistent path it
        // would be a stale indicator by the time it applied. Drop it,
        // but record op_id_seen so a re-fanout isn't re-evaluated.
        await store.markOpIdSeen(channelId, opId, clock.nowMs());
      case pb.ChatPayloadType.TYPE_UNSPECIFIED:
      default:
        // Unknown type from a future client version. Per v3-chat-
        // payload.proto's forward-compat note, ignore. No op_id_seen
        // record — a later client upgrade should be allowed to
        // interpret the payload when it eventually understands the
        // type.
        // ignore: avoid_print
        print(
          'InboundReceiver: unknown ChatPayloadType=${chat.type} '
          'channel=$channelId op_id=$opId',
        );
        // Kept staged: the re-fanout opens from there, not the ratchet.
        return;
    }
    await applied?.call(env);
  }

  /// A live-location position or stop (class LOCATION, SILENT, kept only
  /// briefly) that will not open: the next one replaces it, so it gets no
  /// "Waiting for this message" and no re-send. A permission (kept the
  /// full time) still does.
  static bool _lossy(InboundEnvelope env) =>
      (env.flags >> 1) & 15 == FrameClass.location.index &&
      env.flags & kEnvelopeFlagSilent != 0 &&
      env.ttlSec > 0;

  /// A CREATE or FORWARD's message stored as [author]'s, or a returned
  /// copy of our own (§28).
  Future<void> _storeChat(
    InboundEnvelope env,
    pb.ChatPayload chat,
    String channelId,
    String messageId, {
    required String author,
    required int clientTimestampMs,
    required int serverTimestampMs,
  }) =>
      store.applyInboundMessage(
        localUserId: localUserId,
        channelId: channelId,
        opId: env.opId,
        messageId: messageId,
        senderUserId: author,
        // A secure message's body is its title, nothing else
        // (SYNC_PROTOCOL §20.4).
        body: chat.secureBox.isNotEmpty
            ? (secureTitle(chat.secureTitle).isEmpty
                ? null
                : secureTitle(chat.secureTitle))
            : chat.hasBody()
                ? chat.body
                : null,
        contentType: chat.hasContentType() ? chat.contentType : null,
        attachments: chat.attachments.isEmpty
            ? null
            : Uint8List.fromList(
                // Re-encode the repeated Attachments as a sub-message
                // so the stored BLOB round-trips via ChatPayload
                // parsing. Using the ChatPayload itself as the
                // envelope keeps decoding simple at read time.
                pb.ChatPayload(attachments: chat.attachments)
                    .writeToBuffer(),
              ),
        // A forward is shown as one even without its source
        // (SYNC_PROTOCOL §25); a create never is; a returned copy (§28)
        // as it was.
        forwardSource: chat.type ==
                    pb.ChatPayloadType.TYPE_MESSAGE_FORWARD ||
                (chat.type == pb.ChatPayloadType.TYPE_MESSAGE_RESENT &&
                    chat.hasForwardSource())
            ? Uint8List.fromList(chat.forwardSource.writeToBuffer())
            : null,
        replyToMessageId: chat.hasReplyToMessageId()
            ? uuidText(chat.replyToMessageId)
            : null,
        clientTimestampMs: clientTimestampMs,
        serverTimestampMs: serverTimestampMs,
        nowMs: clock.nowMs(),
        timerSec: chat.timerSec == 0 ? null : chat.timerSec,
        secure: chat.secureBox.isEmpty
            ? null
            : Uint8List.fromList(pb.ChatPayload(
                    secureBox: chat.secureBox,
                    secureKey: chat.hasSecureKey() ? chat.secureKey : null)
                .writeToBuffer()),
        linkPreview: _linkPreview(chat),
      );

  /// Decision 188: an op that will never open here shows as "Waiting for
  /// this message" in its place, recorded as handled so the pointer moves
  /// on, and its sender is asked to re-send it.
  Future<void> _placeholder(InboundEnvelope env) async {
    // Another engine (a push wake beside the hourly check) pulled the same
    // op, opened it and stored it since we looked: nothing is missing.
    if (await store.hasSeenOpId(env.channelId, env.opId)) return;
    // ignore: avoid_print
    print('InboundReceiver: cannot decrypt channel=${env.channelId} '
        'op_id=${env.opId}; asking for a re-send');
    if (env.flags & kEnvelopeFlagAgain != 0) {
      await store.markOpIdSeen(env.channelId, env.opId, clock.nowMs());
      await undecryptable?.call(env);
      return;
    }
    await store.applyInboundMessage(
      localUserId: localUserId,
      channelId: env.channelId,
      opId: env.opId,
      messageId: undecryptedMessageId(env.senderUserId, env.opId),
      senderUserId: env.senderUserId,
      body: null,
      contentType: kUndecryptedType,
      attachments: null,
      forwardSource: null,
      replyToMessageId: null,
      clientTimestampMs: env.clientTimestampMs,
      serverTimestampMs: env.serverTimestampMs,
      nowMs: clock.nowMs(),
    );
    await undecryptable?.call(env);
  }

  /// §10.2 dispatcher. Decodes the proto-bytes-without-distinguisher
  /// and routes by `whichBody()`. Channel + membership lifecycle is
  /// applied here; the remaining variants fall through to a log stub
  /// (no `op_id_seen` so later clients can apply on re-fanout).
  Future<void> _handleServerEvent(InboundEnvelope env, List<int> bytes) async {
    pb.ServerEventPayload sep;
    try {
      sep = pb.ServerEventPayload.fromBuffer(bytes);
    } catch (e) {
      // ignore: avoid_print
      print(
        'InboundReceiver: malformed ServerEventPayload '
        'channel=${env.channelId} op_id=${env.opId}: $e',
      );
      return;
    }
    switch (sep.whichBody()) {
      case pb.ServerEventPayload_Body.channelCreated:
        await _handleChannelCreated(env, sep.channelCreated);
      case pb.ServerEventPayload_Body.memberAdded:
        await _handleChannelMemberAdded(env, sep.memberAdded);
      case pb.ServerEventPayload_Body.memberRemoved:
        await _handleChannelMemberRemoved(env, sep.memberRemoved);
      case pb.ServerEventPayload_Body.messageStateChanged:
        await _handleMessageStateChanged(env, sep.messageStateChanged);
      case pb.ServerEventPayload_Body.profileEdited:
        await _handleProfileEdited(env, sep.profileEdited);
      case pb.ServerEventPayload_Body.usernameChanged:
        await _handleUsernameChanged(env, sep.usernameChanged);
      case pb.ServerEventPayload_Body.channelEdited:
        await _handleChannelEdited(env, sep.channelEdited);
      case pb.ServerEventPayload_Body.channelDeleted:
        await _handleChannelDeleted(env, sep.channelDeleted);
      case pb.ServerEventPayload_Body.inviteSent:
        await _handleInviteSent(env, sep.inviteSent);
      case pb.ServerEventPayload_Body.inviteAnswered:
        await _handleInviteAnswered(env, sep.inviteAnswered);
      case pb.ServerEventPayload_Body.contactJoined:
        // Decision 285: every miss is forgotten, so the next lookup asks
        // for all of them: at once in the app, at its next start after a
        // push wake.
        await store.clearLookupMisses();
        await store.markOpIdSeen(env.channelId, env.opId, clock.nowMs());
        contactJoined?.call(sep.contactJoined.userId);
      case pb.ServerEventPayload_Body.typing:
        // Typing should never arrive on the persistent path — it's
        // routed via the ephemeral flag. If we see it here a peer/server
        // didn't set the flag; treat as no-op rather than persisting.
      // Presence is ephemeral too (SYNC_PROTOCOL §22); ChatService reads it.
      case pb.ServerEventPayload_Body.presence:
      case pb.ServerEventPayload_Body.notSet:
        _logServerEventFallback(env, sep);
    }
  }

  /// Decode and re-emit an ephemeral payload. Peers send
  /// `ChatPayload{TYPE_TYPING}` (decision 56); a 0x53-prefixed
  /// server-authored `ServerEventPayload{Typing}` is still accepted in
  /// case the gateway ever emits one. Anything else is a no-op
  /// (forward-compat for future presence / reaction bursts).
  Future<void> _handleEphemeral(InboundEnvelope env, List<int> payload) async {
    final bool? isTyping;
    try {
      if (payload[0] == 0x53) {
        final sep = pb.ServerEventPayload.fromBuffer(payload.sublist(1));
        isTyping = sep.whichBody() == pb.ServerEventPayload_Body.typing
            ? sep.typing.isTyping
            : null;
      } else {
        // Lossy: one that will not open is dropped like a malformed one.
        final open = this.open;
        final plain = open == null ? payload : (await open(env))?.payload;
        if (plain == null || plain.isEmpty) return;
        final chat = pb.ChatPayload.fromBuffer(plain);
        isTyping = chat.type == pb.ChatPayloadType.TYPE_TYPING
            ? chat.isTyping
            : null;
      }
    } catch (_) {
      return;
    }
    if (isTyping == null) return;
    if (_typingCtrl.isClosed) return;
    _typingCtrl.add(TypingEvent(
      channelId: env.channelId,
      userId: env.senderUserId,
      isTyping: isTyping,
      emittedAtMs: env.clientTimestampMs,
    ));
  }

  /// §6a read / delivery receipt (decision 56). The sender's up-to
  /// marker is a server timestamp (`marker_server_timestamp_ms`, the
  /// stamp of its newest peer message): every message the LOCAL user
  /// authored in this channel stamped at or before it flips to [state]
  /// (`read` or `delivered`; [ChatStore.applyMessageStateChange] never
  /// moves a row backwards). A timestamp, not a lookup of
  /// `message_id`, so it works when we don't hold that message — a
  /// third member's in a group, or one still in transit. The
  /// authorship filter is the §6a.3 gate — a receipt never touches a
  /// third party's rows, and our own echo (sender == us) is ignored.
  /// Our un-ACKed rows have no stamp yet and are never matched.
  ///
  /// Decision 202: the marker is kept per member, and a message flips
  /// only once every current member who was in when it was stamped is
  /// past it, as WhatsApp does in groups. A DM's one peer is its own
  /// "every member". ponytail: a member leaving doesn't re-check; the
  /// next receipt does.
  ///
  /// [channelId] is the channel acknowledged: the envelope's own, or the
  /// group a receipt over 1:1 names ([_groupReceipt]).
  Future<void> _handleReceipt(
    InboundEnvelope env,
    pb.ChatPayload chat,
    MessageState state,
    String channelId,
  ) async {
    final marker = chat.markerServerTimestampMs.toInt();
    if (env.senderUserId != localUserId && marker > 0) {
      final read = state == MessageState.read;
      // A read is also a delivery.
      await store.db.rawUpdate(
        'UPDATE channel_members '
        'SET delivered_up_to = MAX(COALESCE(delivered_up_to, 0), ?)'
        '${read ? ', read_up_to = MAX(COALESCE(read_up_to, 0), ?)' : ''} '
        'WHERE channel_id = ? AND user_id = ?',
        [marker, if (read) marker, channelId, env.senderUserId],
      );
      // Message info (SYNC_PROTOCOL §25.2): when each member got there.
      await store.recordReceipt(
        channelId: channelId,
        userId: env.senderUserId,
        read: read,
        upTo: marker,
        atMs: env.serverTimestampMs,
      );
      final upTo = read ? 'read_up_to' : 'delivered_up_to';
      final rows = await store.db.rawQuery(
        '''
        SELECT message_id FROM messages m
        WHERE channel_id = ? AND author_user_id = ?
          AND server_timestamp_ms <= ?
          AND NOT EXISTS (
            SELECT 1 FROM channel_members cm
            WHERE cm.channel_id = m.channel_id AND cm.user_id != ?
              AND cm.removed_at IS NULL
              AND cm.joined_at <= m.server_timestamp_ms
              AND COALESCE(cm.$upTo, 0) < m.server_timestamp_ms)
        ''',
        [channelId, localUserId, marker, localUserId],
      );
      for (final row in rows) {
        await store.applyMessageStateChange(
          messageId: row['message_id'] as String,
          newState: state,
          changedAtMs: env.serverTimestampMs,
        );
      }
      await _checkOwnLoss(channelId, env.senderUserId, marker);
    }
    await store.markOpIdSeen(env.channelId, env.opId, clock.nowMs());
  }

  /// Decision 218: a member's receipt for a group reaches only the
  /// members whose messages it acknowledges, each over their 1:1 channel,
  /// naming the group in `group_id`. Applied to that group as if it had
  /// come there; the per-member markers keep decision 202's ticks. The
  /// sender's membership needs no check: the marker update only matches
  /// its own row, and the flip only our own messages.
  Future<void> _groupReceipt(InboundEnvelope env, pb.ChatPayload chat) async {
    final own = chat.type == pb.ChatPayloadType.TYPE_MESSAGE_RESEND_REQUEST ||
        chat.type == pb.ChatPayloadType.TYPE_MESSAGE_RESENT;
    final state = switch (chat.type) {
      pb.ChatPayloadType.TYPE_READ_RECEIPT => MessageState.read,
      pb.ChatPayloadType.TYPE_DELIVERY_RECEIPT => MessageState.delivered,
      _ => null,
    };
    if (state == null && !own) return;
    final String group;
    try {
      group = uuidText(chat.groupId);
    } on FormatException {
      return;
    }
    if (own) {
      if (await store.channelExists(group)) {
        await _ownMessages(env, chat, group);
      }
    } else {
      await _handleReceipt(env, chat, state!, group);
    }
    // No chat with its sender to remember it by ([ChatStore.hasSeenOpId]): a
    // second delivery would not open, and made one that waits for a message.
    if (!await store.channelExists(env.channelId)) {
      await store.markOpIdSeen(group, env.opId, clock.nowMs());
    }
    await applied?.call(env);
  }

  /// §28, decision 305: a receipt from [peer] covers [marker], and this
  /// phone holds no message stamped then, though it holds older ones of
  /// its own: a power cut took its newest writes. Ask [peer] for its
  /// copies of ours after the newest we still have (or after one we
  /// deleted here, which must stay gone). No messages of ours at all (a
  /// new phone, a cleared chat): nothing to recover.
  Future<void> _checkOwnLoss(String channelId, String peer, int marker) async {
    final ask = askOwnMessages;
    if (ask == null) return;
    final c = await store.lossCheck(channelId, localUserId, marker);
    final newest = c.newestOwn;
    if (c.held || newest == null) return;
    final since = max(newest, c.cut);
    if (since >= marker) return;
    final key = '$channelId|$peer';
    if (_asked[key]?.upTo == marker) return;
    _asked[key] = (since: since, upTo: marker);
    ask(channelId, peer, since, marker);
  }

  /// §28: [env]'s sender asks for its own messages back (we answer
  /// through [resendOwnMessages]), or answers our ask with one of ours,
  /// kept only if we asked it for that range and its id carries our user
  /// id.
  Future<void> _ownMessages(
      InboundEnvelope env, pb.ChatPayload chat, String channelId) async {
    final at = chat.markerServerTimestampMs.toInt();
    if (env.senderUserId == localUserId || at <= 0) {
      // nothing to do
    } else if (chat.type == pb.ChatPayloadType.TYPE_MESSAGE_RESEND_REQUEST) {
      resendOwnMessages?.call(env.senderUserId, channelId,
          chat.sinceServerTimestampMs.toInt(), at);
    } else {
      final asked = _asked['$channelId|${env.senderUserId}'];
      final id = chat.messageId.length == 16 ? uuidText(chat.messageId) : '';
      if (asked != null &&
          at > asked.since &&
          at <= asked.upTo &&
          Uuid7Gen.userOf(id) == Uuid7Gen.parseUserIdHex(localUserId)) {
        await _storeChat(env, chat, channelId, id,
            author: localUserId,
            clientTimestampMs: uuid7Ms(id) ?? at,
            serverTimestampMs: at);
        // The sender held it: it got there.
        await store.applyMessageStateChange(
            messageId: id,
            newState: MessageState.delivered,
            changedAtMs: env.serverTimestampMs);
      }
    }
    // Under the op's own channel, the 1:1 a group's rides too.
    await store.markOpIdSeen(env.channelId, env.opId, clock.nowMs());
  }

  /// §10.2 MessageStateChanged. Flip the local row's `message_state`
  /// (sent → delivered → read). [ChatStore.applyMessageStateChange]
  /// drops stale events on its own; we still record `op_id_seen` here
  /// so the server-side dedup invariant holds.
  Future<void> _handleMessageStateChanged(
    InboundEnvelope env,
    pb.MessageStateChanged body,
  ) async {
    final mapped = _messageStateFromWire(body.newState);
    bool applied = false;
    if (mapped != null) {
      applied = await store.applyMessageStateChange(
        messageId: body.messageId,
        newState: mapped,
        changedAtMs: body.changedAtMs.toInt(),
      );
    }
    // ignore: avoid_print
    print('InboundReceiver: MessageStateChanged '
        'channel=${env.channelId} message=${body.messageId} '
        'newState=${body.newState.name} mapped=$mapped applied=$applied');
    await store.markOpIdSeen(env.channelId, env.opId, clock.nowMs());
  }

  /// §10.2 ProfileEdited. Sparse update — each proto3-`optional` field
  /// is forwarded as a present/absent record so the store can
  /// distinguish "not in this edit" (absent) from "user cleared this
  /// field" (present-empty). The sender's user_id can be anyone in a
  /// channel we share, so the contact row may not exist yet — the
  /// store creates it lazily.
  Future<void> _handleProfileEdited(
    InboundEnvelope env,
    pb.ProfileEdited body,
  ) async {
    final userId = body.userId;
    if (userId.isEmpty) return;
    await store.applyProfileEdit(
      userId: userId,
      displayName: body.hasDisplayName()
          ? (value: body.displayName.isEmpty ? null : body.displayName)
          : null,
      avatarUrl: body.hasAvatarUrl()
          ? (value: body.avatarUrl.isEmpty ? null : body.avatarUrl)
          : null,
      statusText: body.hasStatusText()
          ? (value: body.statusText.isEmpty ? null : body.statusText)
          : null,
      nowMs: clock.nowMs(),
    );
    await store.markOpIdSeen(env.channelId, env.opId, clock.nowMs());
  }

  /// §10.2 UsernameChanged. Empty `new_username` means the user
  /// cleared their handle — store layer treats it as NULL.
  Future<void> _handleUsernameChanged(
    InboundEnvelope env,
    pb.UsernameChanged body,
  ) async {
    final userId = body.userId;
    if (userId.isEmpty) return;
    await store.applyUsernameChange(
      userId: userId,
      newUsername: body.newUsername,
      nowMs: clock.nowMs(),
    );
    await store.markOpIdSeen(env.channelId, env.opId, clock.nowMs());
  }

  /// §10.2 ChannelEdited. Sparse update — each proto3-`optional` field
  /// is forwarded as a present/absent record so the store can
  /// distinguish "not in this edit" from "user cleared this field".
  /// Out-of-order delivery (channel not yet local) is a no-op in the
  /// store; op_id_seen is still recorded so the dedup invariant holds.
  Future<void> _handleChannelEdited(
    InboundEnvelope env,
    pb.ChannelEdited body,
  ) async {
    final channelId = body.channelId;
    if (channelId.isEmpty) return;
    if (await store.channelExists(channelId)) {
      final at = _eventAt(env);
      if (body.hasName()) {
        await _groupEvent(env, GroupEvent(GroupEventKind.renamed,
            text: body.name), at: at);
      }
      if (body.hasAvatarUrl()) {
        await _groupEvent(env, GroupEvent(GroupEventKind.photo,
            text: body.avatarUrl), at: at, suffix: '-photo');
      }
    }
    await store.applyChannelEdit(
      channelId: channelId,
      name: body.hasName()
          ? (value: body.name.isEmpty ? null : body.name)
          : null,
      avatarUrl: body.hasAvatarUrl()
          ? (value: body.avatarUrl.isEmpty ? null : body.avatarUrl)
          : null,
      editedAtMs: body.editedAtMs.toInt(),
    );
    await store.markOpIdSeen(env.channelId, env.opId, clock.nowMs());
  }

  /// §10.2 ChannelDeleted. Tombstones the channel locally so the chat
  /// list drops it; membership rows stay so a re-create doesn't lose
  /// history.
  Future<void> _handleChannelDeleted(
    InboundEnvelope env,
    pb.ChannelDeleted body,
  ) async {
    final channelId = body.channelId;
    if (channelId.isEmpty) return;
    await store.applyChannelDelete(
      channelId: channelId,
      deletedAtMs: body.deletedAtMs.toInt(),
    );
    // its invitees hear of it too (decision 221)
    await store.removeInvites(channelId);
    await store.markOpIdSeen(env.channelId, env.opId, clock.nowMs());
  }

  /// SYNC_PROTOCOL §23 InviteSent (decisions 219, 221). A 1:1 invite
  /// comes addressed like a DM, so its channel is the pair's. To us, it
  /// is an incoming invite, announced on [peerMessagesStored] so it
  /// notifies like a message; into a group of ours, its member list
  /// shows them as invited.
  Future<void> _handleInviteSent(
    InboundEnvelope env,
    pb.InviteSent body,
  ) async {
    final group = body.channelId;
    final from = env.senderUserId;
    final at = body.atMs.toInt();
    InviteRow row(String channelId, String to, {String? name}) => InviteRow(
        channelId: channelId,
        toUser: to,
        fromUser: from,
        name: name,
        createdAt: at);
    if (group.isEmpty || body.users.contains(localUserId)) {
      final channelId = group.isEmpty ? env.channelId : group;
      await store.putInvite(row(channelId, localUserId,
          name: body.name.isEmpty ? null : body.name));
      _resolveUnknownMembers([from]);
      if (!_peerMessageCtrl.isClosed) _peerMessageCtrl.add(channelId);
    } else if (await store.channelExists(group)) {
      for (final user in body.users) {
        await store.putInvite(row(group, user));
      }
      await _groupEvent(
          env, GroupEvent(GroupEventKind.invited, users: body.users),
          at: _eventAt(env));
      _resolveUnknownMembers(body.users);
    }
    await store.markOpIdSeen(env.channelId, env.opId, clock.nowMs());
  }

  /// SYNC_PROTOCOL §23 InviteAnswered: an invite is no longer pending. A
  /// 1:1 one accepted connects us with its actor, and the chat says so.
  Future<void> _handleInviteAnswered(
    InboundEnvelope env,
    pb.InviteAnswered body,
  ) async {
    if (body.channelId.isNotEmpty) {
      await store.removeInvites(body.channelId, toUser: body.user);
    } else {
      await store.removeInvites(env.channelId);
      if (body.answer == pb.InviteAnswer.INVITE_ACCEPTED) {
        await store.setConnection(env.senderUserId, connected: true);
        await _ensureDmChannel(env.channelId, env.senderUserId, env);
        await _groupEvent(env, const GroupEvent(GroupEventKind.accepted),
            at: _eventAt(env));
      }
    }
    await store.markOpIdSeen(env.channelId, env.opId, clock.nowMs());
  }

  static MessageState? _messageStateFromWire(pb.MessageStateValue v) {
    switch (v) {
      case pb.MessageStateValue.MESSAGE_STATE_DELIVERED:
        return MessageState.delivered;
      case pb.MessageStateValue.MESSAGE_STATE_READ:
        return MessageState.read;
      case pb.MessageStateValue.MESSAGE_STATE_REJECTED:
        return MessageState.rejected;
      default:
        return null;
    }
  }

  /// Trim 4 — local materialization of a derived DM the peer spoke on
  /// first. `channels.name` stays null on purpose: the chat-list title
  /// resolves the peer live through `contacts` (AUTH_CONTRACT §2.4),
  /// and the decision-79 backfill fills that row in.
  Future<void> _ensureDmChannel(
    String channelId,
    String senderUserId,
    InboundEnvelope env,
  ) async {
    if (await store.channelExists(channelId)) return;
    final createdAt = env.serverTimestampMs != 0
        ? env.serverTimestampMs
        : clock.nowMs();
    await store.insertChannel(
      channelId: channelId,
      kind: 'one_to_one',
      ownerUserId: localUserId,
      createdAt: createdAt,
    );
    for (final userId in [localUserId, senderUserId]) {
      await store.insertChannelMember(
        channelId: channelId,
        userId: userId,
        role: userId == localUserId ? 'owner' : 'member',
        joinedAt: createdAt,
      );
    }
    _resolveUnknownMembers([senderUserId]);
  }

  /// §10.2 ChannelCreated. Materialize the channel + member roster on
  /// every recipient (creator included per the e0e6bfe contract).
  Future<void> _handleChannelCreated(
    InboundEnvelope env,
    pb.ChannelCreated body,
  ) async {
    final nowMs = clock.nowMs();
    final existing = await store.db.query(
      'channels',
      columns: const ['channel_id'],
      where: 'channel_id = ?',
      whereArgs: [body.channelId],
      limit: 1,
    );
    if (existing.isEmpty) {
      final createdAt = body.createdAtMs.toInt();
      await store.insertChannel(
        channelId: body.channelId,
        kind: body.kind,
        ownerUserId: body.creator,
        createdAt: createdAt,
        name: body.name.isEmpty ? null : body.name,
      );
      for (final userId in body.members) {
        await store.insertChannelMember(
          channelId: body.channelId,
          userId: userId,
          role: userId == body.creator ? 'owner' : 'member',
          joinedAt: createdAt,
        );
      }
      // WhatsApp's pair: 'Asha created group "Trip"', 'Asha added you'.
      final at = _eventAt(env);
      await _groupEvent(env, GroupEvent(GroupEventKind.created,
          text: body.name), at: at);
      await _groupEvent(env, GroupEvent(GroupEventKind.added,
          users: [localUserId]), at: at, suffix: '-1');
    }
    // §7.2 — record op_id_seen even on the creator-echo skip path so a
    // re-fanout doesn't re-evaluate.
    await store.markOpIdSeen(env.channelId, env.opId, nowMs);
    _resolveUnknownMembers(body.members);
  }

  /// §10.2 ChannelMemberAdded. Out-of-order delivery (channel not yet
  /// local) is dropped silently but op_id_seen is still recorded — the
  /// dedup table is the source of truth for "have I processed this op."
  ///
  /// Decision 80: the same event carries role changes and owner
  /// succession as a RE-announce of an existing member, so the write is
  /// an upsert. An empty `role` leaves an existing member's role alone
  /// (and lands a new row as `member`); `owner` also moves
  /// `channels.owner_user_id`.
  Future<void> _handleChannelMemberAdded(
    InboundEnvelope env,
    pb.ChannelMemberAdded body,
  ) async {
    final nowMs = clock.nowMs();
    // an accepted invite (decision 221)
    for (final userId in body.members) {
      await store.removeInvites(body.channelId, toUser: userId);
    }
    final existing = await store.db.query(
      'channels',
      columns: const ['channel_id'],
      where: 'channel_id = ?',
      whereArgs: [body.channelId],
      limit: 1,
    );
    if (existing.isNotEmpty) {
      // The same event re-announces a role (decision 80): only members
      // who weren't in the group get an "added" line.
      final before = {
        for (final m in await store.fetchChannelMembers(body.channelId))
          m.userId,
      };
      final addedAt = body.addedAtMs.toInt();
      for (final userId in body.members) {
        await store.upsertChannelMember(
          channelId: body.channelId,
          userId: userId,
          role: body.role,
          joinedAt: addedAt,
        );
      }
      final added = body.members.where((u) => !before.contains(u)).toList();
      if (added.contains(localUserId)) {
        // Back in a group we were removed from: show it again.
        await store.db.update('channels', {'tombstoned': 0},
            where: 'channel_id = ?', whereArgs: [body.channelId]);
      }
      if (added.isNotEmpty) {
        await _groupEvent(env, GroupEvent(GroupEventKind.added, users: added),
            at: _eventAt(env));
      }
    } else if (body.members.contains(localUserId) &&
        await _fetchGroup(body.channelId)) {
      await _groupEvent(
          env, GroupEvent(GroupEventKind.added, users: body.members),
          at: _eventAt(env));
    }
    await store.markOpIdSeen(env.channelId, env.opId, nowMs);
    _resolveUnknownMembers(body.members);
  }

  /// §10.2 ChannelMemberRemoved. Soft-deletes the row; if the local user
  /// was the one removed, the chat stays with its history, read only.
  Future<void> _handleChannelMemberRemoved(
    InboundEnvelope env,
    pb.ChannelMemberRemoved body,
  ) async {
    final nowMs = clock.nowMs();
    final existing = await store.db.query(
      'channels',
      columns: const ['channel_id'],
      where: 'channel_id = ?',
      whereArgs: [body.channelId],
      limit: 1,
    );
    if (existing.isNotEmpty) {
      await store.removeChannelMember(
        channelId: body.channelId,
        userId: body.member,
        removedAtMs: body.removedAtMs.toInt(),
      );
      // Removed by someone else, we keep the chat and its history, read
      // only (WhatsApp). Our own leave never gets here: the fanout skips
      // the device that left, which wrote its own "You left".
      await _groupEvent(
          env,
          GroupEvent(
            env.senderUserId == body.member
                ? GroupEventKind.left
                : GroupEventKind.removed,
            users: [body.member],
          ),
          at: _eventAt(env));
    }
    await store.markOpIdSeen(env.channelId, env.opId, nowMs);
  }

  int _eventAt(InboundEnvelope env) => env.serverTimestampMs != 0
      ? env.serverTimestampMs
      : clock.nowMs();

  /// One [GroupEvent] line per server event (or two, told apart by
  /// [suffix]), keyed on the envelope so a re-fanout writes nothing.
  Future<void> _groupEvent(
    InboundEnvelope env,
    GroupEvent event, {
    required int at,
    String suffix = '',
  }) =>
      store.insertGroupEvent(
        channelId: env.channelId,
        messageId: 'ge-${env.opId}$suffix',
        actorUserId: env.senderUserId,
        event: event,
        atMs: at,
      );

  /// [resolveGroup] then [_materializeGroup]; false when the group is
  /// gone or not ours (the resolver says null), or there is no
  /// resolver. A resolver that throws (offline, 5xx) throws through:
  /// the frame is not stored, so it is not handled, the pointer stays
  /// before it and the next pull brings it back (§10.6).
  Future<bool> _fetchGroup(String channelId) async {
    final resolve = resolveGroup;
    if (resolve == null) return false;
    final roster = await resolve(channelId);
    if (roster == null) return false;
    await _materializeGroup(channelId, roster);
    return true;
  }

  Future<void> _materializeGroup(String channelId, GroupRoster roster) async {
    if (await store.channelExists(channelId)) {
      await _rejoin(channelId, roster);
      return;
    }
    final owner = roster.roles.entries
            .where((e) => e.value == 'owner')
            .map((e) => e.key)
            .firstOrNull ??
        '';
    await store.insertChannel(
      channelId: channelId,
      kind: 'group',
      ownerUserId: owner,
      createdAt: roster.createdAt,
      name: roster.name,
      avatarUrl: roster.avatarUrl,
    );
    for (final MapEntry(key: userId, value: role) in roster.roles.entries) {
      await store.insertChannelMember(
        channelId: channelId,
        userId: userId,
        role: role,
        joinedAt: roster.createdAt,
      );
    }
    _resolveUnknownMembers(roster.roles.keys);
  }

  /// A group we left or were removed from, whose chat we kept, that the
  /// server lists us in again (an invite we accepted; our own accept
  /// brings no ChannelMemberAdded here, the actor's device is skipped):
  /// its roster, name and photo are the server's now. A group we are
  /// still in is left alone.
  Future<void> _rejoin(String channelId, GroupRoster roster) async {
    if (!roster.roles.containsKey(localUserId)) return;
    final members = await store.fetchChannelMembers(channelId);
    if (members.any((m) => m.userId == localUserId)) return;
    // Our own leave not sent yet: the listing predates it.
    final leaving = await store.db.query('outbound_ops',
        columns: const ['op_id'],
        where: "target_channel_id = ? AND kind = ? AND rest_path LIKE ? "
            "AND status IN ('pending', 'in_flight', 'retrying')",
        whereArgs: [channelId, OpKind.removeMember, '%/members/$localUserId'],
        limit: 1);
    if (leaving.isNotEmpty) return;
    final now = clock.nowMs();
    for (final m in members) {
      if (roster.roles.containsKey(m.userId)) continue;
      await store.removeChannelMember(
          channelId: channelId, userId: m.userId, removedAtMs: now);
    }
    for (final MapEntry(key: userId, value: role) in roster.roles.entries) {
      await store.upsertChannelMember(
          channelId: channelId, userId: userId, role: role, joinedAt: now);
    }
    await store.applyChannelEdit(
      channelId: channelId,
      name: (value: roster.name),
      avatarUrl: (value: roster.avatarUrl),
      editedAtMs: now,
    );
    await store.db.update('channels', {'tombstoned': 0},
        where: 'channel_id = ?', whereArgs: [channelId]);
    _resolveUnknownMembers(roster.roles.keys);
  }

  /// Decision 79: schedule a best-effort [resolveProfile] fetch for every
  /// member we don't already have a usable contact row for, so a DM
  /// opened by a stranger stops rendering as "Unknown" (AUTH_CONTRACT
  /// §2.4 resolver just needs `username` in the `contacts` table).
  /// Fire-and-forget — never awaited by callers, so a slow or failing
  /// fetch can't stall the channel/membership projection.
  void _resolveUnknownMembers(Iterable<String> memberIds) {
    final resolve = resolveProfile;
    if (resolve == null) return;
    for (final userId in memberIds) {
      if (userId == localUserId) continue;
      // Atomic check-and-claim: `Set.add` is synchronous, so two events
      // for the same user_id in a row can't both slip past this guard.
      if (!_profileFetchInFlight.add(userId)) continue;
      unawaited(_fetchAndApplyProfile(userId, resolve));
    }
  }

  Future<void> _fetchAndApplyProfile(
    String userId,
    Future<ContactProfile?> Function(String) resolve,
  ) async {
    try {
      final rows = await store.db.query(
        'contacts',
        columns: const ['username'],
        where: 'user_id = ?',
        whereArgs: [userId],
        limit: 1,
      );
      if (rows.isNotEmpty &&
          (rows.single['username'] as String?)?.isNotEmpty == true) {
        return; // already resolvable via @username.
      }
      final profile = await resolve(userId);
      if (profile == null) return;
      // applyProfileEdit/applyUsernameChange only ever touch the
      // columns they're given — phone_hash and contact_book_name (set
      // locally, never by the server) are left untouched either way.
      await store.applyProfileEdit(
        userId: userId,
        displayName: (value: profile.displayName),
        avatarUrl: (value: profile.avatarUrl),
        nowMs: clock.nowMs(),
      );
      if (profile.username != null && profile.username!.isNotEmpty) {
        await store.applyUsernameChange(
          userId: userId,
          newUsername: profile.username!,
          nowMs: clock.nowMs(),
        );
      }
    } catch (e) {
      // Best-effort — the next ChannelCreated/ChannelMemberAdded that
      // mentions this user_id will retry (the in-flight guard has
      // already been released via `finally` below).
      // ignore: avoid_print
      print('InboundReceiver: profile fetch failed for user=$userId: $e');
    } finally {
      _profileFetchInFlight.remove(userId);
    }
  }

  /// Fallback log for ServerEventPayload variants we don't yet apply.
  /// op_id_seen is deliberately NOT recorded — see class docstring.
  void _logServerEventFallback(
    InboundEnvelope env,
    pb.ServerEventPayload sep,
  ) {
    // ignore: avoid_print
    print(
      'InboundReceiver: deferred ServerEventPayload variant=${sep.whichBody()} '
      'channel=${env.channelId} op_id=${env.opId} '
      '(op_id_seen NOT recorded; later release will apply)',
    );
  }
}

/// SYNC_PROTOCOL §27: a received link preview as stored, or null when it
/// has none or is over the limits (dropped whole; the text still shows).
Uint8List? _linkPreview(pb.ChatPayload chat) {
  if (!chat.hasLinkPreview()) return null;
  final p = chat.linkPreview;
  if (p.imageJpeg.length > 64 * 1024 ||
      p.url.length > 2048 ||
      p.title.length > 1024 ||
      p.description.length > 2048 ||
      p.siteName.length > 256) {
    return null;
  }
  return p.writeToBuffer();
}
