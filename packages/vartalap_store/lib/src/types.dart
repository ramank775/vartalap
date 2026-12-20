/// Shared value types for the local store.
///
/// These are deliberately thin: rows in and rows out. Domain logic
/// (optimistic send, tombstone+undo, projection maintenance) lives in
/// the repositories in [src/repositories/].
library vartalap_store.types;

/// `content_type` of a voice note recorded in the app; its attachment
/// keeps the file's own type. Any other `audio/*` message is an audio
/// file someone sent. The `audio/` prefix keeps older builds, which
/// play every `audio/*` as a voice note, doing so.
const String kVoiceNoteType = 'audio/x-vartalap-voice';

/// `content_type` of a placeholder for a message this phone could not
/// decrypt (decision 188): "Waiting for this message" until the sender's
/// re-send replaces it. Its `message_id` is [undecryptedMessageId].
const String kUndecryptedType = 'application/x-vartalap-undecrypted';

String undecryptedMessageId(String senderUserId, String opId) =>
    'undecrypted:$senderUserId:$opId';

/// `content_type` of a timed message whose time is up (decision 222): a
/// tombstoned row, its content gone, kept as "This message expired" so the
/// chat shows where it was.
const String kExpiredType = 'application/x-vartalap-expired';

/// `content_type` of a secure message (decision 222): its secret is in
/// [MessageRow.secure], never in `body`, so no preview, notification or
/// search ever holds it. Its `body` holds its optional title, which is
/// meant to be seen (SYNC_PROTOCOL §20.4).
const String kSecureType = 'application/x-vartalap-secure';

/// The most characters a secure message's title keeps.
const int kSecureTitleMax = 60;

/// A secure message's [title] on one line, cut to [kSecureTitleMax]
/// characters; '' for none. Applied by its sender and its receivers.
String secureTitle(String? title) {
  final line = (title ?? '').replaceAll(RegExp(r'\s+'), ' ').trim();
  final chars = line.runes;
  return chars.length <= kSecureTitleMax
      ? line
      : String.fromCharCodes(chars.take(kSecureTitleMax)).trimRight();
}

/// Decision 222: "Delete for everyone" is offered only this long after a
/// message was sent (its server time). A message not yet sent can always
/// be deleted.
const Duration kDeleteForEveryoneWindow = Duration(minutes: 5);

/// What a receiving phone allows on top of [kDeleteForEveryoneWindow]
/// when it judges a delete by the time its op id was minted: a choice left
/// open in the sender's dialog, the sender's clock running a little off the
/// server's. SYNC_PROTOCOL §20.1.
const Duration kDeleteForEveryoneGrace = Duration(minutes: 1);

/// The milliseconds in a UUIDv7's first 48 bits: when its minter made it.
/// Null for an id that is not one.
int? uuid7Ms(String id) =>
    id.length == 36 && id[14] == '7'
        ? int.tryParse(id.substring(0, 8) + id.substring(9, 13), radix: 16)
        : null;

/// `messages.message_state` — SPIKE_A_SCHEMA.md §5.1.
enum MessageState {
  /// Local author tapped send; sitting in undo window or queued but
  /// awaiting transport availability. Not on the wire.
  pending,

  /// Dispatched; awaiting server Ack.
  sending,

  /// Server acked (local author) OR arrived via fanout (inbound).
  sent,

  /// v3.1 reserved. Recipient confirmed receipt.
  delivered,

  /// Dual use: v3.1 read-receipt, or local "user opened the chat past this message."
  read,

  /// Permanent server reject; projection rolled back; UI shows retry.
  rejected,

  /// Decision 342: brought in from another app's chat export. Only this
  /// phone has it, so it is outside the protocol: no tick, no receipt, no
  /// reply, edit or reaction, never sent or reported. Last, so
  /// [ChatStore.applyMessageStateChange] never moves a row out of it.
  imported;

  String get wire => name;

  static MessageState fromWire(String s) =>
      MessageState.values.firstWhere((e) => e.name == s,
          orElse: () => throw ArgumentError('Unknown message_state: $s'));
}

