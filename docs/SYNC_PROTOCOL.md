# Vartalap v3 — Sync Protocol Specification

**Status:** v1.0 (2026-04-14)
**Branch:** `feat/v3-foundation`
**Scope:** wire protocol between v3 clients (`packages/spike_sync/`) and
chat-server (`profile-ms`, `message-ms`, `connection-gateway`,
`notification-ms`, `delivery-manager`).

This is a **protocol spec**, not an implementation guide. A server
engineer implements the chat-server side from this doc alone. A client
engineer implements the outbound/inbound path from this doc alone. The
two roles MUST NOT read each other's source to fill gaps in this doc —
gaps are bugs in the doc, filed as issues against it.

---

## 1. Purpose and scope

This document is the wire protocol between Vartalap v3 clients and
chat-server. The sync surface is split into two transports with
deliberately different jobs:

- **WebSocket** carries opaque chat-content payloads. The server
  validates routing (membership, session), dedups best-effort and
  stamps a server timestamp, but **never parses the inner payload
  bytes** and keeps no ordering state (§6). Adding a new chat-content
  type does not require a server change.
- **REST** handles operations the server has to interpret because they
  mutate server-owned state: channel CRUD, membership changes, profile
  edits, push topic registration, contact discovery, auth.

Both transports share **one client-side outbound queue** (per
`SPIKE_B_SYNC.md`). The scheduler dispatches each queued op over the
right transport; offline queueing, retry, ordering, and dedup work
identically for both.

This doc does NOT prescribe internal structure on either side beyond
what the wire demands. RFC-style "MUST / SHOULD" applies where
behavior is mandated.

---

## 2. Terminology

- **envelope** — Unit of opaque chat-content delivery. One
  `Envelope` proto per user-intent action. Contains routing fields
  (server's concern) and a `payload` bytes blob (client's concern).
  See `proto/v3-envelope.proto`.
- **payload** — Opaque bytes inside an envelope. Server never parses.
  Suggested client-to-client schema in
  `proto/v3-chat-payload.proto`.
- **op_id** — UUIDv7 generated on the client at op-creation time.
  Stable across retries. The canonical dedup key for both WS
  envelopes and REST writes.
- **resource_id** — The entity an op operates on. For WS envelopes,
  always `channel_id`. For REST writes, the entity being mutated
  (channel id, user id). A client-side scheduling key (§6); it is not
  a wire field of its own.
- **outbound queue** — Client-side `outbound_ops` table (see
  `SPIKE_B_SYNC.md` §3). Persistent. Authoritative for "what still
  needs to be sent." Holds both WS envelopes AND mutating REST calls.
- **timeline** — Every non-ephemeral push frame, stored once on the
  server with the user_ids it is for and kept 30 days, durable in
  MongoDB (or PostgreSQL). A device reads its user's timeline from its
  own pointer (§10.6).
- **projection** — Client-side current-state view materialized from
  the event log (see `SPIKE_A_LOCAL_STORE.md`). Updated in the same
  transaction as event append.
- **tombstone** — A local-only projection marker that a resource has
  been deleted/edited, pending server confirmation. See §9.
- **server-stamped fields** — `sender_device_id` and
  `server_timestamp_ms` on the Envelope. Absent on client→server,
  populated by the server before fanout. `server_timestamp_ms` is the
  ordering key (§6). `sender_device_id` (field 13) is set from the
  authenticated session for stored and ephemeral client operations;
  it is absent on server-authored events. It identifies the installation
  whose public keys the receiver uses for E2EE. The sender's `user_id`
  is not on the wire at all: it is the `op_id`'s user bits (§3).
- **best-effort server cache** — State the server keeps only to save
  work (the dedup window, §7.1; rate-limit counters, §14). It may be
  in-process or Redis and may be lost on any restart; correctness never
  depends on it.

---

## 3. Identity binding

Recap from `AUTH_CONTRACT.md` §2 and
`V3_ARCHITECTURE.md` decision 7:

- **`user_id`** is the canonical user identifier. 36 bits, encoded as
  9 lowercase hex chars (e.g., `"a3f2e8c5d"`). Server-assigned at
  signup, immutable. **Every routing field on the wire references
  users by `user_id`** — not by username, not by phone.
- **`username`** is the optional discovery handle. Set/changed via
  `PATCH /v3.0/users/me` (AUTH_CONTRACT §4.5). Never appears as a
  wire identifier on the sync surface.
- **`phone`** is the login handle. Never appears on the sync wire.
- **`accesskey`** is the session credential issued by `POST
  /v3.0/auth/otp/verify`. Opaque UUID. Bearer.

**Every sync op MUST be authenticated.** Unauthenticated ops MUST be
rejected by the server before any side-effect (connection refused on
WS handshake, HTTP 401 on REST).

**UUIDv7 user_id binding.** Every `op_id` embeds the user's 36-bit
`user_id` per `SPIKE_B_SYNC.md` §4. The prefix is assigned by the
server at first OTP signup and returned on every `/verify` and
`/session/refresh` response (field `user_id`, see AUTH_CONTRACT §2.7,
§3.2, §4.3). The client MUST store it in `flutter_secure_storage`. The
server MUST validate on every inbound op:

```
op_id bits[62..26] == authenticated_session.user_id
```

Mismatch → `AckPermanentReject { reason: "prefix_mismatch" }`. Catches
tampering and accidental cross-user send-buffer bleed. (The reason
code retains the historical name `prefix_mismatch` even though the
field is now `user_id`; renaming would break wire-stable error code
contracts.) Because the server checks them, a receiver reads the
sender from these bits (decision 218), and the first 48 bits of the
UUIDv7 are the sender's clock in ms.

**Wire form (decision 218).** Ids are raw bytes on the wire and
nowhere else; stores, logs and dedup keys keep the text forms, and
each end converts at its edge, refusing a wrong length:

| Id | Text form | Wire form |
|---|---|---|
| `op_id` | UUID text, lowercase, dashed | 16 bytes |
| `user_id` (`peer`) | 9 lowercase hex | 5 bytes, big-endian (`'0' + id`) |
| `device_id` | UUID text | 16 bytes |
| group `channel_id` | UUID text | 16 bytes |
| DM `channel_id` | `d` + 31 hex (§11.3) | never sent; derived |

---

## 4. The two-transport model

### 4.1 What goes where

| Operation | Transport | Why |
|---|---|---|
| Send / edit / delete / react / forward — chat content | WS; `POST /wss/ops` from an engine with no socket (§5.11) | Opaque payload routing; server doesn't interpret |
| Create channel | REST `POST /v3.0/channels` | Server allocates channel-ms row, enrolls members |
| Add / remove channel members | REST `POST/DELETE /v3.0/channels/<id>/members` | Server updates channel-ms membership |
| Edit channel name / avatar | REST `PATCH /v3.0/channels/<id>` | Server updates channel-ms metadata |
| Edit own profile | REST `PATCH /v3.0/users/me` | Server validates uniqueness (username), updates profile-ms |
| Set push topic | REST `POST /v3.0/push/topic` | Server stores in notification-ms |
| OTP send / verify / refresh / revoke | REST `POST /v3.0/auth/...` | Server-managed session lifecycle |
| Contact discovery | REST `POST /v3.0/contacts/lookup` | Synchronous read |
| Get user profile | REST `GET /v3.0/users/<id>` | Synchronous read |
| Get own profile | REST `GET /v3.0/users/me` | Synchronous read |

### 4.2 Reads vs writes

**Writes** go through the client-side outbound queue regardless of
transport. The queue dispatches each op via the matching transport
adapter (WS for envelopes, REST for state mutations). Offline queueing,
retry, ordering, and dedup are uniform.

**Reads** (the `GET` and read-style `POST` endpoints — contact lookup,
profile fetch) do NOT go through the outbound queue. They block on the
network; they fail clearly when offline. The client surfaces a
loading or offline state to the user. Reads do not have offline
semantics — there is nothing to queue (no idempotent retry for "show
me a profile right now"; if you can't reach the server, you can't do
the lookup).

The outbound-queue-vs-direct split is documented per call site in §5
(WS) and §11 (REST writes).

### 4.3 REST writes still produce WS fanout

When a REST write mutates server-owned state that other users care
about (a new channel, a new member, a profile edit visible to channel
co-members), the server emits a synthetic `Envelope` to all affected
recipients on their active WS connections. This bridges the two
transports: a sender on REST, recipients on WS, no client-visible
seam. See §10.4.

### 4.4 Why this split

- **Server stays simple.** It does one thing per transport: routes
  opaque payloads on WS; interprets and validates server-state
  mutations on REST. Adding a new chat-content type does not touch
  the server. Adding a new channel-management feature does not touch
  the WS frame format.
- **Client stays uniform.** One outbound queue, one retry policy, one
  dedup window — across both transports. The scheduler doesn't know
  which transport a queued op will dispatch on until it picks one.
- **Offline-first survives.** Group creation, member adds, profile
  edits all queue locally and drain when online, same as chat
  payloads. The user never has to think "which features work
  offline."

---

## 5. WebSocket transport (chat-content payload routing)

### 5.1 Connection URL

```
wss://<host>/wss
```

Nginx strips the `/v3.0/` version prefix before routing to
`connection-gateway`. Clients use the URL as shown.

### 5.2 Handshake

Authentication happens **before WS upgrade**, on the HTTP upgrade
request. The client MUST pass the accesskey via the
`Sec-WebSocket-Protocol` header:

```
Sec-WebSocket-Protocol: accesskey.<accesskey-uuid>
```

**Server MUST:**
1. Parse the subprotocol header.
2. Validate the accesskey against `profile-ms`.
3. Reject the upgrade with HTTP `401 Unauthorized` if the accesskey
   is invalid, expired, or revoked. The response body MUST be the
   standard error envelope (§8):
   ```json
   {"error": {"code": "INVALID_ACCESSKEY", "message": "accesskey is not valid"}}
   ```
4. Only after successful validation, complete the WS upgrade and echo
   the subprotocol back in the response header.
5. Associate the connection with `(user_id, deviceId)` server-side.
   All envelopes on this connection are authenticated as that
   `user_id`. No envelope names its sender: the `op_id`'s user bits
   do, checked against this identity (§3).

> **Hardening note.** The current chat-server WS handshake validates
> auth via `x-user` / `x-accesskey` headers plus an nginx subrequest.
> The new protocol replaces header-based WS auth with subprotocol-
> based auth so the handshake is complete in a single round trip and
> can be validated pre-upgrade without an nginx subrequest dance.

### 5.3 Frame format

Every WS frame carries a single `WsEnvelope` proto message
(`v3-envelope.proto`), serialized as protobuf binary. Frames are
binary WS frames (opcode 0x2), not text.

Frame body shape:

```
WsEnvelope {
  WsType type
  oneof body {
    EnvelopeBatch ops          // type=WS_OP, client→server
    AckBatch acks              // type=WS_ACK, server→client
    Envelope push              // type=WS_PUSH, server→client
    bool reauth_required       // type=WS_REAUTH_REQUIRED, server→client
    WsError error              // type=WS_ERROR, server→client
  }
}
```

Server MUST reject frames with unknown `WsType` by emitting a
`WS_ERROR` frame with `code=VALIDATION_FAILED` and closing the
connection with WS code 1002 (protocol error). Client MUST treat
unknown `WsType` on inbound as a protocol error and reconnect.

### 5.4 Op frames (client → server)

A `WsEnvelope` with `type=WS_OP` carries an `EnvelopeBatch` of
1-20 envelopes:

```
EnvelopeBatch {
  repeated Envelope envelopes
}

Envelope {
  bytes  op_id              // UUIDv7, 16 bytes; its user bits name the
                            // sender (§3)
  bytes  channel_id         // a group's id, 16 bytes; absent on a DM
  bytes  peer               // a DM's other participant, 5 bytes;
                            // absent on a group. The server derives
                            // the DM's channel from (sender, peer)
                            // (§11.3). Echoed unchanged on fanout.
  bytes  payload            // opaque to server
  bool   ephemeral          // typing and friends; no ack, no queue
  uint32 ttl_sec            // how long the server keeps it on the
                            // timeline (§10.6); 0 = the 30-day max.
                            // Echoed unchanged on fanout.
  uint32 flags              // bit 0 SILENT: no wake (§12.1); bits
                            // 1-4 the class, (flags >> 1) & 15:
                            // 0 MESSAGE, 1 MUTATION, 2 RECEIPT, 3 KEY,
                            // 4 RESEND, 5 EVENT (server only), 6-15
                            // free. Unknown bits are kept and echoed.
  // field 15 is kept for the traceability content hash (decision 219)
  // server_timestamp_ms, sender_device_id absent on client→server
  // fields 1-4, 7, 20, 22, 23 (the text-era ids, client_timestamp_ms,
  // sender_user_id) are retired and reserved (decision 218)
}
```

A DM is `peer` set and `channel_id` absent, a group the reverse;
anything else, or an id of the wrong length, is `validation_failed`.
Default values are never encoded. The client sets the class on every
op: MESSAGE for a new message or forward, MUTATION for an edit,
delete or reaction, RECEIPT for delivered/read, KEY for a group-key
hand-out, RESEND for a resend request (§6a.7). The server keeps a
RECEIPT for min(`ttl_sec`, 7 days) and the rest as `ttl_sec` says.

**Max batch size: 20 envelopes per WS_OP frame.** Matches the
scheduler's `MAX_BATCH_SIZE` in `SPIKE_B_SYNC.md` §5a. Server MUST
reject frames with > 20 envelopes by emitting `AckPermanent {
reason: "validation_failed" }` for every envelope in the frame.

**Server MUST emit exactly one Ack per Envelope** in `envelopes`,
in any order. Client matches by `op_id`. Acks may arrive across
multiple `WS_ACK` frames.

### 5.5 Ack frames (server → client)

```
AckBatch { repeated Ack acks }

Ack {
  bytes  op_id               // the op's 16 bytes, as sent
  AckOutcome outcome         // SUCCESS | TRANSIENT | PERMANENT | AUTH_FAILURE
  string reason              // server-defined code (§8)
  uint64 retry_after_ms      // for TRANSIENT and rate_limited
  uint64 server_timestamp_ms // populated on SUCCESS; the ordering key
  // fields 1 (text op_id) and 6 (delivery_sequence) are retired
}
```

See §8 for the `reason` enumeration. Note: `reason` values are
limited to things the server can actually evaluate (membership,
prefix, schema, rate, capacity). Chat-content reasons
(authorship, message existence) are NOT here — server doesn't
interpret payloads, so it cannot produce those.

### 5.6 Push frames (server → client)

A `WsEnvelope` with `type=WS_PUSH` carries a single `Envelope` with
all server-stamped fields populated. See §10.

### 5.7 Reauth-required frames (server → client)

A `WsEnvelope` with `type=WS_REAUTH_REQUIRED` and `body.reauth_required
= true`. Server MUST emit this immediately before closing the WS with
close code 4001 (accesskey expired) or 4002 (session revoked). See
§13.

### 5.8 Error frames (server → client)

Non-op-scoped protocol errors (malformed frame, unknown WsType):

```
WsError {
  string code      // UPPER_SNAKE_CASE, e.g. MALFORMED_FRAME
  string message   // human-readable
}
```

