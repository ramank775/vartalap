import 'dart:convert';
import 'dart:typed_data';

import 'package:sqflite_common_ffi/sqflite_ffi.dart' show Transaction;
import 'package:vartalap_crypto/vartalap_crypto.dart';
import 'package:vartalap_proto/vartalap_proto.dart' as pb;
import 'package:vartalap_store/vartalap_store.dart';
import 'package:vartalap_sync/vartalap_sync.dart';
import 'package:vartalap_transport/vartalap_transport.dart';

/// A re-send request (decision 188): kind 5 after the 0x45 marker and
/// version, then the op's id (16 bytes) and, for a group's op, the group's
/// (16 more); a DM's op is on the DM the request rides (decision 218:
/// binary, was JSON). Not encrypted: it carries only ids, and the session
/// it would ride may be the broken one.
const int _kindResendRequest = 5;

/// The app's half of decision 188: which ops seal how, who a group's key
/// goes to, how a key hand-out reaches the wire, and the "Waiting for this
/// message" re-send. AppServices and the golden-path harness share it.
class MessageCrypto {
  final E2eeCrypto crypto;
  final ChatStore store;
  final Transport ws;
  final String selfUserId;
  final Uuid7Gen _opIds;
  final Clock clock;

  MessageCrypto({
    required this.crypto,
    required this.store,
    required this.ws,
    required this.selfUserId,
    this.clock = Clock.system,
  }) : _opIds = Uuid7Gen(userIdBits: Uuid7Gen.parseUserIdHex(selfUserId)) {
    crypto.identityChanges.listen(_noteSecurityCode);
  }

  /// Decision 184, WhatsApp style: a contact's new key is accepted and
  /// every chat with them says so.
  Future<void> _noteSecurityCode(String userId) async {
    final now = clock.nowMs();
    for (final chat in await store.fetchMemberChannels(userId: userId)) {
      await store.insertGroupEvent(
        channelId: chat.channelId,
        // message ids are unique across chats: one shared id would land
        // in the first chat only
        messageId: 'sc-$userId-${chat.channelId}-$now',
        actorUserId: userId,
        event: GroupEvent(GroupEventKind.securityCode, users: [userId]),
        atMs: now,
      );
    }
  }

  /// Wakes the scheduler for an op this queued (a re-send or its request).
  void Function()? tick;

  String _newOpId() => _opIds.next(nowMs: clock.nowMs());

  static bool _isResendRequest(List<int> p) =>
      p.length > 3 &&
      p[0] == kSealedMarker &&
      p[1] == kSealedVersion &&
      p[2] == _kindResendRequest;

  static bool _isPosition(List<int> p) {
    try {
      return pb.ChatPayload.fromBuffer(p).type ==
          pb.ChatPayloadType.TYPE_LIVE_LOCATION_UPDATE;
    } catch (_) {
      return false;
    }
  }

  /// [SyncScheduler.seal]: a DM op for its peer, a group op for every
  /// member, the sealed bytes kept on the op's row. A re-send names the op
  /// it replaces inside the authenticated header.
  Future<List<int>> seal(OutboundOpRow op, String? peer) async {
    if (_isResendRequest(op.payload)) return op.payload;
    final payload = Uint8List.fromList(op.payload);
    final retryOf = op.retryOf ?? '';
    final ttlSec = ttlSecOf(op);
    Future<void> persist(Transaction txn, Uint8List sealed) async {
      await ChatStore.storeSealedPayload(txn, op.opId, sealed);
      // A live-location position is stale long before anyone could ask
      // for it (§21): not kept, so a request for one goes unanswered.
      if (!_isPosition(payload)) {
        await crypto.rememberSent(txn, op.opId, {
          // of one that is sent again, only what it is for
          if (op.retryOf case final first?) 'of': first else ...{
            'ch': op.resourceId,
            'kind': op.kind,
            'peer': peer,
            'payload': base64.encode(payload),
          },
          // Nor re-sent, nor kept, past its ttl_sec (a timed message,
          // decision 222; a live-location op).
          if (ttlSec > 0) 'ttl': ttlSec,
        });
      }
    }
    final sealed = peer != null
        ? await crypto.sealDm(
            opId: op.opId,
            channelId: op.resourceId,
            peer: peer,
            payload: payload,
            ttlSec: ttlSec,
            retryOf: retryOf,
            persist: persist)
        : await _sealGroup(op.opId, op.resourceId, payload,
            ttlSec: ttlSec, retryOf: retryOf, persist: persist);
    return sealed!;
  }

  /// The Rust core, once it has the account open.
  AskCore? core;

  /// The number to compare with [peer] (decision 184); null before a message
  /// went between the two phones.
  Future<String?> safetyNumber(String peer) async {
    try {
      if (core case final core?) {
        return (await core({'safetyNumber': peer}))['number'] as String?;
      }
    } catch (e) {
      print('MessageCrypto: the core has no safety number: $e');
    }
    return crypto.safetyNumber(peer);
  }