/// `outbound_ops.transport` — SPIKE_B_SYNC.md §3, §7a.
enum OpTransport {
  ws,
  rest,

  /// Never reaches the chat server. [OpKind.assetUpload] ops ride the
  /// media-ms presign/PUT/status dance instead — routed to the
  /// scheduler's asset adapter, but otherwise an op like any other
  /// (retry, backoff, dead letter).
  asset;

  String get wire => name;

  static OpTransport fromWire(String s) =>
      OpTransport.values.firstWhere((e) => e.name == s,
          orElse: () => throw ArgumentError('Unknown transport: $s'));
}

/// `outbound_ops.status` — SPIKE_B_SYNC.md §3.
enum OpStatus {
  pending,
  inFlight,
  retrying,
  rejected,
  deadLetter,
  cascadedRejection;

  String get wire => switch (this) {
        OpStatus.pending => 'pending',
        OpStatus.inFlight => 'in_flight',
        OpStatus.retrying => 'retrying',
        OpStatus.rejected => 'rejected',
        OpStatus.deadLetter => 'dead_letter',
        OpStatus.cascadedRejection => 'cascaded_rejection',
      };

  static OpStatus fromWire(String s) => switch (s) {
        'pending' => OpStatus.pending,
        'in_flight' => OpStatus.inFlight,
        'retrying' => OpStatus.retrying,
        'rejected' => OpStatus.rejected,
        'dead_letter' => OpStatus.deadLetter,
        'cascaded_rejection' => OpStatus.cascadedRejection,
        _ => throw ArgumentError('Unknown outbound_ops.status: $s'),
      };
}

/// `outbound_ops.kind` values legal for each transport — SPIKE_B_SYNC.md §3.
class OpKind {
  static const String chatPayload = 'chat_payload';

  /// Message mutations. All three ride the same WS `ChatPayload` wire
  /// shape as [chatPayload] — the server never parses any of them
  /// (V3_ARCHITECTURE decision 12). The distinct `kind` exists purely
  /// so the local store knows which projection to finalize on ACK and
  /// which to roll back on a terminal reject (decision 11): a create
  /// flips to `rejected`, an edit restores its pre-edit body, a delete
  /// lifts its tombstone.
  static const String messageEdit = 'message_edit';
  static const String messageDelete = 'message_delete';
  static const String messageReaction = 'message_reaction';
  static const String createChannel = 'create_channel';
  static const String addMembers = 'add_members';
  static const String removeMember = 'remove_member';

  /// Decision 80 — `PATCH /v3.0/channels/{id}/members/{user_id}`.
  /// Distinct from [editChannel] so a terminal reject knows to put the
  /// member's role back.
  static const String setMemberRole = 'set_member_role';
  static const String editChannel = 'edit_channel';
  static const String deleteChannel = 'delete_channel';
  static const String editProfile = 'edit_profile';
  static const String registerPushTopic = 'register_push_topic';

  /// Local-only: upload one picked file to media-ms. Its ACK is what
  /// enqueues the real op (a MESSAGE_CREATE carrying the fileId, or an
  /// avatar PATCH), because the fileId does not exist until the upload
  /// has happened. Runs on [OpTransport.asset].
  static const String assetUpload = 'asset_upload';
}

class OutboundOpRow {
  final String opId;
  final OpTransport transport;
  final String kind;
  final String? restMethod;
  final String? restPath;
  final String resourceId;
  final List<int> payload;
  final OpStatus status;
  final int attempts;
  final int nextRetryAt;
  final int? dispatchedAt;
  final String? lastError;
  final int? acknowledgedAt;
  final int createdAt;
  final String? targetMessageId;
  final String? targetChannelId;

  /// The end-to-end encrypted bytes a WS op goes out as, once sealed
  /// (decision 188); every retry resends exactly these.
  final List<int>? sealedPayload;

  /// The DM peer, for an op on a 1:1 channel this phone may hold no row
  /// for (a re-send request to a group member). Null: from the channel.
  final String? peer;