On protocol-level error the server MUST emit `WS_ERROR`, then MAY
close the connection with code 1002 (protocol error) or 1008 (policy
violation). Client reconnects per §13.

### 5.9 Keepalive

Both sides send a WS ping control frame every 30 s; WS stacks answer
pings on their own. The server terminates a socket that has not
answered its previous ping, and the client reconnects (then pulls,
§10.6) when its own pings go unanswered, so a socket that died
without a close (the phone changed networks or lost coverage) is
noticed within a minute rather than at the TCP timeout. A pong also
tells the server that every push sent before its ping arrived (§12.1).

### 5.11 Op frames over HTTPS

`POST /wss/ops` (beside the socket's URL, authenticated like its
handshake and, like it, never username-gated) carries one §5.4 `WS_OP`
frame for a client engine that has no socket: a push wake's background
engine (§12.3) and the queued-send job, which Android runs once there
is network after the app was closed with something unsent.

```
POST /wss/ops
{"frame": "<base64 WsEnvelope{type: WS_OP}>"}

200 {"frame": "<base64 WsEnvelope{type: WS_ACK}>"}
```

The gateway runs the frame's envelopes through the socket's own path
(§5.4, §6a.3, §7, §14): the reply holds the acks the socket would have
sent, one per non-ephemeral envelope in order, and the server owns an
op once that ack is out. The dedup window is shared, so an op sent
both ways lands once. A body that is not a `WS_OP` frame is 400; a
failed session check is the usual §11 envelope. The client turns a
non-200 or a failed request into one ack per op in the frame (§8.1
mapping) and retries it as it would on the socket. Nothing is pushed
back on this route: inbound frames still come by §10.6 pull or the
socket.

---

## 6. Ordering and serialization

**The server is stateless about ordering.** It keeps no per-user,
per-resource or per-channel sequence, never buffers, sorts or rejects
an op for where it falls, and has no `out_of_order` outcome. Ordering
is the client's job (DECISIONS 127).

**The ordering key** is `(server_timestamp_ms, op_id)`, ascending.
`server_timestamp_ms` is stamped by the server when it accepts an
envelope and is the same on the fanout Envelope (field 21) and on the
sender's Ack (field 5); `op_id` is a UUIDv7, so a timestamp tie breaks
the same way on every device. A message takes its place from its
CREATE (or FORWARD). Clients compare messages by that op's
`server_timestamp_ms` and then by the message's `message_id`, also a
UUIDv7 the sender minted with the op: it is what every device stores,
and unlike the op_id it survives a manual re-send.

**Client MUST:**
1. Order every channel by the key above on every device: the sender
   takes `server_timestamp_ms` for its own message from the Ack, a
   recipient from the fanout Envelope. Never by arrival order, never
   by the sender's clock (the `op_id`'s first 48 bits, advisory).
2. Sort its own messages that have no Ack yet after everything else,
   by client time. They have no server timestamp to sort by.
3. Leave a message where its CREATE put it: an edit, delete or
   reaction never re-stamps its target.
4. Accept any arrival order (§6b): a message after a newer one, an
   edit before the message it edits, a receipt for a message it does
   not hold. Anything "latest" (the chat-list preview, the read
   marker) is derived from the key, not from the last row stored.

**Client MAY** keep at most one op per `resource_id` in flight, as the
reference scheduler does (`SPIKE_B_SYNC.md` §5), so a sender's own
ops usually arrive in the order they were made. Nothing depends on
it: different resources, retries and pulls from the timeline reorder
freely, and a permanently rejected op does not doom the ops queued
behind it.

**Server MUST:**
1. Stamp `server_timestamp_ms` on every accepted envelope, with the
   same value on the fanout and on the Ack. A dedup replay (§7.1)
   returns the original stamp when it still has it.
2. Not track, validate or store any ordering state, and accept an op
   regardless of what it has or has not seen from that sender before.

Cross-resource and cross-transport ops are not coupled: a REST
`add_members` and a WS message on the same channel are independent
on the wire.

---

## 6a. Server's view of the payload

This section is the centerpiece of the v3 design. **Read it carefully.**

### 6a.1 Server's universe

The chat-server validates and acts on:

| What | Source of truth |
|---|---|
| Session identity (`user_id`) | profile-ms accesskey table |
| Channel membership | channel-ms |
| Op dedup | best-effort server cache (§7.1) |
| Channel metadata (name, avatar, owner/admin roles) | channel-ms (REST writes only) |
| Profile (display name, avatar, status, username, phone) | profile-ms (REST writes only) |
| Push topic registrations | notification-ms (REST writes only) |
| Undelivered queue | delivery-manager, MongoDB (durable) |

### 6a.2 What the server does NOT touch

The server has **NO knowledge of**:

- Message records, message bodies, message authorship.
- Message tombstones / deletion state.
- Per-message reaction state.
- Reply-to relationships.
- Forward-source provenance.
- Attachment metadata, sizes, integrity.
- Any other chat-content concept.

The `Envelope.payload` bytes are **opaque to the server**. The server
does not deserialize them, validate them, peek at them, log them
beyond byte-size, or evolve them. Adding a new chat-content type to
`v3-chat-payload.proto` does not touch the chat-server codebase.

### 6a.3 What the server validates per WS envelope

For every inbound `Envelope` on the WS wire, the server runs:

1. **Session.** Connection's authenticated `user_id` is non-null.
2. **Prefix.** `op_id` bits[62..26] == authenticated `user_id`. On
   mismatch: `AckPermanent { reason: "prefix_mismatch" }`.
3. **Membership.** For a group `channel_id`, the authenticated user is
   a member of it in channel-ms. On non-member: `AckPermanent {
   reason: "forbidden" }`.

   For a `d`-prefixed `channel_id` there is no channel record and no
   member list to consult (§11.3): membership *is* the derivation. A
   missing or malformed `peer` is `AckPermanent { reason:
   "validation_failed" }`; `dm_chan(user_id, peer) != channel_id` is
   `AckPermanent { reason: "forbidden" }`; otherwise the recipient set
   is exactly `{peer}`.
4. *(Retired: sequencing. There is no ordering check, §6. A retry the
   dedup cache still remembers returns the stored Ack, §7.1.)*
5. **Schema.** `Envelope` proto deserializes successfully. On
   malformed: `AckPermanent { reason: "validation_failed" }`. Note:
   this is envelope-shape validation (op_id is a string, payload is
   bytes); the server does NOT validate the bytes inside `payload`.
6. **Rate.** Per-user / per-IP limits (§14). On breach: `AckPermanent
   { reason: "rate_limited", retry_after_ms: <ms> }`.
7. **Capacity.** Downstream availability (fanout queue, storage, etc.).
   On transient: `AckTransient { reason: "fanout_queue_full" |
   "downstream_timeout" | "storage_unavailable" }`.

That's the entire validation surface for chat-content envelopes. No
"forbidden" for editing someone else's message. No "gone" for editing
a deleted message. No "not_found" for reacting to a missing message.
The server does not know what those concepts mean on its wire.

### 6a.4 Recipient-side enforcement

Authorship, deletion state, message existence — these are enforced
at the **recipient** when it decodes the inbound `payload`. Each
client maintains a local event log (`SPIKE_A_LOCAL_STORE.md`) that
is the authoritative record of what that client has accepted.

When a recipient receives a `WS_PUSH` envelope, it:
1. Decodes `payload` per `v3-chat-payload.proto`.
2. Checks the inner `ChatPayloadType` against its local state. If M
   is not held yet, the op is kept until M arrives and judged then
   (§6b.1):
   - `TYPE_MESSAGE_UPDATE` for `message_id=M`: apply only if local
     log shows M was authored by the envelope's sender (its `op_id`'s
     user bits, §3) AND M is not tombstoned. Otherwise silently drop.
   - `TYPE_MESSAGE_DELETE` for `message_id=M`: apply only if local
     log shows M was authored by the envelope's sender.
     Otherwise silently drop.
   - `TYPE_REACTION_ADD` for `message_id=M`: apply only if M is not
     tombstoned. Otherwise silently drop.
   - `TYPE_REACTION_REMOVE` for `message_id=M`: apply (on a
     tombstoned M it is a harmless no-op).
   - `TYPE_READ_RECEIPT` / `TYPE_DELIVERY_RECEIPT`: flip only the
     recipient's OWN messages, by timestamp marker (§6b.2).
   - `TYPE_MESSAGE_CREATE`, `TYPE_MESSAGE_FORWARD`: apply
     unconditionally (the source-message metadata on FORWARD is not
     validated; recipients use it for UI only).
3. Records `op_id` in the channel's `op_id_seen` set so a re-fanout
   does not re-evaluate.

Silently dropped means: no error to the user, no signal back to the
server, no entry in any user-visible log. The recipient simply
ignores the payload. Per §6a.5, this is the only sane behavior given
the server's opacity.

### 6a.5 Implications for senders

A client that sends `TYPE_MESSAGE_DELETE` for a message it did not
author will:
- Receive `outcome: ACK_SUCCESS` from the server (server cannot
  detect the abuse — it didn't parse the payload).
- Have no effect on any other recipient's view (every recipient drops
  the inner payload locally per §6a.4).
- Have an effect on its OWN local view — the optimistic tombstone
  applied pre-send stays in the local store. There is no rollback
  signal because the server didn't reject.

For the legitimate-author case this is the intended behavior. For
the malicious-or-buggy case, the divergence is bounded: only the
buggy/malicious client sees the broken state, no one else does. The
protocol does not surface this to them — making it visible would
require the server to know the truth, which it doesn't.

### 6a.6 Why opaque payload is the right model

The alternative — server parses every payload, enforces chat-content
semantics — would force chat-server to become a chat-aware service.
That breaks decision 3 (`V3_ARCHITECTURE.md`: server is a relay, not
a store) and creates a painful coupling: every new client feature
needs a coordinated server release.

The opaque-payload model gives:
- **Server doesn't grow** as chat features grow. Adding pinned
  messages, polls, replies, ephemeral messages — none of those touch
  the chat-server codebase or proto.