  /// A typing indicator: sealed only over what is already set up (a
  /// session, a handed-out group key), else null and not sent.
  Future<Uint8List?> sealTyping({
    required String opId,
    required String channelId,
    required String? peer,
    required Uint8List payload,
  }) async {
    if (core case final core?) {
      final said = await core({
        'typing': {
          'op': opId,
          'channel': channelId,
          'payload': base64Encode(payload),
        }
      });
      final sealed = said['sealed'] as String?;
      return sealed == null ? null : base64Decode(sealed);
    }
    return peer != null
        ? crypto.sealDm(
            opId: opId,
            channelId: channelId,
            peer: peer,
            payload: payload,
            ephemeral: true,
            onlyIfSession: true)
        : _sealGroup(opId, channelId, payload,
            ephemeral: true, onlyIfDistributed: true);
  }

  Future<Set<String>> _members(String channelId) async => {
        for (final m in await store.fetchChannelMembers(channelId))
          if (m.userId != selfUserId) m.userId
      };

  Future<Uint8List?> _sealGroup(String opId, String channelId, Uint8List payload,
      {bool ephemeral = false,
      int ttlSec = 0,
      bool onlyIfDistributed = false,
      String retryOf = '',
      Future<void> Function(Transaction txn, Uint8List sealed)? persist}) async {
    final members = await _members(channelId);
    return crypto.sealGroup(
      opId: opId,
      channelId: channelId,
      members: members,
      payload: payload,
      dmChannel: (member) => dmChannelId(selfUserId, member),
      newOpId: _newOpId,
      sendKey: _sendKey,
      ephemeral: ephemeral,
      ttlSec: ttlSec,
      onlyIfDistributed: onlyIfDistributed,
      retryOf: retryOf,
      persist: persist,
    );
  }

  /// A group key goes out on the member's 1:1 channel, ahead of the group
  /// op on the same socket. Not queued: if it is lost, the member's phone
  /// asks again when a message will not open.
  Future<void> _sendKey(
          String member, String channelId, String opId, Uint8List sealed) =>
      ws.send(OutboundFrame(
        kind: OpKind.chatPayload,
        resourceId: channelId,
        peer: member,
        ops: [
          // The group op it goes ahead of does the waking (decision 212).
          FramedOp(opId: opId, payload: sealed, frameClass: FrameClass.key)
        ],
      ));

  /// [InboundReceiver.open]: null for an op that will never open here.
  Future<OpenedPayload?> open(InboundEnvelope env) async {
    if (_isResendRequest(env.payload)) {
      await _onResendRequest(env);
      return (payload: const <int>[], retryOf: '');
    }
    try {
      final opened = await crypto.open(env);
      return (payload: opened.payload, retryOf: opened.retryOf);
    } on E2eeUndecryptable {
      return null;
    }
  }

  /// [InboundReceiver.applied].
  Future<void> applied(InboundEnvelope env) => crypto.applied(env);

  /// [InboundReceiver.undecryptable]: ask the sender's phone, on our 1:1
  /// channel with them, to re-send [env].
  Future<void> requestResend(InboundEnvelope env) async {
    final sender = env.senderUserId;
    await store.enqueueOutboundOp(_op(
      channelId: dmChannelId(selfUserId, sender),
      peer: sender,
      payload: [
        kSealedMarker,
        kSealedVersion,
        _kindResendRequest,
        ...uuidBytes(env.opId),
        if (!isDmChannelId(env.channelId)) ...uuidBytes(env.channelId),
      ],
    ));
    tick?.call();
  }

  /// [env]'s sender could not open one of ours: re-send it, sealed
  /// afresh for its current phone, under a new op id that names the old.
  Future<void> _onResendRequest(InboundEnvelope env) async {
    final requester = env.senderUserId;
    final ask = env.payload.sublist(3);
    if (ask.length != 16 && ask.length != 32) return;
    final opId = uuidText(ask.sublist(0, 16));
    final group = ask.length == 32;
    final channelId = group ? uuidText(ask.sublist(16)) : env.channelId;
    // Only for a recipient of the op: a member of the group, the DM's peer
    // (whose request rides that DM, which the receiver checked derives
    // from the two of us).
    if (group
        ? !(await _members(channelId)).contains(requester)
        : !isDmChannelId(channelId)) {
      return;
    }
    final asked = await crypto.takeForResend(opId);
    if (asked == null || asked.op['ch'] != channelId) return;
    final (opId: first, :at, op: sent) = asked;
    await crypto.resetSession(requester, env.senderDeviceId, sentAt: at);
    if (group) await crypto.forgetKeyHolder(channelId, requester);
    // No message id on the row: its ACK must not restamp our own copy.
    await store.enqueueOutboundOp(_op(
      channelId: channelId,
      peer: sent['peer'] as String?,
      payload: base64.decode(sent['payload'] as String),
      kind: sent['kind'] as String,
      retryOf: first,
    ));
    tick?.call();
  }

  OutboundOpRow _op({
    required String channelId,
    required List<int> payload,
    String? peer,
    String kind = OpKind.chatPayload,
    String? retryOf,
  }) {
    final now = clock.nowMs();
    return OutboundOpRow(
      opId: _newOpId(),
      transport: OpTransport.ws,
      kind: kind,
      restMethod: null,
      restPath: null,
      resourceId: channelId,
      payload: payload,
      status: OpStatus.pending,
      attempts: 0,
      nextRetryAt: now,
      dispatchedAt: null,
      lastError: null,
      acknowledgedAt: null,
      createdAt: now,
      targetMessageId: null,
      targetChannelId: channelId,
      peer: peer,
      retryOf: retryOf,
    );
  }
}