  /// This op re-sends [retryOf] for a phone that could not decrypt it;
  /// the receiver swaps that op's placeholder for this one.
  final String? retryOf;

  const OutboundOpRow({
    required this.opId,
    required this.transport,
    required this.kind,
    required this.restMethod,
    required this.restPath,
    required this.resourceId,
    required this.payload,
    required this.status,
    required this.attempts,
    required this.nextRetryAt,
    required this.dispatchedAt,
    required this.lastError,
    required this.acknowledgedAt,
    required this.createdAt,
    required this.targetMessageId,
    required this.targetChannelId,
    this.sealedPayload,
    this.peer,
    this.retryOf,
  });
}

/// One row of the `reactions` table, joined onto its message by the
/// channel-view query. Grouping by emoji for display is the UI's job.
class MessageReaction {
  final String emoji;
  final String userId;

  const MessageReaction({required this.emoji, required this.userId});
}

class MessageRow {
  final String messageId;
  final String channelId;
  final String authorUserId;
  final String? body;
  final String? contentType;
  final String? replyToMessageId;
  final int clientTimestampMs;
  /// SYNC_PROTOCOL §6 ordering key. Null on our own message until its
  /// op is ACKed.
  final int? serverTimestampMs;

  /// The time to show: the server's, which both sides agree on and which
  /// matches the order on screen; the phone's own clock only until our
  /// own message is ACKed.
  int get displayTimestampMs => serverTimestampMs ?? clientTimestampMs;
  final MessageState state;
  final int stateUpdatedAt;
  final bool isEdited;
  final int? lastEditMs;
  final bool tombstoned;

  /// Non-null while the 5-second Undo window is open (V3_ARCHITECTURE
  /// decision 11). The row is already `tombstoned`; nothing has been
  /// enqueued yet, so an Undo inside the window costs no network op.
  final int? tombstonePendingUntil;

  /// When the user starred it; null when not starred. Local-only.
  final int? starredAtMs;

  /// Raw `messages.attachments` BLOB — a `ChatPayload` protobuf whose
  /// only populated field is `attachments`, exactly as InboundReceiver
  /// stored it. The store does not depend on the proto package, so
  /// callers decode. Null when the message carries none.
  final List<int>? attachments;

  /// Reactions on this message. Populated by the channel-view query
  /// ([ChatStore.fetchChannelMessages]); empty from every other read.
  final List<MessageReaction> reactions;

  /// Decision 222: a timed message's timer; null when not timed.
  final int? timerSec;

  /// Decision 222: a secure message's sealed secret, a ChatPayload
  /// holding only `secure_box` and `secure_key`; callers decode, as with
  /// [attachments]. Null for any other message.
  final List<int>? secure;

  /// SYNC_PROTOCOL §27: a `ChatLinkPreview` protobuf, callers decode; null
  /// when the message has none.
  final List<int>? linkPreview;

  /// A forwarded message's `ForwardSource` protobuf (SYNC_PROTOCOL §25),
  /// callers decode; null for one that is not a forward.
  final List<int>? forwardSource;

  /// An event's answers (decision 134): user_id → going. Populated by the
  /// channel-view query, like [reactions]; empty from every other read.
  final Map<String, bool> rsvps;

  /// Decision 342: from another app's chat export, on this phone only.
  bool get imported => state == MessageState.imported;

  /// When a timed message goes: its timer after its server time. Null
  /// when not timed, or not sent yet (its timer has not started).
  int? get expiresAtMs => timerSec == null || serverTimestampMs == null
      ? null
      : serverTimestampMs! + timerSec! * 1000;

  const MessageRow({
    required this.messageId,
    required this.channelId,
    required this.authorUserId,
    required this.body,
    required this.contentType,
    required this.replyToMessageId,
    required this.clientTimestampMs,
    required this.serverTimestampMs,
    required this.state,
    required this.stateUpdatedAt,
    required this.isEdited,
    required this.lastEditMs,
    required this.tombstoned,
    required this.tombstonePendingUntil,
    this.starredAtMs,
    this.attachments,
    this.reactions = const [],
    this.timerSec,
    this.secure,
    this.linkPreview,
    this.forwardSource,
    this.rsvps = const {},
  });
}