- **Recipient-enforced authorization** moves the trust boundary to
  the side that has the data anyway (the recipient's local log).
- **Server cost stays bounded** to active-user-count scale, not
  message-count scale.

The cost: a malicious sender can send "delete" or "edit" payloads
they have no right to send, and they get success ACKs. Every other
recipient drops them. The malicious sender's local view diverges
from everyone else's. This is acceptable — it's the same outcome a
malicious user could achieve by patching their local client.

---

### 6a.7 The payload is end-to-end encrypted (decisions 183, 184, 188)

Every client-authored `Envelope.payload` (messages, edits, deletes,
reactions, receipts, typing) is sealed on the sending phone with the Signal
protocol and opened only on the recipients' phones. There is no plaintext
fallback; a phone refuses a client payload that does not open. Server
events (`0x53`, §10.2) stay server-authored and readable by clients.

```
payload = 0x45 | version (2) | kind | body
kind 1  first 1:1 message to a phone   body = Signal PreKeySignalMessage
kind 2  1:1 message                    body = Signal SignalMessage
kind 3  group message                  body = Sender Key message (one for
                                        every member, stored once)
kind 5  re-send request (not sealed)   body = op_id (16 bytes), then for a
                                        group's op its channel_id (16);
                                        a DM's op is on the DM it rides
```

Sealed format v2 (decision 218; v1 is not read). Inside the ciphertext
is `2`, a 16-byte tag, the op it re-sends (a length byte, 0 or 16, then
that `op_id`) and then the ChatPayload bytes. The tag is the first 16
bytes of SHA-256 over `op_id`, `channel_id`, the sender's user and
device, `ephemeral`, `peer` and `ttl_sec` (text forms, each after its
4-byte length). A receiver computes it from the envelope and refuses a
mismatch, so a valid ciphertext moved onto another op, channel or
sender does not open. Server timestamps are not in it: the server
stamps after encryption.

- **Keys.** Each phone publishes its identity, signed prekey (rotated every
  30 days) and one-time prekeys (AUTH_CONTRACT §17). One active phone per
  account (§18), so a DM is one pairwise ciphertext. Addressing stays
  `(user_id, device_id)` for linked devices later.
- **Groups.** A sender's Sender Key reaches each member first as a sealed
  op (class KEY) on their derived 1:1 channel (plaintext `0x4B`, the
  group's 16-byte id, the distribution message), ahead of the group op on
  the same socket; it never makes a chat appear. A member who left
  rotates the key.
- **Trust.** WhatsApp style: a contact's new key is accepted, never blocks
  sending, and puts "X's security code changed" in every chat with them.
  Chat info shows the 60-digit safety number to compare.
- **A message that will not open** becomes "Waiting for this message" (a
  local row, so the pull pointer moves on) and the phone sends a kind 5
  request on its 1:1 channel with the sender. The sender re-sends that op
  from a 30-day local log, sealed afresh for the requester's current
  phone under a new `op_id` with `retry_of` set; the receiver swaps the
  placeholder for it at the placeholder's position. A re-send has bit 5 of
  `Envelope.flags` (32, decision 440): if it does not open either, the
  receiver adds no second placeholder and asks for it too, and the next one
  again names the first op in `retry_of`. An op is re-sent four times at most.
  The sender starts one new session for all that it sent before (decision
  439), not one for each request: a phone keeps 40 old sessions, and
  hundreds of requests would push out those still in use.
- **Attachments** are sealed convergently (decision 190): the key is a
  hash of the file and the nonce a hash of the key, ChaCha20-Poly1305, so
  the same file always seals to the same bytes. The phone presigns with
  their MD5; when media-ms already holds a copy it answers with that fileId
  (no url, no record) and nothing is uploaded, so a file re-shared any
  number of times is stored once. Otherwise the upload url signs that
  Content-MD5 and the object store refuses any other body; a file is only
  complete once a HEAD finds it stored. The key travels as the `#fragment` of
  `Attachment.url`, which exists only inside the ciphertext. Avatars and
  server-held profile and group metadata stay readable by the server.
- **Retries** resend the exact sealed bytes kept on the outbound row; the
  ratchet step and those bytes commit in one transaction. On receive the
  ratchet step and the opened payload commit together, so a re-delivery
  never takes a second step.

The server still sees who sends to whom and when, sizes, group membership,
profiles and push endpoints. Because media is convergent, anyone holding a
file can also learn whether the server stores it, and the server sees who
fetches each stored file (decision 190). A phone's own copy of its chats is plaintext
in its app sandbox.

### 6a.8 Several devices to one account (decision 397; not switched on)

The Rust core (`packages/vartalap_core/rust/crypto`) reads and writes this; no app build uses it
yet and the server links no devices. Every build with the core must read
it, so that linking can be opened later without a forced update.

**Device list.** An account's main phone signs the list of its devices with
its identity key:

```
signed list = signature (64) | list
list        = protobuf { 1: user_id, 2: revision,
                         3: repeated { 1: device_id, 2: identity key (33) } }
signature over "VartalapDevices1" | list
```

The main phone comes first and its key checks the signature, so the server
cannot add a device unseen. The revision goes up with every change; a list
older than the one held is refused, so a removed device does not come back.
A list from another main phone is accepted and puts "X's security code
changed" in the chat, like a new phone today. A listed device's messages say
nothing; one from a device that is not on the list says the same as a new
phone.

**1:1 message to several devices** (kind 6): the peer's devices and the
sender's own others, in one stored envelope.

```
payload = 0x45 | 2 | 6 | count (1)
          count × ( device_id (16) | kind 1, 2, 7 or 8 | length (2, big endian)
                    | Signal message )
          | content
```

Each device finds its own part by its id and opens it on its own session.
Inside is the frame of §6a.7, whose payload is `0` and the ChatPayload
bytes, with no content after the parts, or, above 64 bytes, `1`, a random
32-byte key and the SHA-256 of the content: the ChatPayload bytes sealed
once with ChaCha20-Poly1305 under that key (nonce 0, the key is used once).
A device that finds no part for itself asks for the message again (kind 5).
With one device to reach a phone sends kind 1 or 2, which every build reads.

**Groups** keep kind 3 (or 9): the sender's key is handed to every device of
every member, and to the sender's own others, with a kind 6 message.

### 6a.9 The new encryption beside the old (decision 396; on from the build with the Rust core, decision 441)

Signal's own library (libsignal v0.110.0) replaces our port of its older
protocol. It adds keys a quantum computer does not break, when a session
starts (PQXDH) and while it runs (SPQR). Both are in the Rust core; the old
one goes when every phone has the new one. The app's Dart code has only the old
one, so a phone publishes a quantum prekey only while the core is at work in it.

```
kind 7  first 1:1 message to a phone   body = PreKeySignalMessage, version 4
kind 8  1:1 message                    body = SignalMessage, version 4
kind 9  group message                  body = SenderKeyMessage, whose
                                        distribution id is the group's id
```

The frame inside (§6a.7) and the parts of kind 6 are the same for both, so one
message can reach an old and a new device.

- **Which one.** A phone that speaks the new one publishes a quantum prekey
  (AUTH_CONTRACT §17.6). A sender that speaks it too starts a kind 7 session on
  claimed keys that have one, a kind 1 session on keys that do not. Without a
  claim it stays on the session it has, the new one first.
- **Moving a chat over** (decision 400). A phone that has published a quantum
  prekey says so in everything it seals, receipts too: `accepts_quantum`,
  field 80 of ChatPayload, 3 bytes, which older builds ignore. A phone that
  speaks the new one and still has an old session with the sender claims its
  keys, and its next message starts the new session. The flag is inside the
  encryption, not in `Envelope.flags`: the server can neither see nor clear it.
  A claim that brings no quantum prekey for a phone that said it has one stays
  on the old session, and is not made again while the app runs.
- **Messages under way** still open: both sessions are kept. The identity key
  is the same one, so moving over changes no security code.
- **Going back.** A phone back on an older build publishes keys without a
  quantum prekey. It asks for the messages it cannot open (kind 5), and the
  claim that follows starts an old session. So during the rollout the server
  could hold two phones on the old encryption by hiding the key, never read
  them; removing the old one ends that.
- **Groups** use kind 9 once every device of every member has a new session, and
  kind 3 again when someone in it has none. The two have a key each, and each
  its own list of who was handed it. The key is handed over as `0x4C` and
  Signal's distribution message, which names the group. A member without any
  keys does not count, and of one whose phone is not known yet the keys are
  claimed first.
- **Size.** Until a device answers, each message to it repeats the start of the
  session, about 1.8 KB. So a device that opened a kind 7 message must send
  something back on that session, its delivery receipt at the least.
- **Replays.** One quantum prekey serves every sender for 30 days (and opens for
  30 more). A phone remembers the sessions started on it, so an old first
  message does not start one again.

## 6b. Out-of-order arrival

Without server sequencing, arrival order is whatever the network,
retries and pulls from the timeline produce. Recipients cope.

### 6b.1 Ops that arrive before their message

`TYPE_MESSAGE_UPDATE`, `TYPE_MESSAGE_DELETE`, `TYPE_REACTION_ADD` and
`TYPE_REACTION_REMOVE` name an existing `message_id`. When the
recipient does not hold that message yet, it MUST keep the op rather
than drop it (and record its `op_id` in `op_id_seen` as usual, §7.2).
When the message's CREATE or FORWARD is stored, the recipient applies
the kept ops for it in `(server_timestamp_ms, op_id)` order, in the
same transaction, through the §6a.4 gates, with authorship judged
against the message now that it is known:

- an edit or delete applies only if its sender is the message's
  author; a non-author's is dropped at that point;
- a delete that came first means the message is stored already
  tombstoned and is never shown with its body;
- a reaction applies unless the message is tombstoned by then.

The store of early ops is bounded. The reference client keeps at most
1,000 of them for at most 30 days; past that an early op is lost. The
usual such op targets a message this device never receives at all (it
predates the user joining the group, or the user cleared the chat).

### 6b.2 Receipts carry a timestamp marker

`TYPE_READ_RECEIPT` and `TYPE_DELIVERY_RECEIPT` are up-to markers.
They carry no `message_id` (decision 218), only
`marker_server_timestamp_ms` (ChatPayload field 60): the
`server_timestamp_ms` of the newest peer message acknowledged. The
recipient flips its OWN messages (authorship gate, §6a.3) whose
`server_timestamp_ms` is at or before the marker, to read or
delivered, and never moves a row backwards (a late delivery receipt
does not undo read). It needs no message in hand: in a group the
marker is often another member's message, and in any channel it may
still be in transit. Its own messages with no Ack yet have no
timestamp and are never flipped.

A DM's receipt goes on the DM. A group's goes only to the members it
acknowledges (decision 218): over the 1:1 channel to each member with
a message up to the marker that no receipt of that kind has covered
yet, with `group_id` (field 5) naming the group; the author applies it
to its own messages there. The sender tracks this per message, not by
the last marker sent, so a message that arrives late (stamped before
the last receipt, stored after it) still gets its author a receipt. A
receipt goes only when some message needs it, and a read covers
delivery: a delivered receipt is skipped when a read one already went
for every message up to its marker (a chat read within the delivery
debounce sends only the read).

The recipient keeps each member's newest delivered and read marker
(decision 202). A message flips only once every current member who
was in the channel when it was stamped is at or past it, as in
WhatsApp: in a group, one member reading leaves it grey. A member
added back after leaving joins at the re-add, so what was sent while
they were out does not wait for them. A DM has one peer, so its
receipt alone decides.

---

## 7. Idempotency and dedup

### 7.1 Server-side dedup window

The server SHOULD keep a bounded dedup table per user, used for
**both WS envelopes and REST writes** that are queued through the
outbound queue (any op carrying an `op_id`). It is a **best-effort
server cache**: in-process or Redis, and it may be lost on any
restart. It saves a re-fanout; correctness never depends on it, since
recipients dedup by `op_id` (§7.2) and by `message_id`.

- **Size:** 10,000 most recent op_ids per user.
- **TTL:** 7 days rolling (per-entry).
- **Encoding (suggested):** key `dedup:<user_id>`, hash where field is
  `op_id` and value is the serialized outcome (ACK with its
  `server_timestamp_ms` on WS, HTTP response on REST). FIFO eviction
  on overflow.

On an incoming op:
1. **`op_id` in dedup, marked applied:** return the stored outcome.
   No re-processing. No fanout.
2. **`op_id` in dedup, marked failed-permanent:** return the stored
   permanent reject. No re-processing.
3. **`op_id` not in dedup:** process normally. On completion, write
   the outcome.

Overflow or a lost cache: treat as case 3. Application-level
idempotency MUST hold:
- Channel create with same client `channel_id` → 409 conflict on REST
  retry; idempotent error.
- Add members → set-union, adding existing members is a no-op.
- Profile patch → last-write-wins on the same fields.
- WS chat-content payloads → recipient-side dedup by `op_id` (§7.2)
  catches re-fanout.

### 7.2 Client-side receiver dedup

When a fanout `WS_PUSH` envelope arrives, the recipient client MUST
dedup before applying:

- Maintain `op_id_seen` per channel (see `SPIKE_A_LOCAL_STORE.md`).
- Bound: last 5,000 op_ids per channel, or last 30 days, whichever
  hits first.
- On push: if `op_id` is in the set, drop silently. If not, run the
  §6a.4 recipient-side enforcement gate, then either apply (record
  `op_id`) or drop (also record `op_id` so re-fanout does not
  re-evaluate).

This handles cases where the server fans out multiple times (e.g.,
a pull from the timeline overlaps with new fanout during reconnect,
or brings back the frames at the pointer's own millisecond).

---

## 8. ACK shape and error taxonomy

### 8.1 AckOutcome (WS) and HTTP status (REST) parallel

The scheduler normalizes both into a single internal `AckOutcome`
enum (per the transport adapter design — `SPIKE_B_SYNC.md` §7).

| `AckOutcome` (WS proto) | HTTP status mapping (REST) | Meaning |
|---|---|---|
| `ACK_SUCCESS` | 2xx | Op applied. |
| `ACK_TRANSIENT` | 502, 503, 504 | Retry with backoff. |
| `ACK_PERMANENT` | 4xx (except 401) | Do not retry; surface error. |
| `ACK_AUTH_FAILURE` | 401 | Refresh accesskey, then retry. |

REST-specific: the body of a 4xx/5xx response uses the AUTH_CONTRACT
§11 envelope shape. The transport adapter parses `error.code` into
the same `reason` field exposed to the scheduler.

### 8.2 `reason` enumeration (server-defined)

These are the codes the server can produce. Both WS Ack frames and
REST error envelopes use the same code set where applicable.

| `reason` | Meaning | WS? | REST? | HTTP |
|---|---|---|---|---|
| `prefix_mismatch` | `op_id` user_id bits ≠ authenticated user. | ✓ | ✓ | 400 |
| `forbidden` | User lacks server-verifiable permission. WS: not a member of `channel_id`. REST: lacks owner/admin role on a channel write, attempting to PATCH another user, etc. | ✓ | ✓ | 403 |
| `not_connected` | Invite-only (§23). WS: a 1:1 frame to someone the sender has no accepted invite with. REST: inviting a non-connection to a group. Permanent: the app shows the invite state instead. | ✓ | ✓ | 403 |
| `invite_limit` | Too many 1:1 invites waiting for an answer (§23). | — | ✓ | 429 |
| `not_found` | Server-verifiable resource doesn't exist. REST: channel id unknown, user_id unknown. WS: channel_id unknown to channel-ms. | ✓ | ✓ | 404 |
| `gone` | Server-verifiable resource was deleted. REST: editing a deleted channel. | (rare) | ✓ | 410 |
| `resource_id_taken` | Client-supplied id collides. REST: create_channel with collision (~10⁻¹² with UUIDv7). | — | ✓ | 409 |
| `validation_failed` | Schema violation. WS: malformed Envelope or unknown WsType. REST: malformed JSON, missing required field. | ✓ | ✓ | 400 |
| `precondition_failed` | Server-side invariant. REST: group cap exceeded on add_members. | — | ✓ | 412 |
| `rate_limited` | Per-user or per-IP rate-limit hit (§14). | ✓ | ✓ | 429 |
| `server_busy` | Server overloaded. | ✓ | ✓ | 503 |
| `storage_unavailable` | Downstream DB/cache unavailable. | ✓ | ✓ | 503 |
| `downstream_timeout` | Internal microservice call timed out. | ✓ | ✓ | 504 |
| `fanout_queue_full` | Delivery-manager queue saturated. | ✓ | — | — |

**Notably absent** from this list: anything about message authorship,
message existence, reaction state, forward sources. Per §6a, the
server does not interpret payloads, so it cannot evaluate those.
Recipient-side enforcement (§6a.4) handles them silently.

`rate_limited` carries `retry_after_ms`. Client rolls back the
optimistic projection if applied (same as permanent) but MAY
re-enqueue after the delay.

### 8.3 Auth failure

```
Ack { op_id: "...", outcome: ACK_AUTH_FAILURE }
```

(REST equivalent: HTTP 401 with `{"error": {"code":
"INVALID_ACCESSKEY", ...}}`.)

Accesskey is expired, revoked, or invalid. Client MUST:
1. Pause the scheduler (Flow A stops dispatching).
2. Trigger accesskey refresh per AUTH_CONTRACT.md §4.3.
3. On successful refresh, resume the scheduler. Paused ops become
   dispatchable on the next Flow A tick.
4. If refresh fails (e.g., refresh token revoked), log the user out
   locally.

### 8.4 Standard error envelope (REST)

For REST errors that aren't per-op responses (401 before batch
processing, 400 malformed JSON, 413 body too large), the server uses
the AUTH_CONTRACT §11.1 envelope:

```json
{
  "error": {
    "code": "INVALID_ACCESSKEY",
    "message": "accesskey is not valid",
    "retryAfterSec": 30
  }
}
```

`code` is UPPER_SNAKE_CASE. `retryAfterSec` is optional, present on
429 / 423.

---

## 9. Tombstones and undo

Per `V3_ARCHITECTURE.md` decision 11, five user-action kinds have a
5-second client-side undo window before they hit the wire:

- `delete_message` (sent as a `TYPE_MESSAGE_DELETE` chat payload)
- `edit_message` (sent as a `TYPE_MESSAGE_UPDATE` chat payload)
- `delete_chat` (local-only; never wired)
- `clear_chat_history` (local-only; never wired)
- `remove_member` (sent as REST `DELETE /v3.0/channels/<id>/members/<user>`)

**Client-side behavior:**
1. On user action, commit a tombstone to the local event log and
   update projections optimistically. Start a 5-second timer.
2. During the 5 seconds, show a toast with "Undo." If user taps undo,
   append a compensating event to the log, revert projection, do NOT
   enqueue a sync op.
3. After 5 seconds with no undo, enqueue the corresponding op in
   `outbound_ops` and let the scheduler dispatch it (WS for chat
   payloads, REST for member removal).

**Wire behavior:** once enqueued and dispatched, these ops are
first-class. Server has no concept of "undo" or "5-second delay."
`delete_chat` and `clear_chat_history` are local-only (server has no
message history; see V3_ARCHITECTURE decision 3) and never hit the
wire.

**Rollback on permanent reject.** For the REST `remove_member`, the
server CAN reject (`forbidden` if requester lost admin role
mid-flight, `not_found` if the channel was deleted between enqueue
and drain). On rejection, the client appends a compensating event
that reverts the tombstone and surfaces the failure
(SPIKE_B_SYNC.md §10).

**No rollback for recipient-dropped chat payloads.** Per §6a,
`TYPE_MESSAGE_UPDATE` / `TYPE_MESSAGE_DELETE` are not server-
verifiable. The server returns `ACK_SUCCESS` regardless. Recipients
silently drop unauthorized payloads. The sender's local optimistic
tombstone stays. For the legitimate-author case this is the intended
behavior; for the malicious-or-buggy case, see §6a.5.

**Implications for protocol:**
- Server MUST NOT expect a "commit" or "cancel" signal from the
  client; the wire arrival of the op IS the commit.
- Server MUST NOT treat any op as tentative. Ops are always final
  when received.

---

## 10. Inbound delivery (server → client)

When an op produces fanout (a chat-content envelope, a REST channel
mutation, a profile edit visible to channel co-members), the server
emits a `WS_PUSH` envelope to each affected recipient on their
active WS connection.

### 10.1 Chat-content fanout

A WS envelope from a sender, fanned out to other channel members.
The push frame is the **same Envelope** the sender sent, with
server-stamped fields populated:

```
WsEnvelope {
  type: WS_PUSH
  body.push: Envelope {
    op_id:                <sender's op_id; its user bits, the sender>
    channel_id:           <a group's, as sent; absent on a DM>
    peer:                 <a DM's, as sent; absent on a group>
    payload:              <sender's opaque bytes>
    ephemeral, ttl_sec, flags: <as sent, only when not the default>
    sender_device_id:     <server-stamped, authenticated installation id>
    server_timestamp_ms:  <server-stamped; the ordering key, §6>
  }
}
```

The recipient reads the sender from the `op_id`'s user bits, which
the server checked against the session (§3), and a DM's channel as
`dm_chan(sender, peer)` (§11.3). It resolves the sender to a display
name per AUTH_CONTRACT §2.4 (contact-book name first, then `username`
from a cached `GET /v3.0/users/<user_id>` lookup, then phone, then
empty placeholder).

### 10.2 REST-write fanout (the bridge)

When a REST write mutates server-owned state that other users care
about, the server emits a synthetic `WS_PUSH` envelope to all
affected members. The envelope's `payload` carries a server-defined
schema (NOT the same as `v3-chat-payload.proto`) signaling what
changed.

Rather than overload `Envelope.payload` with two different schemas,
v3.0 uses a separate **server-event payload**: the server-emitted
envelopes set a reserved `payload` shape clients distinguish by the
first byte (`0x53` for "server event") vs. client chat payloads
(any other first byte).

```
ServerEventPayload {
  uint32 version = 1;
  ServerEventType type = 2;
  oneof body {
    ChannelCreated channel_created = 10;
    ChannelMemberAdded member_added = 11;
    ChannelMemberRemoved member_removed = 12;
    ChannelEdited channel_edited = 13;
    ChannelDeleted channel_deleted = 14;
    ProfileEdited profile_edited = 15;
    UsernameChanged username_changed = 16;
    MessageStateChanged message_state_changed = 17;
    Typing typing = 18;
  }
}

enum ServerEventType {
  SERVER_EVENT_UNSPECIFIED = 0;
  CHANNEL_CREATED = 1;
  CHANNEL_MEMBER_ADDED = 2;
  CHANNEL_MEMBER_REMOVED = 3;
  CHANNEL_EDITED = 4;
  CHANNEL_DELETED = 5;
  PROFILE_EDITED = 6;
  USERNAME_CHANGED = 7;
  MESSAGE_STATE_CHANGED = 8;
  TYPING = 9;
}
```

Each variant carries the changed fields:
- `ChannelCreated`: `channel_id`, `kind`, `name`, `members`, `creator`.
- `ChannelMemberAdded`: `channel_id`, `members[]`.
- `ChannelMemberRemoved`: `channel_id`, `member`.
- `ChannelEdited`: `channel_id`, `name?`, `avatar_url?`.
- `ChannelDeleted`: `channel_id`.
- `ProfileEdited`: `user_id`, `display_name?`, `avatar_url?`,
  `status_text?`.
- `UsernameChanged`: `user_id`, `new_username` (may be null).
- `MessageStateChanged`: routed to the message's AUTHOR only (not
  the whole channel) — `channel_id`, `message_id`, `new_state`
  (`DELIVERED` / `READ` / `REJECTED`), `changed_at_ms`.
- `Typing`: ephemeral typing indicator — lossy (dropped if the
  sender's WS isn't connected), NOT persisted (never on the
  timeline, unlike every other variant here),
  and carries a client-side display TTL of ~6s.

The server treats these envelopes the same as chat-content envelopes
on the wire: same `Envelope` proto, same fanout rules. Most variants
also share the same timeline behavior as chat content;
`Typing` is the one exception (see above — never queued). The client
distinguishes by inspecting the first byte of `payload` and routing
to the right decoder. Server-event payloads bypass the §6a.4
recipient-side authorization (they are server-authored and
authoritative).

On the wire (decision 218) a server event rides a group's
`channel_id` (DMs have no row, so none rides one), carries class
EVENT in `flags` and no `sender_device_id`. Its `op_id` is the
server's own: a receiver reads an actor from its user bits only when
it is a UUIDv7 minted with them, and otherwise has no sender for it.

### 10.3 Fanout rules

**Server MUST:**
1. Compute the recipient set per op type:
   - WS chat-content envelopes on a group: all channel members.
   - WS chat-content envelopes on a `d`-prefixed DM:
     `{envelope.peer, sender}`, after the §11.3 derivation check. No
     channel record is read.
   - REST `POST /v3.0/channels` (groups only, §11.3): all `members`
     (creator included).
   - REST `add_members`: existing members + newly added.
   - REST `remove_member`: remaining members + the removed member
     (so the removed user's client knows to leave).
   - REST `edit_channel`: all channel members.
   - REST `PATCH /v3.0/users/me` with `displayName` / `avatarUrl` /
     `statusText`: all users sharing at least one channel with the
     editor, and their connections with no block either way (§24.2).
   - REST `PATCH /v3.0/users/me` with `username`: same scope as
     above. The new username may be null.
2. Store the push frame on the timeline (§10.6) **once**, with the
   user_ids it is for, before any delivery attempt. A server event's
   actor is not one of them. Ephemeral envelopes (typing) are never
   stored. The server answers the sender's op (`SUCCESS` ack or 2xx)
   only after this: from then on the envelope is the server's
   responsibility, and a failure here is a `TRANSIENT` the sender
   retries.
3. For each online recipient device (active WS connection in
   connection-gateway), also emit the push frame immediately. Nothing
   comes back: if the socket died, the frame is still on the timeline
   for the device's next pull.
4. For each offline recipient device, send the §12.1 wake.
5. Recipients are **devices**, not users: the recipient set expands
   to every `(user_id, device_id)` session of every user in it, minus
   the **sending device**. A sender's own other devices are ordinary
   recipients; only the device that sent the op is skipped. v3.0 caps
   concurrent sessions per user at 1, so in practice there is one
   device per user today (`AUTH_CONTRACT.md` §1.2) — the keying is
   what makes raising that cap a config change rather than a wire
   change.

### 10.4 Push frame ordering

Server SHOULD emit push frames to a given recipient in
`server_timestamp_ms` order. That is all: no per-channel sequence, and
no guarantee across reconnects, server instances or the
timeline pull interleaving with live fanout.

Recipients sort by the §6 key anyway and handle ops that arrive before
their target (§6b); `op_id` dedup (§7.2) absorbs duplicates.

### 10.5 Recipient client requirements

On receipt of a `WS_PUSH` envelope, the recipient client MUST:
1. Check `op_id` against the channel's `op_id_seen` set.
2. If seen: drop silently.
3. If new: inspect `payload[0]` to route:
   - `0x53`: decode as `ServerEventPayload`. Apply unconditionally
     (server-authored). Update local channel-ms-mirror, projections.
     Record `op_id` in `op_id_seen`.
   - Otherwise: decode as `ChatPayload`. Apply the §6a.4 recipient-
     side authorization gate. If the gate passes, apply to local
     event log and projections; if not, drop. Either way, record
     `op_id` in `op_id_seen`.
4. Move its **pointer** (§10.6) once the envelope is handled: stored,
   already seen (step 2), or dropped on purpose (malformed, failed
   the §6a.4 gate, a type this client does not know). The pointer is
   the newest `server_timestamp_ms` among handled envelopes, never
   moves backwards, and stops moving at the first envelope the client
   failed to store (a database error, a group it could not fetch)
   until a pull from before it has brought it back. Nothing is sent to
   the server: there are no push acks. Ephemeral envelopes never move
   the pointer.

### 10.6 Undelivered queue and sync pull

The **timeline** (§10.3 step 2) is every non-ephemeral push frame,
stored once with the user_ids it is for and kept until it expires,
whether anyone read it or not. An envelope expires at its sender's
`ttl_sec` after its `server_timestamp_ms`, capped at and defaulting to
the 30-day maximum (§19 decision 1): one cleanup rule for everything
the server keeps. An expired envelope is left out of every pull and
deleted; a live push is unaffected, and the field travels with the
envelope so the receiving client can apply the sender's TTL too. It is durable (MongoDB,
or PostgreSQL): a server restart or deploy does not lose it. Nothing
is removed when a device reads it, and the server keeps no record of
what any device has read: each device keeps its own **pointer**
(§10.5 step 4) and asks for its user's timeline from there. The
server never pushes the timeline on its own; the client pulls.

The pointer is safe because the server stamps `server_timestamp_ms`
non-decreasing and stores envelopes in stamp order, so a device whose
pointer is at `t` has been offered everything for its user stamped
before `t`.

#### `GET /v3.0/sync/pending`

**May come as TLS early data** (decisions 435, 436): a phone that was just woken,
or whose app was just opened, sends this request with its first packet, which
someone who recorded it can send again.
So it MUST change nothing at the server that a second one would change again. It
is the only request a client may send that way; any other waits for the handshake.
A server or proxy that does not want it answers `425 Too Early`, and the client
asks once more after the handshake.

**Headers:** `Authorization: Bearer <accesskey>`

**Query:** `since=<server_timestamp_ms>`, the device's pointer;
absent or 0 reads everything kept.

**Success 200:** `application/x-protobuf`, a `PendingPage`
(`proto/v3-envelope.proto`, decision 218):
```
PendingPage { repeated Envelope envelopes; bool more }
```

The caller's timeline from `since` on: every unexpired frame naming
the calling user with `server_timestamp_ms >= since`, ordered by
(`server_timestamp_ms`, `op_id`), at most 500, leaving out what the
calling device sent itself (the user's other devices do get it).
Each envelope is exactly what a `WS_PUSH` carries. `more` is true when
frames wait past this page.
`since` is **inclusive**: several envelopes can share a millisecond,
so the frames at the pointer's own millisecond come back on every
pull and §7.2 dedup absorbs them. `400` if `since` is not a
non-negative integer.

**Read only:** a pull removes nothing and records nothing.

**The pull loop:** pull from the pointer, apply the page, and if
every frame of it was handled move the pointer to the page's newest
`server_timestamp_ms`; pull again while `more` was true and the
pointer moved. A page with a frame that failed ends the loop with the
pointer before that frame, so the next pull brings it back. Live
pushes that land while a pull runs do not move the pointer (they may
be newer than frames the pull has yet to bring); the pull's last page
does.

**A fresh account database** (a new install, or this account's first
sign-in on this phone) has no pointer yet. It starts at the sign-in
time in server time: the `Date` header of the `otp/verify` response,
less 60 s for the header's 1-second precision. A new phone therefore
does not replay the 30 days kept for its user; signing back in on the
same phone keeps the stored pointer, so what arrived while it was
logged out still comes. To be revisited with end-to-end encryption.

**When the client calls it** (client-driven, not server-driven):
1. App start, when a session restores with a signed-in user
   (`main.dart` ~L87) — picks up anything queued since the last run.
   On Android the first page is asked for before Flutter starts
   (`NativeWake.fetch`); the app then asks once more, since a socket
   that came up meanwhile holds back what came after that page.
2. Immediately after login, once the inbound receiver is rebuilt for
   the new user (`main.dart` ~L202).
3. On every WS reconnect (`main.dart` ~L273, ~L287), including the
   ntfy-wake-triggered reconnect (§12.3).
4. Back on screen with the socket down, without waiting for it.

**Failure handling:** a non-2xx or transport failure ends the loop
with the pointer where it was. Nothing is lost: the timeline keeps
every frame, and the next natural trigger (next reconnect, next app
start, next wake) pulls from the same pointer.

**Overflow:** a device away longer than the 30-day retention (§19
decision 1) gets what remains; the client cannot detect the gap from
this response alone.

---

## 11. REST writes (server-state mutations)

REST writes are the second arm of the sync surface. They share the
client-side outbound queue with WS envelopes and are dispatched
through a parallel transport adapter.

### 11.1 Endpoints

| Endpoint | Method | Effect | Fanout? |
|---|---|---|---|
| `/v3.0/channels` | POST | Create channel | yes (§10.2) |
| `/v3.0/channels/<id>` | PATCH | Edit channel name/avatar | yes |
| `/v3.0/channels/<id>` | DELETE | Delete channel (owner only) | yes |
| `/v3.0/channels/<id>/members` | POST | Add members | yes |
| `/v3.0/channels/<id>/members/<user_id>` | DELETE | Remove member | yes |
| `/v3.0/users/me` | PATCH | Edit own profile (incl username) | yes |
| `/v3.0/push/topic` | POST | Register/replace the Web Push endpoint | no |

REST READS (no queue, no fanout): `/v3.0/users/me` GET,
`/v3.0/users/<id>` GET, `/v3.0/contacts/lookup` POST. Auth endpoints
(`/v3.0/auth/...`) are session-management, not in the queue.

### 11.2 Request shape

All REST writes carry these standard fields in the body:

```json
{
  "op_id": "01f00000-7000-8000-8abc-...",
  ... endpoint-specific fields ...
}
```

| Field | Type | Required | Notes |
|---|---|---|---|
| `op_id` | string (UUIDv7) | yes | Dedup key. Same enforcement as WS envelopes (§7.1, prefix bits per §3). |

`resource_seq` is retired (§6) and `client_timestamp_ms` too (decision
218: the `op_id` carries the client's clock); clients send neither.

Endpoint-specific fields are documented per endpoint in
AUTH_CONTRACT.md (auth, profile, push) and in this section (channel
ops below).

### 11.3 Channel CRUD endpoints

#### DM channels are derived, never created

A DM has no channel record anywhere on the server. Its id is a pure
function of the pair:

```
dm_chan(a, b) = "d" + sha256_hex(min(a,b) || 0x00 || max(a,b))[0:31]
```

`a` and `b` are the two 9-lowercase-hex `user_id`s compared as ASCII
byte strings; the result matches `^d[0-9a-f]{31}$` exactly — 32
characters, lowercase hex, no dashes. That full shape, not the `d`
prefix, is the test for "is this a DM": a group id is a dashed UUID,
so the dash at index 8 keeps the two id spaces provably disjoint even
for the ~1/16 of UUIDs that begin with `d`. Both clients compute it
offline, identically, with no
coordination — which is the whole point: two people who open the same
chat while both offline address the same channel, so there is no
winner, no loser, no fold, no merge, no id remap and no re-sequencing.

Every envelope on a `d`-prefixed channel carries `peer` (field 7 of
`Envelope`, `proto/v3-envelope.proto`) naming the other participant.
In place of the membership lookup it does for a group, the server:

1. rejects a missing or malformed `peer` with `validation_failed`;
2. rejects `dm_chan(session.user_id, peer) != channel_id` with
   `forbidden`;
3. otherwise delivers to `{peer, sender}` — expanded to devices and
   minus the **sending device**, per §10.3, so the sender's own other
   devices receive it and the sending one does not. At `max_devices =
   1` that is indistinguishable from delivering to `{peer}`.

A third party cannot send on, create, or reserve someone else's DM id,
because they cannot produce a `peer` that derives to it from their own
authenticated `user_id`. Squatting the id space is not merely
detected, it is unrepresentable — there is nothing to pre-create.

DM ids are not UUIDv7, so the §3 creator-user_id-bits rule does not
apply to them: a DM has no creator, and the derivation check is
strictly stronger than the bits check it replaces. The rule stays on
`op_id` and on group `channel_id`s.

Consequences, stated:

- `POST /v3.0/channels` takes groups only (below).
- `GET /v3.0/channels` returns groups only. A DM has no row to list,
  so a fresh install cannot enumerate past DMs; it learns a DM when
  the peer next sends, or when the user opens it again, which derives
  the same id. The messages were gone either way (§15.6). Clients
  therefore drive the chat list entirely from local state and must
  degrade to an empty list rather than a spinner.
- There is no `ChannelCreated` (§10.2) for a DM. The first envelope on
  a derived id is the introduction; recipients materialize the channel
  from it after checking the id derives from themselves and the
  sender (the `op_id`'s user bits; decision 218: the id itself is
  never sent, both ends derive it).
- `ProfileEdited` / `UsernameChanged` (§10.2) reach group co-members
  only — the server has no DM row telling it two users are in contact,
  so a DM-only peer's name, handle and avatar would otherwise go stale
  forever. Clients MUST refresh a DM peer's profile on demand instead
  (`GET /v3.0/users/{user_id}`, §7.5 of `AUTH_CONTRACT.md`); the v3.0
  client does it when the chat screen opens.

#### `POST /v3.0/channels`

Create a group.

**Headers:** `Authorization: Bearer <accesskey>`
**Body:**
```json
{
  "op_id": "...",
  "channel_id": "01efabcd-7000-8000-8abc-...",
  "kind": "group",
  "name": "Weekend Trip",
  "avatar_url": null,
  "members": ["a0b1c2d3e", "b1c2d3e4f", "c2d3e4f5a"]
}
```

| Field | Constraint |
|---|---|
| `channel_id` | Client-generated UUIDv7. Must embed authenticated user's user_id bits per §3. |
| `kind` | `"group"`. The only value: a DM is derived, not created (above), so `"one_to_one"` is `validation_failed`. |
| `name` | Required. |
| `members` | List of `user_id` (9 hex chars). Creator MUST be included; server validates membership against the authenticated user. |

**Success 201:**
```json
{
  "channel_id": "01efabcd-...",
  "created_at": 1744675200123
}
```

**Errors:** `forbidden` (authenticated user not in `members`),
`resource_id_taken` (collision),
`validation_failed`, `prefix_mismatch`, `rate_limited`.

#### `POST /v3.0/channels/<channel_id>/members`

Add members.

**Body:**
```json
{
  "op_id": "...",
  "members": ["e4f5a6b7c", "f5a6b7c8d"]
}
```

**Success 200:**
```json
{ "member_count": 12 }
```

**Errors:** `forbidden` (not owner/admin), `precondition_failed`
(group cap exceeded), `not_found` (channel doesn't exist),
`validation_failed`, `rate_limited`.

#### `DELETE /v3.0/channels/<channel_id>/members/<user_id>`

Remove a member.

**Body:**
```json
{
  "op_id": "..."
}
```

**Success 200:**
```json
{ "member_count": 11 }
```

**Errors:** `forbidden`, `not_found`, `rate_limited`.

#### `PATCH /v3.0/channels/<channel_id>`

Edit channel metadata.

**Body:**
```json
{
  "op_id": "...",
  "name": "Weekend Trip 2.0",
  "avatar_url": null
}
```

**Success 200:** echoes the updated channel.

**Errors:** `forbidden`, `not_found`, `gone`, `validation_failed`,
`rate_limited`.

#### `DELETE /v3.0/channels/<channel_id>`

Delete a channel (owner only).

**Body:**
```json
{
  "op_id": "..."
}
```

**Success 204:** no body.

**Errors:** `forbidden`, `not_found`, `rate_limited`.

#### `GET /v3.0/channels` and `GET /v3.0/channels/<channel_id>`

The caller's groups (a list), or one group the caller is in.

**Success 200** (one element of the list):
```json
{
  "channel_id": "01efabcd-...",
  "kind": "group",
  "name": "Weekend Trip",
  "avatar_url": null,
  "members": ["a0b1c2d3e", "b1c2d3e4f"],
  "roles": { "a0b1c2d3e": "owner", "b1c2d3e4f": "member" },
  "created_at": 1744675200123
}
```

`roles` maps every member to `owner`, `admin` or `member`, so a client
that learns of a group from a `ChannelMemberAdded` naming itself (it
has no `ChannelCreated` for it), or a reinstalled one (§15.6), can
build the roster with its roles.

**Errors:** `not_found` (no such group, or the caller is not in it).

### 11.4 Profile, push, auth endpoints

See `AUTH_CONTRACT.md`. The wire shape there
is canonical; this doc adds the `op_id` field to the documented
bodies for queue compatibility.

For `PATCH /v3.0/users/me` and `POST /v3.0/push/topic`, the client's
scheduling `resource_id` (§6) is the authenticated user's own
`user_id`.

### 11.5 REST batching

REST writes are NOT batched in v3.0 — one HTTP request per op. The
WS path uses `EnvelopeBatch` precisely because chat-content
throughput justifies it; REST writes are infrequent enough (channel
edits, member changes, profile updates) that per-request HTTP
overhead is acceptable. Revisit if telemetry shows otherwise.

### 11.6 Background drain

When the WS connection is unavailable (app backgrounded, network
flapping), the scheduler dispatches REST writes in the background
exactly the same way. Chat content waits for the socket while the app
runs; an engine with no socket (a push wake, the queued-send job)
sends it over `POST /wss/ops` (§5.11) instead. A scheduler that starts
with ops still in flight (sent by a process that has since died) sends
them again at once; the dedup window answers with the stored ack.

---

## 12. Push notification path

Push is **independent of the sync wire**. UnifiedPush + Web Push per
`V3_ARCHITECTURE.md` decision 6 and AUTH_CONTRACT §5.

### 12.1 Wake notification

The server MUST publish a minimal wake notification to the device's
registered Web Push endpoint (AUTH_CONTRACT §5) when it stores an
envelope for a device:

- that has no active WS connection;
- whose app said it is off screen (§22), connected or not: Android
  cuts or freezes its socket within seconds. The envelope is still
  pushed into the socket, which may be alive;
- that does not answer (a pong or any frame) within 3 s of the push:
  the server pings after pushing, rather than waiting for the keepalive
  (§5.9) to give up 30 to 60 s later;
- whose socket dies without a close frame (§5.9, or the app was killed)
  after a push that no pong has confirmed and no wake has covered.

A close the client sent itself needs no wake: it pulls from its pointer
when it comes back.

- Only for an envelope without the SILENT bit (decisions 212, 215,
  218, 220; `flags`, §5.4). The sender sets it on whatever shows no
  notification: the app on MUTATION, RECEIPT and KEY, the server on its
  own EVENT; a MESSAGE or RESEND (a phone asking for a re-send, which
  needs its sender awake) goes without it. A new kind of frame needs no
  server change. A push service downgrades an app whose high-priority
  wakes end without a notification. SILENT frames reach an offline
  device on its next pull.
- Plaintext `{"t":"wake"}`, encrypted to the device (RFC 8291) and
  signed with the server's VAPID key (RFC 8292). MUST NOT contain
  message content.
- The push itself carries no title or text. The client pulls, then
  renders its notifications on the phone from the local store: one per
  chat with unread messages from others, worded like the chat list,
  skipping chats the user muted (mute is device-local, so only the
  client can apply it). A generic "New activity" is kept only for a
  wake whose pull failed or brought nothing the client can show; a
  wake that brought only receipts, the user's own echoes or muted
  chats shows nothing. Nothing is shown while the app is on screen.
  A chat's notification shows the sender's (or group's) photo when the
  phone already has it, never waiting on a download, and offers Mark
  as read and Reply. A Reply is an ordinary message in the outbound
  queue; with the app closed it goes over `POST /wss/ops` (§5.11), as
  every background send does.

Rationale: the push service (ntfy, FCM, …) only relays; even
encrypted, a wake-only payload means a compromised or curious push
service learns nothing but timing. The client reconnects WS and
pulls its timeline (§10.6), which carries the full payload.

Coalescing: if multiple envelopes are enqueued in quick succession,
the server MAY debounce the publish (no more than one wake per half
second per recipient; per 5 seconds for an app build before 107, which
spends 9 s on each wake). A wake the window holds back is sent when
it ends, never dropped: the phone may have pulled before that
envelope was queued (a read receipt wakes it, the reply follows a
second later), and with the app killed nothing else fetches it.

### 12.2 Endpoint registration

`GET /v3.0/push/vapid` then `POST /v3.0/push/topic` per AUTH_CONTRACT
§5. The endpoint is keyed by `(user_id, deviceId)`.

### 12.3 Client reconnect flow

The distributor (ntfy app, FCM via the embedded distributor, …)
receives the wake → delivers it to Vartalap → the UnifiedPush
connector decrypts it → Vartalap pulls (§10.6, from the device's
pointer) and, if the app itself is running, reopens its WS. A
background engine started only to handle the wake never opens a WS:
it would outlive the wake and fight the app's socket, since the server
keeps one per device. That engine sends instead over `POST /wss/ops`
(§5.11): the delivery receipts for what it pulled, and whatever else
was queued. No client-initiated request to the push service other
than registration.

On Android a wake that finds no engine running needs none: Kotlin
(`NativeWake.kt`) and the Rust core (`packages/vartalap_core`,
`core/src/wake.rs`) pull, store, send the receipts in one `POST
/wss/ops` and post the notifications, and the server sees the same
requests. An engine is started after all for what only the app can do:
turning its live location on or off (§21), asking for its own lost
messages (§28), claiming keys for someone it has no session with, an op
the server refused, and after any fault. Such an op is left as new, so
the engine's pull finds it.

Push is the fast path, not the only one: the app also pulls from a
periodic background job, every 15 minutes while push is off or failing
and hourly behind working push, in case it quietly stops (a killed
distributor). Same pull, same notifications, then the queued sends.
Android stretches that interval while the phone sleeps unless the app
is left out of battery optimization, which the app asks for.

---

## 13. WebSocket re-authentication

Accesskeys have a TTL (AUTH_CONTRACT §4.1: 30 days). The client
proactively refreshes at < 48 hours per AUTH_CONTRACT §4.1.

### 13.1 Mid-connection expiry

If the server detects an expired accesskey during op processing:
1. Server MUST emit `WS_REAUTH_REQUIRED`.
2. Server MUST close the connection with WS close code **4001**
   (`accesskey_expired`).
3. Ops already accepted before expiry MAY have been processed
   partially. Server MUST NOT roll back accepted ops.

### 13.2 Mid-connection revocation

If the accesskey is revoked while the connection is open
(`POST /v3.0/auth/session/revoke` from another client, or
operator action):
1. Server MUST emit `WS_REAUTH_REQUIRED`.
2. Server MUST close with WS close code **4002** (`session_revoked`).

### 13.3 Client response

On `WS_REAUTH_REQUIRED` or 4001/4002 close:
1. Scheduler pauses (Flow A stops dispatching).
2. Client triggers accesskey refresh per AUTH_CONTRACT §4.3 (4001)
   or returns user to login (4002).
3. On 4001 success, reconnect WS with new accesskey per §5.2; on
   4002, clear local credentials.
4. After WS reconnect, the pull runs (§10.6), then the scheduler
   resumes.

In-flight ops with no ACK at disconnect are handled by Flow C
timeout sweep (`SPIKE_B_SYNC.md` §5). Dedup by `op_id` (§7: the
server's best-effort cache, then each recipient's `op_id_seen`)
ensures a server-processed op is not applied twice on retry.

### 13.4 Proactive refresh

Per AUTH_CONTRACT §4.1: refresh when < 48 hours remain. Refresh on
foreground transition, scheduler startup, daily timer. Refresh MUST
NOT force a WS reconnect — current connection keeps its old
accesskey until expiry; new accesskey is used on next reconnect.

---

## 14. Rate limits

### 14.1 WS sync envelope limits

Enforced server-side per user, across all WS connections:

| Scope | Limit | Window |
|---|---|---|
| Per-user sustained | 30 envelopes/sec | rolling 1s |
| Per-user burst | 100 envelopes/sec | rolling 10s |
| Per-IP sustained | 100 envelopes/sec | rolling 1s |

### 14.2 REST write limits

Enforced server-side per user, per endpoint family:

| Endpoint family | Limit | Window |
|---|---|---|
| Channel writes (create/edit/delete/members) | 60/min | rolling 60s |
| Profile writes (`PATCH /users/me` non-username) | 50/hour | per AUTH_CONTRACT §10.6 |
| Username changes | 1/90 days | per AUTH_CONTRACT §10.6 |
| Push topic registration | 20/hour | rolling 60min |

### 14.3 Read limits (informational)

GET endpoints have looser limits, documented in AUTH_CONTRACT
(contact lookup §7.4). Reads do not go through the outbound queue.

### 14.4 Enforcement

On breach: `AckPermanent { reason: "rate_limited", retry_after_ms:
<ms> }` (WS) or HTTP 429 with the same envelope (REST). Client
honors `retry_after_ms` via the scheduler's backoff
(`SPIKE_B_SYNC.md` §6). Client MUST NOT treat `rate_limited` as
terminal — the op re-enters the dispatchable pool after the delay.

Rate-limit counters are a best-effort server cache (§2): a restart may
reset them, which only ever errs towards letting an op through.

---

## 15. Failure recovery scenarios

Each describes a realistic failure; what the client does; what the
server does; what guarantees hold.

### 15.1 Client restart with `in_flight` ops

Scenario: app killed after dispatch, before ACK / HTTP response.
- Client: on restart, `outbound_ops` rows with `status = in_flight`
  and old `dispatched_at` are picked up by Flow C timeout sweep
  (`SPIKE_B_SYNC.md` §5), transitioned to `retrying`,
  re-dispatched. Transport adapter re-selects (WS if connected,
  REST otherwise).
- Server: retry arrives with same `op_id`. Dedup window (§7.1)
  returns the stored outcome OR processes normally if outside the
  window (in which case application-layer idempotency holds).
- No protocol action needed.

### 15.2 Server restart with pending ACKs / responses

Scenario: server killed before emitting ACKs / 2xx responses for
ops it accepted (or while they were queued downstream).
- Server: connection-gateway drops connections. Durable state
  survives in MongoDB (timeline, channels, profiles); the
  best-effort cache (dedup window, rate limits) may not, which costs
  at most a re-fanout that recipients dedup (§7.2).
- Client: WS disconnect detected, Flow C times out in-flight ops,
  re-dispatches. REST in-flight ops time out per the HTTP client
  timeout, also re-dispatch.
- Server on retry: dedup hits where the op made it far enough
  pre-crash; otherwise re-processes with idempotency safety.

### 15.3 Network partition mid-batch

Scenario: WS send succeeded, some ACKs received, then connection
drops.
- Client: ACKed ops are deleted from `outbound_ops`; remaining stay
  `in_flight` until Flow C times them out.
- Server: no action needed.
- On reconnect: remaining ops re-dispatch. Dedup hits for any the
  server processed during the partition.

### 15.4 Accesskey expires mid-batch

Scenario: accesskey expires after some ops processed but before
others.
- Server: emits success / transient / permanent ACKs (or HTTP) for
  ops processed before expiry detection; emits `auth_failure` /
  HTTP 401 for ops after; sends `WS_REAUTH_REQUIRED` and closes
  (WS) or returns 401 (REST).
- Client: handles per-op outcomes normally; for `auth_failure`
  ops, pauses scheduler, refreshes accesskey, resumes, retries.
  Dedup handles any ops the server may have processed after
  emitting `auth_failure`.

### 15.4a Client dies between receiving and storing

Scenario: a push arrives (live or pulled) and the app is killed, or
its database write fails, before the envelope is stored.
- Client: its pointer never moved past the envelope (§10.5 step 4).
- Server: the envelope is still on the timeline. If the socket died
  under an unconfirmed push, the device gets a wake (§12.1).
- On the next pull (app start, reconnect, wake) it comes back and is
  stored; dedup (§7.2) covers the case where it was stored after all.

### 15.4b Server restarts

Scenario: the server process is restarted or redeployed.
- An op the server had not acked is retried by the sender (§15.2).
- An op it had acked is on the timeline (§10.3 step 2), and a device
  pulls it from its own pointer. Which devices a user has comes from
  the stored sessions, logged-out ones included for the retention, so
  a restart forgets none.

### 15.5 User logs in on a different device (v3.1)

Out of scope for v3.0 (single-device). Documented as a known
limitation.

### 15.6 User clears local data / reinstalls

Scenario: user deletes app data or reinstalls.
- Client: local event log and `outbound_ops` are gone. User re-runs
  OTP, gets new accesskey. `user_id` is the same (per AUTH_CONTRACT
  §2; the prefix is bound to the account, not the install — re-OTP
  on the same phone resolves to the same `user_id`).
- Server: keeps the timeline for 30 days, but the fresh install's
  pointer starts at its sign-in time (§10.6), so nothing from before
  the reinstall is replayed. Messages from before the wipe are gone
  on this device.
- Channel list: groups come back from `GET /v3.0/channels`. DMs do
  not — a DM has no server-side row to list (§11.3), so a fresh
  install starts with no DM chats at all. Each one reappears the
  moment the peer sends, or the moment the user opens it again, which
  derives the same id. The messages in it were lost either way.
- User impact: message history is lost, and so is the *list* of past
  DMs. Warned on the v3 first-launch consent screen (V3_ARCHITECTURE
  release model). The chat list must render empty, not spin.

### 15.7 Server rejects a REST write mid-cascade

Scenario: a REST `add_members` is rejected after the client already
queued WS chat-content envelopes for that channel.
- Server: returns `forbidden` (or `not_found`) on `add_members`.
  The WS envelopes the client already queued are unaffected at the
  server level (they target an existing channel; sender is still a
  member).
- Client: rolls back the rejected op only. With no server sequence
  there is no gap for later ops to trip over, so the ops queued behind
  it on `resource_id=A` are dispatched and judged on their own; a
  `send_message` to A succeeds while the sender is still a member.

### 15.8 Away past the retention

Scenario: a device offline longer than the 30-day retention.
- Server: the timeline keeps 30 days (§10.6), with no per-user cap.
- Client: on reconnect, pulls from its pointer, page by page. Away
  longer than 30 days, it gets what remains and does NOT know what
  aged out. The chat shows a gap.
- v3.0: known limitation. v3.1 plans a resync path.

### 15.9 Chat payload from a buggy / malicious sender

Scenario: a sender emits `TYPE_MESSAGE_DELETE` for a message they
did not author.
- Server: validates routing (sender is channel member, prefix
  matches, schema valid). Sends Ack success.
- Recipients: decode payload, run §6a.4 gate, drop silently.
- Sender: sees their own optimistic tombstone stay applied locally
  (no rollback signal). No effect on other recipients' views.
- Per §6a.5 this is the intended graceful degradation.

---

## 16. Server-side state and statelessness

The chat-server maintains the following state. Everything NOT in
this list is the client's problem — ordering included: the server is
stateless about it (§6).

| State | Service | Storage | TTL / Bound |
|---|---|---|---|
| User profile (incl. nullable username) | profile-ms | MongoDB (authDB) | forever (until account deletion) |
| Channel metadata | channel-ms | MongoDB | forever |
| Channel membership | channel-ms | MongoDB | forever |
| Active WS connections | connection-gateway | in-memory + Redis pubsub | connection lifetime |
| Undelivered queue | delivery-manager | MongoDB (durable) | 30 days rolling per user |
| Dedup window (WS + REST) | profile-ms | best-effort cache (in-process or Redis) | 10k entries per user, 7 days rolling; may be lost on restart |
| Rate-limit counters | each service enforcing a §14 limit | best-effort cache (in-process or Redis) | the limit window; may be lost on restart |
| Web Push endpoint registrations (`endpoint`, `p256dh`, `auth`) | notification-ms (new) | MongoDB, keyed by `(user_id, deviceId)` | until logout, replacement, or a 404/410 from the push service |
| OTP sessions | profile-ms | MongoDB (authDB) | 1h post-expiry |
| Accesskey → user_id mapping | profile-ms | in-memory cache + MongoDB | accesskey lifetime |
| Refresh tokens | profile-ms | MongoDB | 90 days |
| Tombstones (deleted accounts) | profile-ms | MongoDB | forever (`(user_id, username?)` reserved) |

**NO message history. NO long-term event log. NO per-message
projection state. NO chat-payload interpretation.** The server is a
typed envelope router. This is load-bearing: it makes the client's
offline-first design work, makes server costs scale with active-user
count rather than message count, and makes new chat features
deployable without server changes.

**Compliance check for server engineers.** If implementing this
spec leads you to reach for "let me just parse the payload to
help recipients" or "let me just store the last N messages per
channel," stop and re-read V3_ARCHITECTURE.md decision 3 and §6a
of this doc. The chat-server is opaque to chat semantics. That is
the point.

---

## 17. Cross-references

- **`proto/v3-envelope.proto`** — server's wire
  schema. Canonical source for `Envelope`, `Ack`, `WsEnvelope`,
  `WsType`, `AckOutcome`.
- **`proto/v3-chat-payload.proto`** — reference
  client-to-client payload schema. NOT imported by the server.
- **`AUTH_CONTRACT.md`** — accesskey shape,
  OTP endpoints, profile/push/contacts/account-delete REST
  endpoints, error envelope shape, rate limits.
- **`docs/V3_ARCHITECTURE.md`** — load-bearing decisions (offline-
  first, per-resource ordering, ntfy push, auth contract, opaque-
  payload model, idempotency, tombstones).
- **`docs/SPIKE_B_SYNC.md`** — client scheduler architecture,
  `outbound_ops` table (now with transport discriminator), Flow
  A/B/C, batching, backoff, retry limits, dead-letter, transport
  adapters for WS and REST.
- **`docs/SPIKE_A_LOCAL_STORE.md`** — `events` table, projections,
  `op_id_seen` client-side dedup table.

---

## 18. Open items deferred to v3.1

- **Multi-device.** v3.0 = one active phone per user (decision 183): a login
  signs the account's other phones out (AUTH_CONTRACT §3.2). Sessions,
  delivery, `sender_device_id` and E2EE keys stay keyed by user/device so
  linked devices can come later with device approval.
- **End-to-end encryption is a v3 launch requirement (2026-10-20), not a
  deferred v4 feature,** and is implemented (§6a.7): Signal sessions for 1:1,
  Sender Keys for groups (one stored ciphertext per group op), encrypted
  attachments, WhatsApp-style security codes and re-sends.
- **Full resync after long offline (> 30 days).** Currently no
  recovery path for lost fanout frames beyond the timeline retention.
- **Stateless WS authentication via signed token (JWT).** Considered
  and rejected for v3.0 (see AUTH_CONTRACT §15).
- **Presence (online / last-seen).** Deferred per V3_ARCHITECTURE
  out-of-scope. Receipts and typing indicators are NOT in this list:
  delivery and read receipts ship in v3.0 as client-to-client
  `ChatPayload{TYPE_DELIVERY_RECEIPT}` / `{TYPE_READ_RECEIPT}` up-to
  markers (v3-chat-payload.proto; the recipient's device sends the
  delivery one once per burst of stored messages), and typing as an
  ephemeral `ChatPayload{TYPE_TYPING}`; see §10.2.
- **Per-op priority / QoS hints.** All ops processed at the same
  priority.
- **Server-side payload introspection for moderation / spam.**
  Server does not parse payloads, so cannot moderate by content.
  v4+ topic — likely requires a separate moderation service that
  receives a copy of relevant payloads with explicit scope.
- **Unified WS transport via system-channel message bus.** v3.0
  has two transports (WS for chat content, REST for server-state
  mutations). A v3.1 evolution collapses to one WS transport: REST
  writes become envelopes targeting a reserved `channel_id =
  "system"`. Connection-gateway publishes these to a NATS/Kafka
  topic that a new system-consumer service drains, dispatching to
  channel-ms / profile-ms / notification-ms via the same internal
  APIs the REST endpoints use today. ACKs flow back via a reply
  topic; fanout for affected recipients reuses the existing
  delivery-manager path. Client benefits: single transport, single
  connection, single dispatch path, simpler scheduler. Server
  benefits: connection-gateway stays pure opaque routing;
  system-consumer scales and fails independently; NATS/Kafka
  provides natural backpressure. Open items for v3.1 design:
  `proto/v3-system-ops.proto` payload schema (the system consumer
  DOES parse these, unlike chat payloads); auth-refresh bootstrap
  (refresh still needs REST to exist pre-WS-handshake); coupling
  of background-drain reliability to WS availability. v3.0 ships
  the dual-transport model documented in this file; v3.1 migrates
  without breaking the wire (REST endpoints keep working during
  the transition).

---

## 19. Decisions locked in this doc

| # | Decision | Value | Rationale |
|---|---|---|---|
| 1 | Timeline retention | 30 days, or the envelope's shorter `ttl_sec` | Vacation/device-replacement coverage; bounded storage. Nothing is removed on read. |
| 2 | Max timeline per user | none (was 10,000 frames) | Stored once per envelope, read through an index; retention bounds it. Pages of 500. |
| 3 | Server dedup window | 10,000 op_ids per user, 7 days rolling | A week of heavy use; idempotency handles overflow. |
| 4 | WS sync rate limit | 30 env/sec sustained, 100 env/sec burst per user | Drain bursts; abuse cap. |
| 5 | Proactive accesskey refresh | < 48 hours TTL remaining | Foreground refresh; avoids surprise reauth. |
| 6 | WS close codes | 4001 (expired), 4002 (revoked), 4003 (rebind invalidation, AUTH_CONTRACT §6.5) | Application-defined range. |
| 7 | Max WS batch | 20 envelopes per WS_OP frame | Matches `MAX_BATCH_SIZE` (`SPIKE_B_SYNC.md` §5a). |
| 8 | WS subprotocol auth | `accesskey.<uuid>` via `Sec-WebSocket-Protocol` | Pre-upgrade validation; one round trip. |
| 9 | Two-transport split | WS = opaque payload routing, REST = server-state mutations | Server stays simple; client offline-first; chat features evolve without server changes. |
| 10 | Single outbound queue across transports | `outbound_ops` includes WS envelopes AND mutating REST writes | Uniform retry, dedup, ordering; offline-first survives for both. |
| 11 | Reads not queued | GET / contact-lookup / auth endpoints block on network | Reads have no offline semantics; nothing to retry idempotently. |
| 12 | REST writes produce WS fanout | Server emits `ServerEventPayload` envelopes to affected members | Bridges the two transports; recipients see one stream regardless of sender's transport. |
| 13 | Server never parses chat payload | `Envelope.payload` is opaque bytes | Server stays simple; recipient enforces authorship/existence; new chat types add no server cost. |
| 14 | Recipient-enforced authorization | Chat-content authorship, message existence, reaction state checked client-side from local event log | Server has no state to enforce against; recipient's local log is authoritative. |
| 15 | First-byte payload discrimination | `payload[0] == 0x53` → `ServerEventPayload`; otherwise `ChatPayload` | Lets server-emitted envelopes share the same `Envelope` proto without needing a separate WsType. |
| 16 | Ordering is client-side | Clients order by `(server_timestamp_ms, op_id)`; no `resource_seq`, no `delivery_sequence`, no `out_of_order`; early ops wait for their message (§6b) | Server stays stateless (DECISIONS 127): nothing to lose on a restart, nothing to reset. |

---

## 20. Message features (decision 222)

Client-only rules over the existing payload: the server relays them
like any other op and knows nothing of them.

### 20.1 Delete for everyone within 5 minutes; delete for me

A `TYPE_MESSAGE_DELETE` counts only if it was made within 5 minutes of
the message being sent. "Made" is the delete op's UUIDv7 time (for a
re-send, decision 188, the op it stands for); "sent" is the message's
`server_timestamp_ms`. A receiving phone applies a delete iff

    made - sent <= 5 min + 1 min grace

and otherwise drops it silently (still recording `op_id_seen`). The
delete's own server time plays no part, so a delete pressed at 4:59
while offline still works when it arrives hours later.

The sender offers "Delete for everyone" only on its own, not deleted
messages that are either not acknowledged yet (no server time: the
delete always counts, being made before the stamp) or acknowledged less
than 5 minutes ago by its own clock. Both sides compare the same two
numbers, the sender's clock against the server's stamp, so a sender
whose clock runs off the server's only shifts its own window; the grace
covers a dialog left open and the 5-second Undo (§9): a delete
committed after its Undo window (the app was killed during it) carries
the window's end in its op id, not the commit time.

"Delete for me" removes messages from this phone only, any message, any
age; nothing is sent.

### 20.2 Edit history

No wire change: every phone keeps, from the `TYPE_MESSAGE_UPDATE`s it
already sends and receives, each body an edit replaced and when that
body was written (store table `message_versions`, schema v8). Tapping
"edited" on a bubble lists them, newest first. An update stamped
earlier than the message's last applied edit (they arrived out of
order) only joins the history; the body stays the newer one. A delete
for everyone takes the history with it. Edits stay unlimited in time.

### 20.3 Timed messages

A `TYPE_MESSAGE_CREATE` may carry `timer_sec` (ChatPayload field 70):
1 minute, 5 minutes, 1 hour or 1 day in the composer. Its expiry is
`server_timestamp_ms + timer_sec * 1000`, the same on both phones; the
sender's copy starts counting when its ACK brings the stamp.

- The envelope's `ttl_sec` is set to the same value (and the seal's
  authenticated context binds it, §6a.7), so the server drops a copy
  still undelivered when it expires (`expiryOf`); no server change.
- Each phone deletes the message at its expiry (a timer armed for the
  next one while the app runs, a sweep at every account open), with its
  reactions and versions; an unread one stops counting as unread. One
  that arrives already expired is never stored. Edits, reactions and
  deletes for it are ignored once it has expired, even before the sweep
  ran; a reply quoting it finds nothing to quote.
- A notification showing a timed line is posted with Android's
  `timeoutAfter` at the earliest such expiry, so it leaves the shade on
  time even with the app dead (taking the chat's other lines with it).
- The sender's re-send log (decision 188) refuses and drops a timed
  message past its expiry.

### 20.4 Secure messages

A `TYPE_MESSAGE_CREATE` with `content_type =
"application/x-vartalap-secure"`, no `body`, and the secret sealed on its
own in `secure_box` (ChatPayload field 71):

    version (1) | unlock (1 screen lock, 2 password) | salt (16 bytes,
    password only) | nonce (12) | ChaCha20-Poly1305 ciphertext + tag (16)

The bytes before the nonce are the AEAD's associated data. The box is one
unit: a forward (not built yet) copies it unchanged, and a traceability
hash (not built yet) is taken over it rather than over the readable text;
its fresh random key or random salt keeps that hash from being guessed
back from the text (decision 222).

- **Unlock 1, screen lock (the default).** A fresh random 32-byte key,
  sent as `secure_key` (field 72) inside the end-to-end encrypted payload.
  The app shows the secret only after the phone's own screen lock:
  Android's BiometricPrompt allowing the device credential (fingerprint,
  face, PIN, pattern; Android 10+), the confirm-credential screen on
  Android 7 to 9 (channel `vartalap/secure`, `SecureScreen.kt`, framework
  APIs only).
- **Unlock 2, password.** The key is Argon2id(password, salt; 16 MiB, 3
  passes, 1 lane, 32 bytes), never sent; the sender passes the password
  on another way. A forgotten password cannot be recovered.
- A phone with no screen lock: as receiver it asks its user to set one
  (opening Security settings) before an unlock-1 secret shows; as sender
  it offers unlock 2 only, since its user could not open their own copy.
- Revealed for 30 seconds with screenshots and recording blocked
  (`FLAG_SECURE`); Copy clears the clipboard 60 seconds later. Never in a
  notification, the chat list or a reply quote ("🔒 Secure message"), never
  found by search (the secret is never in `body`). Not editable. Combines with
  `timer_sec` (§20.3).
- Each phone keeps the box and key in `messages.secure` (schema v11); a
  delete for everyone clears it.
- **Title (optional, `secure_title`, field 74).** A label such as
  "Netflix password", at most 60 characters (a receiver cuts a longer
  one), so the receiver knows what it is before opening it. It is not
  sealed in the box: anyone who sees the chat sees it, though it is end
  to end encrypted with the rest of the payload; the composer says
  "Visible without unlocking". It shows on the message's card and as
  "🔒 Netflix password" in the chat list, notifications and reply quotes,
  and in-chat search finds it; the secret still never does. `body` stays
  empty on the wire; each phone keeps the title in `messages.body` (no
  schema change), which is why the previews need nothing new. A forward
  carries it along with the box. Older builds ignore the field and show
  an untitled secure message.

---

## 21. Live location (decision 223)

A user shares where they are, in a 1:1 chat or a group, for 15 minutes,
1 hour or 8 hours (WhatsApp's choices), and can stop early. In a 1:1
chat a contact the user has allowed can turn the user's live location on
and off from their own phone. Client-to-client only: the server relays
and stores as for any envelope; its one addition is the class number.

### 21.1 The share is a message

A share starts as an ordinary `TYPE_MESSAGE_CREATE` (class MESSAGE, so
it wakes and shows a notification, "📍 Live location") with
`content_type = "application/x-vartalap-live-location"` and the share as
JSON in `body`:

| key | | |
|---|---|---|
| `until` | required | when sharing ends, ms since epoch, the sharer's clock |
| `lat`, `lng` | optional | the first position, WGS 84 degrees |
| `acc` | optional | its accuracy, metres |
| `at` | optional | when that position was taken, ms since epoch |
| `by` | optional | the 9-hex user_id of the contact who turned it on (§21.2) |

Each phone keeps the newest position in its own copy of the body, and
adds `end` (ms) when the sharer stopped early. A share is live while it
has no `end` and `until` has not passed; nothing is sent when the time
runs out.

### 21.2 Ops on a share, and the remote control

All ride `Envelope` class 7 LOCATION (`flags` bits 1-4). The sender
decides the wake (decision 220): only the remote on/off wakes.

| `ChatPayloadType` | carries | flags | `ttl_sec` | receiver applies it when |
|---|---|---|---|---|
| 40 `TYPE_LIVE_LOCATION_UPDATE` | `message_id` (the share), `live_location_point` (130) | LOCATION + SILENT | 900 | the share exists in this chat, its author is the sender, it has not ended, and `at_ms` is newer than the position it holds |
| 41 `TYPE_LIVE_LOCATION_STOP` | `message_id` | LOCATION + SILENT | 28800 | as for 40; `end` = the envelope's `server_timestamp_ms` |
| 42 `TYPE_LIVE_LOCATION_CONTROL` | `live_location_duration_sec` (131): on for that long, 0 = off | LOCATION (wakes) | 3600 | a 1:1 chat, and the receiving phone's own setting allows the sender (below) |
| 43 `TYPE_LIVE_LOCATION_PERMISSION` | `live_location_allowed` (132) | LOCATION + SILENT | 0 (30 days) | a 1:1 chat; recorded for the receiver's screens only |

`LiveLocationPoint`: `lat`, `lng` (double), `accuracy_m` (0 = unknown),
`at_ms` (when the sharer's phone took the fix).

A position is kept 15 minutes, so a viewer that was offline gets the
latest few, not hours of them; a stop as long as the longest share.

**Remote on/off.** The permission is the receiving phone's alone: its
user turns on "Let Rahul turn on my live location" in Rahul's chat info
(revocable at any time), and the phone checks that setting on every
CONTROL. The CONTROL frame is never trusted for it, and PERMISSION only
tells Rahul's phone to offer "Turn on" / "Turn off". On an allowed "on",
unless it already shares in that chat, the phone starts a share there
for `min(duration, 8 h)` with `by` = the sender, and always shows its own
ongoing notification ("Rahul turned on your live location", with Stop).
An allowed "off" stops its running shares in that chat. Anything else is
dropped.

### 21.3 Sender rules

- While the phone moves, a position goes out once it has moved 10 m (and
  more than the fix's own accuracy), at most one every 5 s, from a GPS
  fix asked for every 10 s. After 2 minutes without a move the phone
  drops to network location (at most one a minute, only after 50 m)
  until it moves again, and one position every 10 minutes while it
  stays put tells viewers it is still on (decision 318; receivers take
  any cadence). A position still unsent when the next is taken (no
  network) is dropped for it.
- A remote start the phone cannot carry out (no "all the time" location
  access, location off, or Android refusing a background start) is
  stopped again at once (a STOP follows the share), and the phone shows a
  notification asking its user to open the app.
- An UPDATE or STOP that will not decrypt (class LOCATION, SILENT,
  `ttl_sec` > 0) gets no "Waiting for this message" and no re-send
  request (§6a.7): the next position replaces it. Nor does the sender
  keep a position in its re-send log (decision 188), so a request for one
  is not answered.

### 21.4 Server

`FRAME_CLASS.LOCATION = 7` (libs/v3-envelope.js). Nothing else: it
wakes for what is not SILENT and keeps each envelope for its `ttl_sec`,
as for every class. For the invite gate (decision 220): CONTROL and
PERMISSION are 1:1 frames between the two people in the chat; UPDATE and
STOP go wherever their share went.

### 21.5 Android

The positions are sent by a foreground service of type `location`
(`LiveLocationService`, ongoing notification with Stop), so sharing goes
on with the app closed. Positions come from the platform
`LocationManager` (its own fused provider on Android 12+), never Play
services. Permissions: `ACCESS_FINE_LOCATION` (while in use) to share;
for a remote start also `ACCESS_BACKGROUND_LOCATION` ("Allow all the
time"), since the service then starts from a push while the app is in
the background; `FOREGROUND_SERVICE_LOCATION`. Android 12+ allows that
start only after a high-priority FCM message or with the app left out of
battery optimization, which the permission flow asks for.

### 21.6 Location request (decision 289)

Asking someone for their location is an ordinary `TYPE_MESSAGE_CREATE`,
1:1 or group, with `content_type` saying what is asked:
`"application/x-vartalap-location-request"` (where they are now) or
`"application/x-vartalap-live-location-request"` (live). The receiver
reads the type, never the body; the body is plain text for builds that
predate the type, which show it as an ordinary message: "📍 Asked for
your location" / "📍 Asked for your live location".

The receiver's card ("Asha asked for your live location") has one
button, Share location / Share live location, which opens the phone's
own share screens (Attach › Location; for live, its how-long picker), so
what goes out is an ordinary location or live location message, and only
after the receiver confirms. A request never starts anything by itself,
even from a contact allowed to turn live location on (§21.2): that stays
a separate CONTROL, offered in the asker's Request location sheet as
"Turn on Asha's live location" when Asha has allowed it. A request is
not forwardable.

---

## 22. Presence: last seen and online, read receipts and typing (decision 223, track F)

WhatsApp's three privacy controls. Two stay on the phone; one the server
keeps and enforces.

### 22.1 Read receipts and typing (phone only)

Settings › Privacy holds two switches, per phone, both on by default.

- **Read receipts off.** In a 1:1 chat the phone sends a
  `TYPE_DELIVERY_RECEIPT` where it would have sent a `TYPE_READ_RECEIPT`
  (the grey ticks still go), and applies a peer's DM read receipt as
  delivered (WhatsApp: who sends none sees none). Groups keep read
  receipts both ways. Turned back on, the next read receipt covers
  everything before its marker, as ever.
- **Typing indicator off.** No `TYPE_TYPING` frame goes out and none
  shows.

No wire change: the server never sees either switch.

### 22.2 Last seen and online (server)

Each account has `presence` (`PATCH /v3.0/users/me`, AUTH_CONTRACT
§4.5): who sees its last seen and online, `everyone` (the default),
`contacts`, `nobody`, `only` or `except`. The server enforces it;
nothing it may not show ever leaves the server, not even the timing of a
change.

- **By label** (WhatsApp's "Only share with…" and "My contacts
  except…"): `only` shares with the contacts in `presenceUsers`,
  `except` with every contact but them. The phone picks labels and sends
  `{presence, presenceUsers}`: every user id carrying one of them,
  sorted, at most 1,000 (decision 226: the server never sees a label).
  It keeps the picked labels and the last list sent, and sends the list
  again whenever a label's people change (or a send failed: retried on
  the next change or account open). `presenceUsers` comes with `only` /
  `except` only, and a plain setting drops it (`users.presenceUsers`,
  both backends). A new list under the same setting refreshes the
  watchers as a new setting does (§22.3 case 3).

- **Online** is a socket whose app said it is on screen (§22.3). A socket
  alone is not online: the app keeps its socket in the background.
- **Last seen** (`users.lastSeenAt`, both backends) is stamped whenever
  the user comes online or stops being online (the app goes to the
  background, or its last such socket closes). Stamping on the way in too
  keeps a sane value if the server dies while the user is online.
- **Contacts**: the people connected by an accepted invite (§23,
  decision 219); profile-ms asks channel-ms. A block, either way, hides
  presence whatever the setting, and the gateway does not answer a
  presence op about someone who blocked the asker.
- **Reciprocity** (WhatsApp): A sees B's presence only while B shares
  with A and A shares with B. `nobody` sees nobody's; `contacts` sees
  only contacts' (and only those sharing); `only` / `except` see only
  those they share with.

### 22.3 The wire: frame class 8 PRESENCE

Class 8 (`flags` bits 1-4, decision 220) is ephemeral and between a
phone and the server only: never stored, never fanned out, never woken
for. Both directions carry `0x53` + `ServerEventPayload{type: PRESENCE
(50), presence (140)}` (proto/v3-server-event-payload.proto, `Presence`).

**Phone → server, the presence op.** An ephemeral envelope, flags
`(8 << 1) | SILENT` = 17, `peer` = the user whose presence the phone
wants (its own user_id for nobody), payload `0x53` + `Presence{online}`:
whether the app is on screen. The app sends one when a DM opens or
closes, when the app comes on screen or leaves it, and on every
reconnect (a new socket starts not online). A socket watches one user at
most; the next op replaces the watch. Not acked; one sent non-ephemeral
is `validation_failed`; over `POST /wss/ops` (no socket) it does nothing.
The gateway accepts a `0x53` payload only for this class, and only
because it reads it and fans nothing out.

**Server → phone, the PRESENCE frame.** A `WS_PUSH` whose envelope is
ephemeral, flags 17, `op_id` minted with the watched user's bits and
`peer` = the viewer, so it reads as a DM frame from the watched user;
payload `0x53` + `Presence{user_id, online, last_seen_ms}`. Sent:

1. in answer to every presence op that watches someone;
2. whenever the watched user comes online or stops being online, to
   each watcher allowed to see it;
3. once, to a watcher shown something before, when it may no longer see
   (the watched user changed the setting: profile-ms calls the gateway's
   `POST /_internal/presence/refresh`).

A viewer who may not see gets `Presence{user_id}` (online false,
`last_seen_ms` 0: show nothing), and only in cases 1 and 3, never on a
change: its timing would give the change away.

**The header** (WhatsApp): "typing…", else "online", else "last seen
today at 10:42" / "yesterday at …" / a weekday this week / the date,
else nothing.

### 22.4 Load

No fan-out on connect: a change goes only to the sockets watching that
user, at most one watch per socket (the open chat). One profile-ms call
per change (it stamps last seen and filters the watchers) and one per
answer. Internal route: profile-ms `POST /_internal/presence`
`{user_id, viewers, seen}` → `{last_seen_ms, viewers}`; the gateway
reaches it through `--profile-ms-endpoint` (the monolith: itself) and
does no presence without it.

ponytail: the watches and the online state live in the gateway process.
With several gateways a watcher hears only about sockets on its own;
keep them in redis and publish changes the day a second gateway runs.

---

## 23. Invites, blocks and reports (decisions 219-221)

Vartalap is invite-only: no message flows between two people until one
has invited and the other accepted, and a group's newcomer is a member
only once they accept. The server enforces it before it relays.

### 23.1 The gate

Every 1:1 envelope (one naming a `peer`) is checked after the §6a.3
identity checks, by its frame class (`flags` bits 1-4):

1. To oneself: relayed.
2. Class KEY, RECEIPT or RESEND between two people who are both live
   members of some group: relayed. Group keys, group receipts and
   resend requests travel 1:1 between co-members who need not be
   connected (decision 220), and a block does not stop them (a group
   is not affected by a block, as in WhatsApp).
3. The peer blocked the sender: acked `ACK_SUCCESS` with a stamp as
   usual, and relayed nowhere and stored nowhere. The sender cannot
   tell (WhatsApp's single tick).
4. The pair is connected: relayed.
5. Otherwise `ACK_PERMANENT` with reason `not_connected`.

A presence op (class PRESENCE, §22) is the exception to step 5: it is
never refused `not_connected`, so the sender's own on-screen state is
recorded even while it has a chat open with someone not yet connected.
Who may see whom stays profile-ms's `canSee` (a "My contacts" setting
means connections); a block (step 3) still keeps the op from asking
about the blocker.

Group envelopes are not gated: membership (§6a.3) already is, and an
invitee is not a member. Ephemeral envelopes follow the same rules and
are, as always, never acked. The gateway caches a passing answer for the
membership cache's time (30 s), never a refusal, so an accept lets the
next frame through at once and a block takes up to 30 s to apply.

### 23.2 REST (channel-ms, under `/v3.0/channels`)

Not queued: the app calls these directly and shows the answer, since
the user has to see the outcome (an invite past the cap, no network).
All are idempotent; none takes an `op_id`. JSON, snake_case.

| Call | Who | What |
|---|---|---|
| `GET /connections` | anyone | `{connections: [user_id], blocked: [user_id], invites: [{channel_id, from, to, name, created_at}]}`: every pending invite the caller can see, to them (less those from someone they blocked), from them, and in the groups they are in. A 1:1 invite's `channel_id` is the pair's derived DM id; a group invite's is the group's id and carries its `name`. |
| `POST /invites {user_id}` | anyone | Invite to a 1:1 chat. `{state: "sent"}`, or `{state: "connected"}` when they already are, or when `user_id` had invited the caller (inviting back accepts). 429 `invite_limit` past the cap on pending 1:1 invites (default 30, `--invite-pending-max`). An invite to someone who blocked the caller is kept but never shown to them. |
| `POST /{channel_id}/invite/accept` | the invitee | 1:1 (`channel_id` the DM id): `{state: "connected"}`. Group: the caller becomes a member; the answer is the group as `GET /{channel_id}` gives it. Again after it went through: the same answer. 404 `not_found` with no pending invite. |
| `POST /{channel_id}/invite/decline {block?}` | the invitee | `{state: "none"}`. `block: true` also blocks the inviter (Decline & Block). |
| `DELETE /{channel_id}/invites/{user_id}` | the inviter; for a group also its owner and admins | Cancel. `{state: "none"}`; 403 `forbidden` for anyone else. |
| `POST /blocks {user_id}` / `DELETE /blocks/{user_id}` | anyone | Block / unblock. A block keeps the connection: unblocking restores the chat. |
| `POST /reports {user_id, messages?}` | anyone | Report a user, 201. `messages`: up to the chat's last 5, as the reporter's phone shows them (`{author, body, content_type?, sent_at?}`; the server cannot read the chat). Kept 90 days for the operator. "Report and block" is this call and `POST /blocks`. |

Groups: `POST /` and `POST /{channel_id}/members` invite everyone
listed but the creator (each must be a connection of the actor, else
403 `not_connected`); the create answers `members: [creator]` and
`invited`, an add `{member_count, invited}`. A group's view (`GET /`,
`GET /{channel_id}`) lists its pending invitees in `invited`. The group
member cap counts invitees.

### 23.3 Events (`ServerEventPayload`, frame class 9 INVITE)

The actor is in the op_id's user bits, as on every server event. A 1:1
invite event is addressed like a DM (`peer` = its recipient), so the
channel both derive is the pair's DM id; a group's names the group.

| Event | To | Flags |
|---|---|---|
| `INVITE_SENT` (1:1) | the invitee | INVITE, wakes |
| `INVITE_SENT` (group) | the invitees | INVITE, wakes |
| `INVITE_SENT` (group) | the members, for "Invited" in their member list | INVITE + SILENT |
| `INVITE_ANSWERED` accepted (1:1) | the inviter | INVITE + SILENT |
| `INVITE_ANSWERED` declined | the inviter; for a group its members too | INVITE + SILENT |
| `INVITE_ANSWERED` canceled | the invitee; for a group its members too | INVITE + SILENT |
| `CHANNEL_MEMBER_ADDED` (a group accept) | the members and the newcomer, who is its actor and only member | EVENT + SILENT |
| `CHANNEL_DELETED` | members and pending invitees | EVENT + SILENT |

Why a class of its own and not EVENT without SILENT: EVENT is the
server's silent bookkeeping (decision 220); the one server event that
must reach a sleeping phone says why with its class, and a later
priority or retention rule can tell invites apart. The app writes the
invite into its store and notifies from there, like a message.

### 23.4 Migration

Before the gate a 1:1 chat needed no invite. When the server starts with
no connection at all, every pair that has a 1:1 message, edit, delete or
reaction on the timeline (§10.6) counts as connected, once. The timeline
keeps 30 days, so a pair silent for longer invites again.

### 23.5 Account deletion

The account's invites (both ways), connections and blocks (both ways)
go with it. Reports about or by it stay until their 90 days are up.

### 23.6 The timeline

A timeline post (decision 223) reaches only the poster's connections,
less anyone blocked either way: profile-ms asks channel-ms which of the
audience qualify.

## 24. Groups: leaving keeps the chat; profile edits reach connections; report limit (decision 219)

### 24.1 Leaving keeps the chat

A member who leaves, or is removed, keeps the group's chat and its
history on the phone, read only (WhatsApp): the composer is replaced by
"You can't send messages to this group because you're no longer a
member", the chat says "You left" or "Asha removed you", and deleting it
stays the user's choice (Delete chat, local only). Nothing changes on
the wire: the leaver's `DELETE …/members/{self}` is applied locally as a
removal of oneself with its own "You left" line (the fanout skips the
device that acted), and a terminal reject puts the member back. The
group falls out of the Groups list (it lists only groups one is in).

Invited back, the accept's answer (`POST /{channel_id}/invite/accept`,
the group as `GET` gives it) is the roster: the phone keeps the chat it
had and takes the server's members, roles, name and photo. The same
holds for a group `GET /v3.0/channels` lists at login that the phone
holds as left. An owner's Delete group still ends the chat for everyone
(decision 9).

### 24.2 Profile edits reach connections

A `ProfileEdited` or `UsernameChanged` goes to every user sharing a group
with the editor, once, on one of those groups (§10.2), and also to every
connection with no block either way who shares no group with them. Such
a connection's copy is addressed like a 1:1 frame: `peer` is the
recipient and the `op_id` carries the editor's user bits, so the phone
derives the pair's DM id as it does for an invite (§23.3); one envelope
per connection. Class EVENT, SILENT, as before. A block does not keep
the edit from group co-members (a group is not affected by a block).
profile-ms asks channel-ms `POST /_internal/connections/pairs {user_id}`
(no `users`: all of their connections).

### 24.3 Reports are rate limited

`POST /v3.0/channels/reports` takes at most 10 reports a day per
reporter, counted from their first; past it, 429 `rate_limited`. The
app still applies the block of "Report and block" when the report is
refused, and says to try again tomorrow.

---

## 25. Forward, message info and the chat screen's small features (decision 223, wave 2)

Client to client: the server relays these like any other op and needs
no change.

### 25.1 Forward

A forward is a `TYPE_MESSAGE_FORWARD`: a new message (its own
`message_id`, class MESSAGE, so it wakes and notifies like a create) in
the chat it goes to, carrying the forwarded message's content unchanged
and a `ForwardSource`:

- `body`, `content_type` and `attachments` as the forwarded message has
  them. An attachment keeps its `url` (fileId and key): the fileId is the
  capability to download it (decision 36), so nothing is uploaded again.
  Media-ms deletes a file 30 days after it was last *uploaded*, and a
  forward does not count as one, so a forward of an older file can
  arrive with nothing left to download.
- A secure message keeps `secure_box` (and `secure_key`, for the
  screen-lock method) byte for byte, never sealed again: a traceability
  hash over the box is then the same for every copy (decision 222). A
  password-locked one still needs the original sender's password.
- Never `reply_to_message_id` or `timer_sec`.
- `ForwardSource.forward_count`: the forwarded message's count plus one
  (an original counts 0, so a first forward carries 1). Receivers show
  "Forwarded", and from 5 "Forwarded many times". `source_channel_id`
  and `source_message_id` stay empty: a message id carries its author's
  user bits (decision 218) and a 1:1 chat id derives from the pair, so
  either would tell the receiver who first wrote it. A forward without a
  `ForwardSource` is shown as "Forwarded".

The sender forwards only what is still the forwarded message's own
content: not a deleted message or a "Waiting for this message"
placeholder; not a live location (§21, it is the sharer's and live);
not a timed message (§20.3: its sender meant it to go); not an
attachment still on its way up (its url is a file on the sender's
phone). Up to 5 chats at once, one at a time for a message already
forwarded many times (WhatsApp's limits), and only to groups the sender
is in and people they are connected with (§23; the gate refuses the
rest anyway).

### 25.2 Message info

No wire change. An own message's info (WhatsApp's: Read and Delivered
with their times; in a group, Read by and Delivered to, per member)
comes from the receipts the phone already gets (§6b.2; a group's over
1:1 with `group_id`, decision 218). Each receipt that moves a member's
marker on is kept with its `server_timestamp_ms` (store table
`receipt_marks`, schema v12; one that adds nothing is not), so a
message's times are the first receipt from each member that reached
it. A group lists decision 202's members (in it now, and since before
the message was sent); a member past it on a marker from before v12
shows without a time. A read receipt applied as a delivery (read
receipts off, §22.1) counts as a delivery here too.

### 25.3 Event replies (decision 134)

`TYPE_EVENT_RSVP` (15) answers an event message (`content_type`
`text/calendar`, decision 133): `message_id` the event, `event_rsvp`
(field 73) `EVENT_RSVP_GOING` or `EVENT_RSVP_NOT_GOING`. Anyone in the
chat may answer, the event's author too; each person's answer with the
newest `server_timestamp_ms` counts (store table `event_rsvps`, schema
v13). Class MUTATION, SILENT, like a reaction: nobody is woken for an
answer. Receivers apply it only to an event that is there and not
deleted, and park it when the event has not arrived yet (§6b). An
`EVENT_RSVP_UNSPECIFIED` is dropped.

### 25.4 Photos, uploads and video thumbnails

- **Photos.** A photo from the camera or gallery is sent as a JPEG about
  2048 px on its long side at quality 85 (decision 130), or with the
  preview's HD switch up to 4096 px at quality 92. The phone makes it
  itself (MainActivity `vartalap/media`, framework `BitmapFactory`): it is
  turned upright and carries no EXIF, so no location. A photo it cannot
  decode goes as picked. A file sent as a Document goes byte for byte, as
  before.
- **Upload progress.** The sender's bubble shows how much of its own file
  has gone up (the signed PUT is streamed in 64 KiB chunks); a spinner
  while it waits or is sealed. Nothing on the wire.
- **Video thumbnails.** A video from the camera or gallery carries its
  first frame in `Attachment.thumbnail` (field 13): a JPEG about 320 px on
  its long side at quality 60, a few KB inside the end-to-end encrypted
  payload, with the video's upright `width`, `height` and `duration_ms`.
  Its bubble shows the frame with a play button and the length, and opens
  the file in the phone's player. A video without one keeps the document
  box.

## 26. Occasion albums (decision 233)

Albums are not on the sync wire and not end-to-end encrypted, like the
timeline: channel-ms serves them over REST under
`/v3.0/channels/{channelId}/albums` (chat-server docs/openapi.yaml
"v3.0 > Albums"), and photos are media-ms uploads of category `album`,
stored as picked. No frame class, payload type or field was added
(class 10 ALBUM stays free) and nothing wakes a phone: the app reads a
chat's albums when chat info or an album opens.

Only the chat sees its albums: a group's current members, or the two
people of a 1:1 while they are connected with no block either way
(§23). A 1:1's list and create name the other person as `peer`, since
its channel id is derived from the pair and the server cannot reverse
it.

The one thing that travels in the chat is the creator's announcement:
an ordinary message, `content_type = "application/x-vartalap-album"`,
whose `body` is `{"albumId", "channelId", "title"}` as JSON. Phones show
it as a card that opens the album, and previews it as "🖼️ Album: <title>".

The note is not forwarded (§25.1): only its own chat can open the album.

## 27. Link previews

The sender's phone fetches the preview; nobody else does. When the text
being composed has an http(s) URL (the first one only), the composer
fetches that page a moment after it is typed and shows a card; sending
attaches the preview if it is ready, and never waits for it. It rides in
ChatPayload field 75 `link_preview`, a `ChatLinkPreview` (`url`, `title`,
`description`, `site_name`, `image_jpeg`), inside the end-to-end
encrypted payload of a TYPE_MESSAGE_CREATE, so the receivers never
contact the website and the server never sees it. A forward
(TYPE_MESSAGE_FORWARD) carries the stored preview unchanged. Older
builds ignore the field and show the text.

- **Fetch (sender):** a plain GET with the app's User-Agent, https first
  for a link typed as http, at most 3 redirects, 5 s per fetch; only
  hosts that resolve to public addresses, checked at every hop (no
  loopback, private, link-local or carrier-NAT); only `text/html`, read
  up to 512 KB. Open Graph tags, then `twitter:*`, then `<title>` and
  the meta description. The image (same rules, `image/*`, at most 2 MB)
  is re-encoded as a JPEG at most 300 px on its long side and about
  30 KB; without one the preview goes without an image.
- **None** for secure (§20.4) or timed (§20.3) messages, edits, or when
  Settings › Privacy › Link previews is off (it is on by default).
- **Receive:** a preview whose `image_jpeg` is over 64 KB, `url` over
  2048 characters, `title` over 1024, `description` over 2048 or
  `site_name` over 256 is dropped whole. It is stored with the message
  (store v14, `messages.link_preview`) and shown above the text only
  while `url` is the first URL in the body, so an edit that removes the
  link removes the card, and a tap opens what the text says.

## 28. Getting back your own lost messages (decision 305)

A phone can lose its newest writes (a power cut before they reached the
disk), its own sent messages among them. Those exist only on the other
phones now: the server never returns a sender's own ops. Two
ChatPayload types, inside the end-to-end encrypted payload like any
other, bring them back; the server sees ordinary 1:1 ops and changes
nothing. Older builds ignore both.

- **Noticing:** a delivery or read receipt from a peer covers
  `marker_server_timestamp_ms`, but this phone holds no message stamped
  then, though it holds older ones of its own in that chat. It asks that
  peer, over their 1:1 (with `group_id` for a group), with
  TYPE_MESSAGE_RESEND_REQUEST: its own messages stamped after
  `since_server_timestamp_ms` (field 61; the newest of its own it still
  holds, or the newest it deleted here, whichever is later) up to and
  including the marker. Once per range. No messages of its own in the
  chat (a new phone, a cleared chat): it asks nothing.
- **Deleted stays deleted:** Delete for me records the newest server
  time of the asker's own messages it removed (store v15,
  `channels.local_cut_ms`); a request never reaches back past it.
- **Answering:** the peer sends one TYPE_MESSAGE_RESENT per message it
  holds that the asker wrote in that range (at most 50, oldest first):
  `message_id`, the content fields of a CREATE (`body`, `content_type`,
  `attachments`, `reply_to_message_id`, `forward_source`, `secure_*`,
  `link_preview`) and `marker_server_timestamp_ms` its server time. Not
  a deleted, timed or undecrypted message, nor a group event.
- **Taking it back:** the asker keeps a copy only if it asked that peer
  for that chat and range (in memory, so not after a restart) and
  `message_id` carries its own user id. It is stored as the asker's own
  message at its original server time, delivered (the peer held it);
  an attachment downloads as usual, its key travelling in the copy.