/// One version of a message (decision 222): its body and when it was
/// written.
typedef MessageVersion = ({String? body, int atMs});

/// Message info (SYNC_PROTOCOL §25.2): one member an own message went to,
/// and when their phone got it and when they read it (the receipts'
/// server times). Null: not yet; 0: yes, at a time this phone never had.
typedef MessageReceipt = ({String userId, int? deliveredAtMs, int? readAtMs});

/// A starred message and the chat it is in, for the Starred messages
/// list. [channel] carries only the chat's id, kind and title inputs;
/// its `lastMessage*` fields are unset.
typedef StarredMessage = ({MessageRow message, ChannelListEntry channel});

/// One member of a channel, joined with the contact row when known.
///
/// `contact` is null for members not yet discovered locally — the UI
/// should fall back to a userId-derived label.
class ChannelMemberRow {
  final String channelId;
  final String userId;
  final String role;
  final int joinedAt;
  final ContactRow? contact;

  const ChannelMemberRow({
    required this.channelId,
    required this.userId,
    required this.role,
    required this.joinedAt,
    required this.contact,
  });
}

/// Row from the `contacts` table — §7.
class ContactRow {
  final String userId;
  final String? username;
  final String? displayName;
  final String? avatarUrl;
  final String? statusText;
  final String? phoneHash;
  final String? contactBookName;
  final int lastRefreshedMs;

  const ContactRow({
    required this.userId,
    this.username,
    this.displayName,
    this.avatarUrl,
    this.statusText,
    this.phoneHash,
    this.contactBookName,
    required this.lastRefreshedMs,
  });

  /// **The** display-name resolver for another user — AUTH_CONTRACT
  /// §2.4. Every UI surface that labels someone other than the signed-in
  /// user routes through here (directly, or via [ChannelListEntry.title]
  /// for a channel row). The order is the contract's:
  ///
  /// 1. contact-book name, alone — the viewer chose what to call them;
  /// 2. not saved: "Name (@username)". The name is whatever they typed,
  ///    so their handle goes with it;
  /// 3. `@username`, when they set no name.
  ///
  /// A phone number is never in this chain, in any form (§2.5) — the
  /// client does not hold another user's number at all.
  String get displayLabel {
    final label = shortLabel;
    return _saved || (username?.isEmpty ?? true) || label.startsWith('@')
        ? label
        : '$label (@$username)';
  }

  /// [displayLabel] without the handle: for where the handle has its own
  /// line, or there is no room for it.
  String get shortLabel => _saved ? contactBookName! : ownLabel;

  bool get _saved => contactBookName?.isNotEmpty ?? false;

  /// What they go by when the viewer has not named them: the name they
  /// gave themselves, else `@username`, else a placeholder.
  ///
  /// Their name is free text, so one that starts with "@" is skipped:
  /// it would pass for somebody else's handle.
  String get ownLabel {
    final own = (displayName ?? '').trim().replaceAll(RegExp(r'\s+'), ' ');
    if (own.isNotEmpty && !own.startsWith('@')) return own;
    return username?.isNotEmpty ?? false ? '@$username' : 'Unknown';
  }

  /// Whether a name given in Vartalap (decision 153) would stick: the
  /// phone's address book writes over it for a number it has a name for.
  bool get canRename => phoneHash == null || contactBookName == null;
}

/// Denormalized chat-list row — SPIKE_A_SCHEMA.md §13.1.
///
/// Result shape of the JOIN between `channels` and the latest
/// `messages` row pointed at by `channels.last_message_id`. The UI
/// renders one `ChannelListEntry` per row in the chat list with no
/// further lookups.
class ChannelListEntry {
  final String channelId;
  final String kind; // 'one_to_one' | 'group'
  final String? name;
  final String? avatarUrl;
  final int lastActivityMs;
  final int unreadCount;

  /// Local-only pin flag. Pinned rows sort above everything else.
  final bool pinned;

  /// Local-only mute expiry in epoch ms. `null` = not muted; a
  /// far-future value is the "Always" option from the mute sheet.
  final int? mutedUntilMs;

  /// `true` when at least one outbound op targeting this channel is in
  /// `dead_letter` — the chat list shows a "Not sent" indicator.
  final bool hasFailedOp;

  /// Body text of the last non-tombstoned message. `null` if the
  /// channel has no messages yet (or the last message row is missing).
  final String? lastMessagePreview;

  /// The last message's `content_type` and whether it carries an
  /// attachment, so the row can say "📷 Photo" or "👤 Asha" where the
  /// body alone would say nothing (or show a raw vCard).
  final String? lastMessageContentType;
  final bool lastMessageHasAttachment;

  /// Author of the preview-bearing message. Caller resolves the
  /// display name against its own contacts cache.
  final String? lastMessageAuthor;

  /// `true` if the channel's `last_message_id` points at a tombstoned
  /// row (e.g., the last message was deleted while still the newest).
  /// UI renders as "message deleted" rather than empty.
  final bool lastMessageTombstoned;

  /// For a `one_to_one` channel: the peer's local `contacts` row, when
  /// we have one. Null for groups and for peers we have never
  /// discovered. Exists so [title] can run the AUTH_CONTRACT §2.4
  /// resolver live instead of trusting the `channels.name` snapshot,
  /// which is frozen at creation time and, for a DM the *peer* created,
  /// carries their label for us rather than ours for them.
  final ContactRow? peerContact;

  /// Our own notes chat ("Message yourself"): a 1:1 chat with ourselves.
  final bool notes;

  /// Muted *right now*. An expired `muted_until_ms` reads as unmuted
  /// without needing a sweep job.
  bool isMutedAt(int nowMs) => mutedUntilMs != null && mutedUntilMs! > nowMs;

  const ChannelListEntry({
    required this.channelId,
    required this.kind,
    required this.name,
    required this.avatarUrl,
    required this.lastActivityMs,
    required this.unreadCount,
    this.pinned = false,
    this.mutedUntilMs,
    this.hasFailedOp = false,
    required this.lastMessagePreview,
    this.lastMessageContentType,
    this.lastMessageHasAttachment = false,
    required this.lastMessageAuthor,
    required this.lastMessageTombstoned,
    this.peerContact,
    this.notes = false,
  });

  /// The label to render for this row. Groups own their name; a DM
  /// defers to the one resolver ([ContactRow.displayLabel]) and only
  /// falls back to the stored snapshot when the peer is undiscovered.
  /// Never the raw channel_id, never a phone number.
  String get title {
    if (kind == 'one_to_one') {
      // Our own notes chat needs no handle: "Name (You)".
      final resolved =
          notes ? peerContact?.shortLabel : peerContact?.displayLabel;
      final label = resolved != null && resolved != 'Unknown'
          ? resolved
          : name ?? 'Unknown';
      return notes ? '$label (You)' : label;
    }
    return name ?? 'Unnamed group';
  }
}

/// One pending invite this phone can see (decisions 219-221): to us,
/// from us, or into a group we are in. A mirror of the server's
/// `GET /v3.0/channels/connections`, kept current by the invite events.
class InviteRow {
  /// A group's id, or for a 1:1 invite the pair's derived DM id.
  final String channelId;
  final String toUser;
  final String fromUser;

  /// A group invite's group name, for an invitee with no copy of it.
  final String? name;
  final int createdAt;

  const InviteRow({
    required this.channelId,
    required this.toUser,
    required this.fromUser,
    this.name,
    required this.createdAt,
  });

  /// A group's id is a dashed UUID; a DM id has no dash.
  bool get isGroup => channelId.contains('-');
}

/// Where this phone stands with one other person (decision 219).
typedef PeerLink = ({
  bool connected,
  bool blocked,
  bool inviteSent,
  bool inviteReceived,
});

