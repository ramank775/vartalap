# Vartalap v3 — Auth Contract

> **Mirror.** This file is a copy of the canonical version owned by
> the chat-server repo. The authoritative location when chat-server
> catches up to v3 is `chat-server/docs/AUTH_CONTRACT.md`. Keep this
> copy in sync manually during the v3 design phase; once chat-server
> adopts it, this mirror becomes a reference pointer.

**Status:** v1.1 (2026-09-20)
**Scope:** Wire contract between the Vartalap v3 mobile client and the
chat-server services that own identity, sessions, push topics, contact
discovery, and account lifecycle.
**Branch:** `feat/v3-foundation` (client) / `master` (chat-server)
**Supersedes:** v0.1 Draft (Firebase-compat draft, deleted in this
revision).

**Changelog:**
- **Decision 420 (2027-01-01):** `/otp/send` and `/otp/resend` may answer
  `sms` (§3.1), what the code text looks like. It replaces 417's `hint`,
  which no server ever sent.
- **Decision 297 (2026-12-05):** the device's own attestation JWT
  (§3.6): §3.5 registers a lasting key and answers its `kid`; the app
  signs `X-Attestation` JWTs with it. Checked and logged, not enforced.
- **Decision 296 (2026-12-05):** a signed-in device attests without
  signing in again: `POST /v3.0/users/me/attestation` (§3.5), recorded
  on its session. For phones that signed in before attestation.
- **Decision 279 (2026-11-30):** tighter per-person OTP budgets, a
  per-install budget, IPv6 counted per /64, and 429 messages the app
  shows as is (§10.1). No cap on everyone together.
- **Decision 278 (2026-11-30):** OTP device attestation. New
  `POST /v3.0/auth/otp/challenge` (§3.4); `/otp/send` takes an optional
  `attestation` (§3.1); sends without a valid one share one hourly budget
  (§10.1).
- **v1.1 (2026-09-20):** Greenfield end-state identity model.
  `username` is **required** and is the primary public identifier —
  a mandatory, non-skippable "choose username" step follows signup,
  enforced server-side by a `403 USERNAME_REQUIRED` gate on every
  authenticated route except a short exempt list (§2.4, §3.2,
  §4.5, §11.2). `phone` is **strictly private**: the server hands
  it to the account owner only (`GET`/`PATCH /v3.0/users/me`,
  `POST /v3.0/auth/otp/verify`, `POST /v3.0/auth/phone/rebind/verify`)
  and never to any other user, in any response or fanout (§2.5).
  Username validation rule aligned with the client's enforced regex
  (lower-case `a-z0-9._`, 3-30 chars, must start with a letter, no
  `..`/`__`, no `www.` prefix or domain-suffix ending), plus a
  reserved-word list, new `409 USERNAME_RESERVED` (§2.4, §4.5,
  §11.2). Display rule drops phone entirely: contact-book name →
  `displayName (@username)` → `@username`, never a number (§2.4). New
  `GET /v3.0/users/by-username/{username}` lookup (§7.6) and an
  optional 4-digit **username key** (§4.5) gating it —
  missing/wrong key returns the same `404 USER_NOT_FOUND` as a
  nonexistent username. The key gates the *lookup* and nothing
  else: a DM channel is derived from the pair rather than created
  (`SYNC_PROTOCOL.md` §11.3), so there is no create request to
  gate, no `initiatedVia` and no `USERNAME_KEY_REQUIRED` on that
  path. Full group-creation body is `SYNC_PROTOCOL.md` §11 (not
  edited here).

This is a **contract spec**, not an implementation guide. A server
engineer implements `profile-ms`, `notification-ms`, and the
`connection-gateway` bits from this doc alone. A client engineer
implements the auth, push-registration, and contact-lookup paths from
this doc alone. Gaps are bugs in this doc; file issues against it,
do not improvise.

---

## 1. Scope and non-goals

### 1.1 In scope

- Phone-OTP signup, login, and session management.
- Identity model: `user_id` (canonical), `username` (**required**,
  primary public identifier), `phone` (**strictly private** login
  handle — owner-only, see §2.5).
- Session credentials: `accesskey` and `refreshToken`, their TTLs,
  rotation semantics, and revocation.
- Push registration (UnifiedPush + Web Push, per `V3_ARCHITECTURE.md`
  decision 6 and §5).
- WebSocket authentication (subprotocol-based, pre-upgrade
  validation).
- Contact discovery via SHA-256 hashed phone lookup, with quotas.
- Logout and account deletion, including the **phone-rebind** flow
  (§9).
- Rate limits and the structured error envelope (§11).
- The pluggable `SmsSender` interface so SMS gateway choice stays a
  deployment-time decision.

### 1.2 Non-goals

- **No Firebase.** v3 is greenfield; there is no `/v1.0/login`
  compatibility path, no Firebase ID token decoding, no `firebase-admin`
  dependency. The decision is locked in `V3_ARCHITECTURE.md`
  decision 1.
- **No *second* device at v3.0 — but the wire is already per-device.**
  Trim 12 (`design/protocol/TRIM_4_12_CONTRACT.md` §7-9) makes the
  session subject `(user_id, deviceId)` rather than a bare `user_id`:
  the delivery registry, the undelivered queue and the push topic all
  key per device, and fanout goes to every device of every member
  **except the sending device** — including the sender's own other
  devices. What v3.0 still withholds is the *cap*: `max_devices` is
  effectively 1 and the server refuses a second concurrent session.
  Lifting that is a config change, not a wire change, which is the
  whole reason the keying lands now instead of later (§15).
- **No passwords, email, OAuth, SSO.** Phone + OTP is the only auth
  factor.
- **No iOS APNs.** Android-first launch.
- **No PSI (private-set-intersection) contact discovery.** Hashed
  phone lookup with rate limits is v3.0; PSI is deferred to v4.
- **E2E encryption is required before launch but not implemented yet.**
  The server relays opaque payloads; the current client sends them plaintext.
  Its public-key directory is implemented (§17); client encryption is pending.
  The fresh-release integration proposal is in the workspace release plan §10.
- **No legacy migration.** v3 ships as a clean relaunch; v2's local DB is
  kept for download, never imported.
  This contract is the only auth surface; the v0.1 Firebase migration
  table, the v0.1 Firebase-compat test cases, and the v0.1 open
  questions list are all dropped.

### 1.3 Versioning

This contract is v1.0. The URL prefix `/v3.0/` is intentional: nginx
on the chat-server gateway already strips version prefixes and
routes by them; changing to unversioned routes is a gateway-and-all-
handlers rewrite that gains nothing. Breaking changes to wire shape
bump the URL prefix (`/v4.0/auth/...`); additive changes (new fields
clients must tolerate, new optional headers) keep `/v3.0/` and bump
this document's version (`v1.1`, `v1.2`, ...).

Clients MUST tolerate unknown fields in server responses (forward
compat). Servers MUST reject unknown fields in client requests as
`validation_failed` (strict ingress, forgiving egress).

### 1.4 App build check (decision 192)

The app sends `x-app-build: <versionCode>` on every request to the
server and on the `/wss` upgrade (never to presigned media URLs). The
server has two settings, both off at 0:

- below `--min-app-build`, every request and upgrade answers 426
  `UPGRADE_REQUIRED` (`{"error": {"code": "UPGRADE_REQUIRED", "message":
  …, "minBuild": N}}`), ahead of authentication. The app shows only its
  update screen and stops reconnecting. Queued ops stay queued for the
  updated app: the client retries a 426 like a 503 and never drops it.
- below `--latest-app-build`, responses carry `x-latest-app-build: N`
  and the app shows a dismissible "New version available" banner.

A request without the header passes, so curl, tests and internal
calls are unaffected.

---

## 2. Identity model

This section is the heart of the contract. **Read this before any
other section.** The three identifier types and their roles do not
change anywhere else in this document.

### 2.1 The three identifiers

| Identifier | Role | Mutable? | Wire shape | Authority |
|---|---|---|---|---|
| `user_id` | **Canonical user identity.** Every reference to a user — message author, group member, ACK target, fanout recipient, event payload — uses `user_id`. Also the 36-bit UUIDv7 partition (see `SPIKE_B_SYNC.md` §4). | **Immutable.** | 9 lowercase hex chars, e.g., `"a3f2e8c5d"`. | Server-assigned at signup. |
| `username` | **Required. The primary public identifier.** Human-readable, discoverable; this is what other users see and search for (see §2.4 for the display rule). Returned by contact lookup and `GET /v3.0/users/by-username/{username}` (§7.6). Used **only** to find a user before any reference is created — once the client has the `user_id`, all subsequent operations reference the id, never the username. `null` only in the brief window between signup and the mandatory username-pick step. | **Required, mutable.** Must be set before most authenticated routes work; can be changed thereafter subject to the §10.6 rate limit. | 3-30 chars, lower-case `[a-z0-9._]`, must start with a letter, no `..` or `__`, no `www.` prefix or domain-suffix ending. Globally unique, case-insensitively. | NOT picked at OTP verify — set immediately after via the mandatory `PATCH /v3.0/users/me` step (§2.4, §3.2, §4.5). |
| `phone` | **Strictly private login handle.** Used during OTP send/verify. Used as a contact-discovery key (hashed). Stored only as a keyed hash (decision 223). Never appears in op payloads, ACKs, fanout frames or any response (§2.5). | **Rebindable** via §9 phone-rebind flow. | E.164, e.g., `"+919876543210"`. | User-supplied at OTP send; verified by SMS receipt. |

### 2.2 Why this split

Three independent concerns, three independent identifiers:

1. **Identity is a server-assigned opaque token** (`user_id`).
   Nothing the user types is the identity. This means:
   - Username changes never break references. A `users` table row is
     `(user_id, username, …)`; renaming is `UPDATE users SET
     username=:new WHERE user_id=:p`. Zero downstream rewrites.
   - Phone rebinds never break references. The phone column moves;
     `user_id` is unchanged.
   - An attacker scraping the contact-discovery surface gets at most
     "username X is associated with phone hash Y *right now*" — they
     do not get a stable identity, because the username can change.
2. **Discovery is a separate concern from identity.** Only the
   contact-lookup endpoint resolves `username` (or hashed phone) to
   `user_id`. After lookup, the client caches the
   `(username, user_id)` mapping locally. All subsequent ops
   reference `user_id`.
3. **Login is a separate concern from identity.** `phone` is a
   challenge-response credential, not an identifier. OTP proves the
   user controls the phone, which proves they control the
   `user_id` bound to that phone.

This is the Telegram-style model with one explicit refinement:
Telegram uses a numeric internal account ID plus a `username`;
Vartalap v3 makes the canonical identifier (`user_id`) a 9-char hex
value specifically because that value is **also** the UUIDv7 partition
(see `SPIKE_B_SYNC.md` §4). One token does both jobs: identity AND
event partitioning.

### 2.3 `user_id` shape and assignment

- **36 bits**, encoded on the wire as **9 lowercase hex characters**
  (e.g., `"a3f2e8c5d"`).
- **Server-assigned at signup** (first successful OTP verify on a
  phone with no existing account).
- **Generation:** server picks a random 36-bit value, checks the
  `users` table for collision, retries on collision. With 36 bits
  and an expected upper bound of ~10^7 users, the per-signup
  collision probability is ~10^-4; retry-on-collision is the
  appropriate strategy. Server MUST loop with a hard cap of 10
  retries before failing the signup with `INTERNAL_ERROR` (operator
  alarm: 36 bits is exhausted).
- **Returned on every login and refresh** in the response body
  (field `user_id`).
- **Embedded in every UUIDv7** the client generates (see
  `SPIKE_B_SYNC.md` §4). The client stores `user_id` in
  `flutter_secure_storage` alongside the access tokens; the
  outbound-op generator reads it once at startup and uses it for the
  lifetime of the install.

### 2.4 `username` shape and lifecycle

Greenfield end-state model: username is **required** and is the
**primary public identifier**. There is no transitional "optional"
period beyond the brief window between signup and the mandatory
username-pick step.

- **3-30 characters**, regex `^[a-z][a-z0-9._]{2,29}$` (a leading
  letter guarantees at least one letter), plus a rejection of any
  username containing `..` or `__`, and a rejection of any username
  starting with `www.` or ending in a domain suffix (`.com`, `.net`,
  and the operator's documented TLD blocklist) — this closes the
  obvious phishing-lookalike gap. Lower-case only (`Alice` is not a
  valid wire value; clients MUST lower-case before sending, and the
  field is never rendered with mixed case). This aligns the
  contract with what the client already enforces
  (`lib/screens/profile/profile.dart`) — **changed in v1.1** from
  the earlier `^[a-zA-Z0-9_]{3,32}$` case-sensitive rule.
- **Required.** Every account MUST have a username to use the
  product. It is the primary public identifier — see the display
  rule below and the phone-privacy rule in §2.5.
- **Not picked at OTP verify** (see §3.2) — the OTP flow is purely
  a phone-ownership proof — but the client MUST complete a
  mandatory "choose username" step immediately after, with **no
  skip option**: either when `POST /v3.0/auth/otp/verify` returns
  `isNew: true`, or any time `GET /v3.0/users/me` returns
  `username: null` (e.g., a resumed signup). Until the client does
  so, `username` is `null` server-side.
- **Server-enforced gate while `username` is `null`.** Every
  authenticated route except `GET /v3.0/users/me`,
  `PATCH /v3.0/users/me`, `POST /v3.0/users/username/check`,
  `POST /v3.0/auth/session/*`, and `POST /v3.0/auth/phone/rebind/*`
  MUST return `403 USERNAME_REQUIRED` (see §11.2) while the
  authenticated user's `username` is `null`.
- **Globally unique, case-insensitively.** Server enforces with a
  unique index on `LOWER(username)`.
- **Reserved-word list.** Server rejects a documented list of
  reserved handles (`admin`, `root`, `support`, `help`, `vartalap`,
  `system`, `null`, `undefined`, plus a curated profanity
  blocklist) with `409 USERNAME_RESERVED`, distinct from
  `USERNAME_TAKEN`.
- **Set or changed via `PATCH /v3.0/users/me`** (§4.5). This is the
  only path that writes `username`. Server validates shape,
  reserved-word list, and uniqueness; rejects with `USERNAME_TAKEN`,
  `USERNAME_RESERVED`, or `INVALID_USERNAME` on failure.
- **Mutable after the first set**, subject to the §10.6 rate limit
  (1 change per 90 days; **the first-ever set is exempt** — it does
  not consume the budget). The change is a single UPDATE on
  `users.username` — references are by `user_id`, so nothing
  downstream needs touching.
- **Clearing is still possible** (PATCH with `{"username": null}`)
  and still counts against the §10.6 budget like a rename, but it
  immediately re-arms the mandatory gate above: the account goes
  back to being blocked from every non-exempt route with
  `403 USERNAME_REQUIRED` until a new username is set. The client
  SHOULD NOT expose a bare "clear" UI action for this reason — it
  is preserved as a server capability, not a recommended client
  flow. The released name becomes available for anyone to claim (it
  does NOT enter the tombstone table — only account deletion does
  that).
- **Optional 4-digit username key.** A user MAY additionally set a
  `usernameKey` (§4.5) to gate discovery: `GET
  /v3.0/users/by-username/{username}` then requires the correct key
  to resolve (§7.6). This lets a user keep a discoverable handle
  for people they hand the key to, without being findable by
  strangers who only know the handle.
- **Tombstoned on account deletion** (`tombstones.username`);
  permanently reserved. Because `username` is required and
  `POST /v3.0/users/me/delete` is not on the gate-exempt list, an
  account can only reach delete with a username already set — see
  §8.2 for the resulting (username-only) confirmation rule.
  Rationale: prevents impersonation of past users who had an
  established handle.

**Display-name resolution rule (client UX).** When the client needs
to render a user's name (chat header, message author, group member
list, fanout sender), it MUST resolve in this order:

1. **Contact-book name.** If the local contact book has an entry
   matching the user's `phone` (resolved via the cached
   `(phone_hash → user_id)` mapping from §7), display the
   contact-book name. A name the viewer gave this person inside the
   app fills the same slot. This is the primary identifier — the
   user has chosen what to call this person.
2. **`displayName (@username)`.** The name this person gave
   themselves. It is free text and proves nothing, so the handle goes
   with it (or on its own line), and one that starts with `@` is
   skipped. A one-line message preview may drop the handle.
3. **`@username`.** For anyone who set no name. Display as
   `@username` (the leading `@` is a UI convention to disambiguate
   from arbitrary display strings). There is no further fallback:
   `username` is required and therefore always present.

**Phone number is never part of this fallback chain, in any form** —
the phone is strictly private (§2.5) and the client never has it for
anyone but itself.

### 2.5 `phone` shape and role

- **E.164 format**, regex `^\+\d{8,15}$`. Server normalizes (strips
  whitespace, no other transforms — clients MUST send canonical
  E.164).
- **Bound to exactly one `user_id` at any time.** A phone may be
  rebound (§9) but has at most one owner at any moment.
- **Stored keyed, never plain (decision 223).** The server keeps
  only the *phone key*: HMAC-SHA256 under the server secret
  `PHONE_PEPPER` of the SHA-256 hex of the canonical E.164 string,
  which is the hash the client sends to §7.2. Login, discovery and
  rebind all match on that key; anything that needs the number itself
  (sending the SMS) takes it from the request. Rows from before were
  converted at server start and their plain number dropped.
- **Never appears on the sync wire.** The only endpoints that take
  `phone` in plaintext are §3 (OTP send/resend), §8.2's operator
  delete and §9 (phone rebind, OTP-on-new); §7 takes it hashed.

**Phone is strictly private (v1.1).** Since decision 223 no response
carries `phone` at all, not even to the account owner: the server has
no number to return, and the client keeps its own from the OTP step.
No response or event — `GET /v3.0/users/<user_id>` (§7.5),
`GET /v3.0/users/by-username/…` (§7.6),
`POST /v3.0/contacts/lookup` matches (§7.2), the `ChannelCreated`
fanout, or any other fanout/event payload — may include another
user's `phone`, under any circumstance. This is unconditional: it
does not depend on how a channel or contact was found.

**Starting a DM is not a request, so there is nothing for it to
reveal.** A DM channel id is derived from the two `user_id`s —
`"d" + sha256_hex(min || 0x00 || max)[0:31]`, `SYNC_PROTOCOL.md`
§11.3 — and the server keeps no row for it. There is no create
call, no `initiatedVia`, and no `ChannelCreated` fanout on the DM
path at all, so the privacy rule above holds by construction: the
only identifier that crosses the wire when a DM opens is the
`peer` `user_id` the sender already had.

The derivation is computable by anyone holding both `user_id`s,
so the server can test "have A and B ever talked" — it learns the
same fact by routing the first message, so this is no new
exposure. A third party who somehow obtained a `channel_id` could
brute-force the pair out of it, but the only parties that ever see
one are the server and the two participants. The full group
`POST /v3.0/channels` request/fanout shape is specified in
`SYNC_PROTOCOL.md` §11; this contract only states the
identity/privacy rule that shape must satisfy.

### 2.6 The `x-user` header semantics changed in v3

In v2, the `x-user` HTTP header on every authenticated request
carried the user's **phone number**. In v3, `x-user` carries the
**`user_id`** — 9 lowercase hex chars.

This is a **breaking change** from v2. v3 is a clean break (no
parallel-run window, see `V3_ARCHITECTURE.md` decision 1). Every
v3 client and every v3 server route MUST use `user_id` for
`x-user`. Any v2 client hitting a v3 endpoint will fail
authentication; this is intentional and surfaced via the
relaunch screen on first launch
(`V3_ARCHITECTURE.md` release model).

For new endpoints introduced in v3, the canonical authentication
header is `Authorization: Bearer <accesskey>` (see §4). The
`x-user` / `x-accesskey` pair is preserved on legacy v2-compatible
routes (chat-related routes that v3 inherits from chat-server's
existing handlers), but those routes also accept Bearer auth and
SHOULD be migrated to Bearer-only over time.

### 2.7 Wire example

Three identifiers in a typical signup response:

```json
{
  "status": true,
  "user_id": "a3f2e8c5d",
  "username": "alice_k",
  "accesskey": "d4f5a1c9-1234-abcd-5678-ef01234abcde",
  "refreshToken": "rt_8f7a6b5c4d3e2f1a0987654321fedcba",
  "accesskeyExpiresAt": 1747267200000,
  "refreshTokenExpiresAt": 1752451200000,
  "isNew": true
}
```

Of these:
- `user_id` is the identity. Use it everywhere.
- `username` is the display handle. Show it in UI.
- No `phone`: the client already knows the number it verified and
  keeps it itself (decision 223).
- `accesskey` is the bearer credential.
- `refreshToken` rotates the accesskey before expiry.

---

## 3. Authentication endpoints

All endpoints under `/v3.0/auth/` are unauthenticated (the client
does not have an accesskey yet) and accept/return `application/json`
with `Content-Type: application/json; charset=utf-8`.

### 3.1 `POST /v3.0/auth/otp/send`

Request OTP for a phone number. Used for both signup (phone has no
account) and login (phone has an account).

**Request body:**
```json
{
  "phone": "+919876543210",
  "deviceId": "01f0a3b4-7c2d-7000-8abc-def012345678"
}
```

| Field | Type | Required | Constraint |
|---|---|---|---|
| `phone` | string | yes | E.164 format. Server rejects non-E.164 with `INVALID_PHONE_FORMAT`. |
| `deviceId` | string | yes | Client-generated UUIDv7 stable for the lifetime of the install. Persisted in `flutter_secure_storage`. Used to bind sessions to a device. |
| `attestation` | object | no | Decision 278: `{"challenge": "<from §3.4, as issued>", "chain": ["<base64 DER>", ...]}`, the Android Key Attestation chain of a keystore key made over the decoded challenge, leaf first (`KeyStore.getCertificateChain` order), at most 10 certificates. |

**Success response `200 OK`:**
```json
{
  "sessionId": "01f0a3b4-7c2d-7000-8abc-def012345678",
  "resendAfterSec": 30,
  "expiresInSec": 600
}
```

| Field | Type | Meaning |
|---|---|---|
| `sessionId` | string (UUIDv7) | Opaque token identifying this OTP attempt. Client sends back in `/verify`. |
| `resendAfterSec` | integer | Seconds the client MUST wait before calling `/send` or `/resend` again for this phone. Default 30. |
| `expiresInSec` | integer | OTP code lifetime from now. Default 600 (10 min). |
| `sms` | object | Optional (decision 420), also in `/resend`: `{"from", "text"}`, the code text's sender and words. The app shows them as a message where the code is typed. Absent = nothing to show. |

**Idempotency.** Two `/send` for the same `phone` within
`resendAfterSec` MUST return the same `sessionId` and MUST NOT mint
a second OTP code or send a second SMS. Defuses double-tap UX and
prevents SMS-gateway double-billing.

**Information-leak constraint (decision 234).** Nothing in `/send` or
`/resend` depends on whether the phone has an account: same status
codes, same body shape (no `isExistingAccount`; builds up to 85 read
it with a default of `false` and never branched on it), same rate-limit
budgets, same work. The client learns whether the account is new only
from `/verify` (`isNew`, `username`; `username: null` means the
choose-username step is next, §2.4).

**Attestation (decision 278).** With `--otp-attestation=on` the server
checks `attestation`: the challenge was issued by §3.4 and not used
before; every certificate is signed by the next and none is on Google's
revocation list (https://android.googleapis.com/attestation/status,
fetched daily); the last one carries a Google attestation root key; the
leaf's KeyDescription says TrustedEnvironment or StrongBox, holds the
challenge, and names the package (`--attestation-package`) and one of
its signing certificates (`--attestation-cert-digests`, SHA-256). The
boot state is logged, not judged. A send that fails any of these, or
carries none (builds up to 90), is not refused: it spends the shared
unattested budget as well (§10.1), and so do its `/resend`s. The client
never waits on attestation to sign in: when it can't attest (no hardware
attestation, a §3.4 error) it sends without.

**Errors:** see §11.

### 3.2 `POST /v3.0/auth/otp/verify`

Verify the OTP code. On success, either logs in (existing account)
or signs up (new account, no username, no push topic — those are
set later via separate endpoints).

**The verify flow is intentionally minimal.** It proves the user
controls the phone and returns a session credential. It does NOT:
- pick a username (use `PATCH /v3.0/users/me`, §4.5),
- register a push topic (use `POST /v3.0/push/topic`, §5.1),
- fetch contacts (use `POST /v3.0/contacts/lookup`, §7.2).

This decoupling lets the client present each follow-up step as a
separate screen rather than one giant signup form. It does NOT mean
username-pick is optional: per §2.4, the client MUST complete
`PATCH /v3.0/users/me` with a username immediately after a verify
that returns `isNew: true` (or after any `GET /v3.0/users/me` that
returns `username: null`), with no skip option, because every other
authenticated route returns `403 USERNAME_REQUIRED` until it does.
Push-topic registration and contact lookup remain genuinely
deferrable — they are just gated behind the username step, not
skippable forever.

**Request body:**
```json
{
  "sessionId": "01f0a3b4-7c2d-7000-8abc-def012345678",
  "code": "123456",
  "deviceId": "01f0a3b4-7c2d-7000-8abc-def012345678"
}
```

| Field | Type | Required | Constraint |
|---|---|---|---|
| `sessionId` | string | yes | From `/send`. Server rejects unknown, expired, or already-consumed sessions. |
| `code` | string | yes | 6 digits, `^\d{6}$`. |
| `deviceId` | string | yes | Same value sent in `/send`. Server validates equality. |

Server MUST reject any unknown fields (including legacy `username`
or `notificationToken` from older clients) as `validation_failed`.

**Success response `200 OK`:**
```json
{
  "status": true,
  "user_id": "a3f2e8c5d",
  "username": null,
  "accesskey": "d4f5a1c9-1234-abcd-5678-ef01234abcde",
  "refreshToken": "rt_8f7a6b5c4d3e2f1a0987654321fedcba",
  "accesskeyExpiresAt": 1747267200000,
  "refreshTokenExpiresAt": 1752451200000,
  "isNew": true
}
```

| Field | Type | Meaning |
|---|---|---|
| `user_id` | string (9 hex) | Canonical identity. **Client MUST store this in `flutter_secure_storage` and use for all subsequent op generation.** |
| `username` | string \| null | The user's currently-set username. `null` if unset (always `null` for a fresh signup, may be `null` for an existing user who has not picked one or has cleared it). |
| `accesskey` | string | Bearer credential. 30-day TTL (see §4.1). |
| `refreshToken` | string | Rotation credential. 90-day TTL (see §4.2). Single-use — every refresh issues a new one and invalidates the old. |
| `accesskeyExpiresAt` | integer (ms epoch) | Absolute expiry. Client uses to schedule proactive refresh at T < 48h. |
| `refreshTokenExpiresAt` | integer (ms epoch) | Absolute expiry. After this, full re-login (OTP) is required. |
| `isNew` | boolean | `true` if this verify created the account, `false` if it logged into an existing account. Client MUST use this (or a `null` `username` from `GET /v3.0/users/me`) to decide whether to surface the **mandatory, non-skippable** username-pick UI — see §2.4. |

**One active phone per account (decision 183).** A verify that logs
into an existing account signs every other device of that account out:
their sessions are revoked, their sockets closed (`revoked`), their push
endpoints removed and their published E2EE keys (§17) deleted. The old
phone's next refresh fails and it returns to the login screen; its local
history stays on it. Sessions, keys, push and fanout stay keyed by
`(user_id, deviceId)`, so allowing several phones later is a policy
change plus device approval, not a redesign.

**One-shot semantics.** A successful verify marks the `sessionId`
consumed. Re-verify on the same session returns
`410 SESSION_CONSUMED`. There is no "retry verify with different
parameters" path — the verify request body has no
collision-prone fields anymore.

**Errors:** see §11.

### 3.3 `POST /v3.0/auth/otp/resend`

Convenience endpoint: re-send the OTP code for an existing session.

**Request body:**
```json
{ "sessionId": "01f0a3b4-7c2d-7000-8abc-def012345678", "phone": "+919876543210" }
```

**Success response `200 OK`:** identical shape to `/send`.

**Behavior.** The server keeps no number (decision 223), so the
request names it: `phone` must be the number the session was started
for (its phone key must match), else `404 SESSION_NOT_FOUND` and no
SMS. A request without `phone` (an app from before decision 223)
answers `410 RESEND_UNAVAILABLE`. Otherwise the server
applies §3.1 idempotency: if `< resendAfterSec` since last send,
returns the same response without re-sending SMS. Otherwise sends the same
code again. Verification keeps using the hash; a separate AES-256-GCM copy
bound to the session id allows resend. `OTP_ENCRYPTION_KEY` is a 32-byte hex
server secret kept outside the database and stable across restarts.
A pending code the server can no longer decrypt (the key changed, or a
mock-SMS dev server restarted) returns `410 RESEND_UNAVAILABLE`; the client
starts over with `/send`, as it does for the other 404/410/423 answers.

**Distinct from `/send`** in that it does not allocate a new
session — the OTP attempt count from §6 carries forward. A user can
resend subject to the per-phone and per-IP SMS budgets. Neither the expiry
nor the wrong-code counter resets.

### 3.4 `POST /v3.0/auth/otp/challenge`

Decision 278. A one-time challenge for the §3.1 `attestation`. Body `{}`.

**Success response `200 OK`:**
```json
{ "challenge": "q3Xo4l0yX9cH8m2Vb6e1p0rTqK5w7ZsN3uYdJf2aLkE", "expiresInSec": 600 }
```

`challenge` is 32 random bytes, base64url without padding; the client
passes the decoded bytes to `KeyGenParameterSpec.Builder.setAttestationChallenge`
and sends the string back unchanged. It is good for one `/send` within
`expiresInSec`. Per IP: 3 x `--otp-rate-ip-hour` an hour, then
`429 OTP_RATE_LIMITED`.

### 3.5 `POST /v3.0/users/me/attestation`

Decision 296. A signed-in device (Bearer accesskey) sends the same
`{challenge, chain}` as §3.1's `attestation`, over a fresh §3.4
challenge, and the server checks it the same way. It is for phones that
signed in before attestation (builds up to 90) or whose sign-in was not
attested: nobody is signed out or asked for a code.

- `200 {"kid": "..."}` — verified; recorded on the device's session
  (`attestation: {securityLevel, bootState, at, kid, publicKey}`). `kid`
  is the base64url SHA-256 of the leaf certificate; the leaf's key is the
  one §3.6's JWTs are signed with, so the app attests a lasting key here,
  not a throwaway one. A new sign-in on the device (§3.2) replaces the
  session and drops it. (Before decision 297: `204`, no body.)
- `422 ATTESTATION_INVALID` — the chain did not verify, or the challenge
  was unknown or used.
- Per user: 10 an hour, then `429`.

The app calls it once per sign-in, in the background at start; after a
failure it tries again at the next start.

### 3.6 `X-Attestation` — the device's attestation JWT

Decision 297. The device makes and signs it; the server issues nothing.

```
header  {"alg": "ES256", "typ": "JWT", "kid": "<kid from §3.5>"}
claims  {"sub": "<user_id>", "did": "<deviceId>", "iat": 1796457600, "exp": 1797062400}
```

Signed with the §3.5 key (ES256, `r || s`), sent as `X-Attestation` on
every authenticated REST request and on the websocket handshake (§6). Valid when: `alg` is ES256; `exp` is
present, in the future and at most `--attestation-jwt-days` (7) ahead;
`sub`/`did` are the session's; `kid` is the session's registered key;
the signature verifies with it. The app makes a new one (7 days) when the
last has under a day left.

**Not enforced yet:** the server checks each token once and logs the
result; a missing or invalid one fails nothing. A later release refuses
requests without a valid one.

---

## 4. Session management

### 4.1 `accesskey`

- **Format:** UUID v4 string (opaque to the client; the format is
  server's choice, the client MUST treat it as an opaque token).
- **TTL:** **30 days** from issuance. Server enforces; client uses
  `accesskeyExpiresAt` for proactive refresh scheduling.
- **Bound to:** `(user_id, deviceId)`. A given `deviceId` has
  at most one valid accesskey at a time (issuing a new one
  invalidates the prior).
- **Carried as:** `Authorization: Bearer <accesskey>` on REST,
  `Sec-WebSocket-Protocol: accesskey.<accesskey>` on WS (see §6).
- **Storage on client:** `flutter_secure_storage` under key
  `accessToken`.
- **Server storage:** `accesskeys` table, indexed on
  `(user_id, deviceId)` and on `accesskey` (lookup by token).
- **Proactive refresh:** client MUST refresh when `< 48 hours`
  remain on the accesskey TTL. Refresh on foreground transition,
  scheduler startup, and a daily timer.

### 4.2 `refreshToken`

- **Format:** opaque server-defined string, prefix `rt_` for type
  identification in logs and storage debugging.
- **TTL:** **90 days** from issuance.
- **Bound to:** `(user_id, deviceId)`. Single-use rotation.
- **Carried as:** request body field on `/v3.0/auth/session/refresh`.
- **Storage on client:** `flutter_secure_storage` under key
  `refreshToken`.
- **Server storage:** `refresh_tokens` table; on use, the old token
  is deleted and the new one inserted in the same transaction.
- **No proactive refresh of the refresh token itself** — the
  refresh-token rotation happens automatically on every
  `/session/refresh` call (every accesskey refresh issues a new
  refreshToken alongside).

### 4.3 `POST /v3.0/auth/session/refresh`

Exchange a valid `refreshToken` for a new `accesskey` and a new
`refreshToken`.

**Request body:**
```json
{
  "refreshToken": "rt_8f7a6b5c4d3e2f1a0987654321fedcba",
  "deviceId": "01f0a3b4-7c2d-7000-8abc-def012345678"
}
```

| Field | Type | Required | Constraint |
|---|---|---|---|
| `refreshToken` | string | yes | The current refresh token. |
| `deviceId` | string | yes | Must match the `deviceId` the refresh token was issued to. Server rejects mismatch with `INVALID_REFRESH_TOKEN`. |

**Success response `200 OK`:**
```json
{
  "user_id": "a3f2e8c5d",
  "accesskey": "new-accesskey-uuid",
  "refreshToken": "rt_new-token-string",
  "accesskeyExpiresAt": 1747267200000,
  "refreshTokenExpiresAt": 1752451200000
}
```

The response includes `user_id` for completeness (so a client
that lost local state can re-bootstrap), but does NOT include
`username` or `phone` — refresh is a session operation, not a
profile fetch. To get the profile, call `GET /v3.0/users/me` (§4.4)
with the new accesskey.

**Single-use rotation.** The server MUST atomically:
1. Validate the refresh token exists, is not expired, matches
   `deviceId`.
2. Insert the new accesskey and refresh token into their respective
   tables.
3. Delete the old refresh token.
4. Invalidate the prior accesskey for `(user_id, deviceId)`.

If step 4 happens before step 2 commits and step 2 fails, the
client is locked out — so the operations MUST run in a single DB
transaction (or equivalent atomic primitive).

**Replay rejection.** A refresh token presented twice MUST return
`401 INVALID_REFRESH_TOKEN`. Server MAY additionally revoke all
sessions for `(user_id, deviceId)` on a replay, on the
hypothesis that the second presenter is an attacker with a stolen
copy. (This is a deferred hardening: v3.0 does the simple reject.)

**Errors:** see §11.

### 4.4 `GET /v3.0/users/me`

Fetch the authenticated user's profile.

**Headers:** `Authorization: Bearer <accesskey>`

**Success response `200 OK`:**
```json
{
  "user_id": "a3f2e8c5d",
  "username": "alice_k",
  "displayName": "Alice K.",
  "avatarUrl": "https://media.vartalap/…/avatar.jpg",
  "statusText": "Off the grid",
  "discoverability": "everyone",
  "presence": "everyone",
  "createdAt": 1744675200000
}
```

`presence` is who sees the user's last seen and online
(`everyone`, the default, `contacts` or `nobody`; SYNC_PROTOCOL §22).

`username` is `null` only if the user has not yet completed the
mandatory username-pick step (§2.4) — a `null` here is exactly the
signal that triggers the client's "choose username" screen and the
server's `403 USERNAME_REQUIRED` gate on other routes. `displayName`,
`avatarUrl`, `statusText` MAY be `null` if unset. `user_id`,
`discoverability` (§7.7) and `createdAt` are always present. There is
no `phone` (§2.5, decision 223).

### 4.5 `PATCH /v3.0/users/me`

Update the authenticated user's profile, including the required
username and its optional discovery key.

**Headers:** `Authorization: Bearer <accesskey>`
**Request body** (all fields optional; absent key = unchanged;
explicit `null` = clear):
```json
{
  "username": "alice_new",
  "usernameKey": "4821",
  "displayName": "Alice K.",
  "avatarUrl": "https://media.vartalap/…/new-avatar.jpg",
  "statusText": "Back online"
}
```

**This is the only endpoint that writes `username` or
`usernameKey`.** Username is not picked at signup (see §3.2); the
client MUST call this endpoint with a username immediately after
signup (or after any `GET /v3.0/users/me` that returns
`username: null`) — see the §2.4 mandatory-gate rule. This endpoint
(along with `GET /v3.0/users/me`, `POST /v3.0/users/username/check`,
`POST /v3.0/auth/session/*`, and `POST /v3.0/auth/phone/rebind/*`)
is exempt from that gate, since it is the only way to satisfy it.

**Username write semantics.**
- **Set or change.** Server validates the new username against
  `^[a-z][a-z0-9._]{2,29}$` (3-30 chars total, lower-case
  `a-z0-9._`, must start with a letter), rejects `..` or `__`
  anywhere in the string, and rejects a value starting with `www.`
  or ending in a domain suffix (`.com`, `.net`, etc. — §2.4).
  Reject with `INVALID_USERNAME` on shape failure. **Changed in
  v1.1** from the prior `^[a-zA-Z0-9_]{3,32}$` case-sensitive rule,
  to match what the client already enforces client-side
  (`lib/screens/profile/profile.dart`).
- **Reserved words.** Reject with `409 USERNAME_RESERVED` if the
  (lower-cased) value is on the reserved list (§2.4).
- **Uniqueness.** Server validates against a unique index on
  `LOWER(users.username)` AND the `tombstones.username` table.
  Reject with `409 USERNAME_TAKEN` on either collision.
- **Clear.** PATCH with `{"username": null}` removes the username
  from the user record. This is still permitted (it counts against
  the §10.6 budget like a rename) but immediately re-triggers the
  §2.4 mandatory gate — `403 USERNAME_REQUIRED` on every non-exempt
  route until a new username is set. The released name becomes
  available for anyone to claim (it does NOT enter the tombstone
  table — only account deletion does that). Clearing `username`
  also clears any `usernameKey` (a key is meaningless with no
  handle to gate).
- **Race.** Two users PATCH-ing the same username concurrently:
  whoever the DB serializes first wins; the loser receives
  `409 USERNAME_TAKEN` and may retry with a different name. There
  is no reservation, no two-phase claim.
- **No downstream cascade on either set or clear.** Group
  memberships, message authorship, ACK targets, fanout recipients
  are all keyed by `user_id`, which is unchanged. Other clients
  that have cached `(username, user_id)` pairs will resolve to
  the prior name until they refresh contacts; per the §2.4
  display-resolution rule, the contact-book name takes precedence
  for users who are in the recipient's contact book regardless.

**`usernameKey` write semantics (v1.1, added).**
- **Only meaningful when `username` is set.** Reject with
  `INVALID_USERNAME_KEY` if `usernameKey` is set/changed while
  `username` is `null`.
- **Exactly 4 digits**, regex `^\d{4}$`. Reject with
  `INVALID_USERNAME_KEY` otherwise.
- **Stored hashed** (without OTP's separate encrypted resend copy, §14.5), never
  returned in plaintext by any endpoint, including to the owner —
  the client is the only holder of the plaintext value it set.
- **Rotatable at any time** via the same PATCH; a new value replaces
  the old hash outright. `null` clears it (username becomes
  discoverable with no key required).
- **Not subject to the username §10.6 rate limit** — it shares the
  "other profile fields" 50/hour budget, since rotating it is not a
  contact-cache-invalidating event the way a username rename is.
- **Gates `GET /v3.0/users/by-username/{username}`** (§7.6) when
  set, and nothing else — a DM is derived rather than created, so
  the handle lookup is the only checkpoint there is (§2.5,
  `SYNC_PROTOCOL.md` §11.3).

**`POST /v3.0/users/username/check`** is the pre-claim availability
check the client's inline indicator uses; it is exempt from the
§2.4 gate for the same reason as this endpoint. Body `{username}`;
response `200 {available, reason?}`, `reason` being `taken`,
`reserved` or `invalid` when `available` is false.

**Success response `200 OK`:** the updated profile (same shape as
§4.4; `usernameKey` itself is never echoed, per its write
semantics). `username` field reflects the new value (or `null` if
cleared).

**Username-change rate limit.** 1 change per 90 days per user
(see §10.6). Counts set, change, and clear operations toward the
budget — once a user writes `users.username` (in either direction),
the next write is allowed only after 90 days. The first-ever set
IS exempt: a user who has never had a username can pick one
without consuming a slot, but renaming it later (or clearing it)
starts the 90-day clock.

**Other fields.** `displayName`, `avatarUrl`, `statusText` are
free-form. `null` clears them. They are NOT subject to the
username rate limit; they share the §10.6 "other profile fields"
budget (50/hour). `presence` (`everyone` | `contacts` | `nobody`,
SYNC_PROTOCOL §22) shares that budget; any other value is 400, and
whoever watches the user's presence sees the change at once.

### 4.6 `POST /v3.0/auth/session/revoke`

Revoke the current accesskey (logout).

**Headers:** `Authorization: Bearer <accesskey>`
**Request body:**
```json
{
  "refreshToken": "rt_8f7a6b5c4d3e2f1a0987654321fedcba"
}
```

The client supplies the refresh token alongside, so server can
revoke both in one call. If the client has lost the refresh token,
it MAY omit the field; server revokes the accesskey only.

**Success response `200 OK`:**
```json
{ "status": true }
```

**Server side-effects:**
1. Delete the accesskey row.
2. Delete the refresh-token row (if supplied).
3. Deregister the push endpoint for `(user_id, deviceId)` —
   see §5.
4. Drop any active WS connections for this `(user_id, deviceId)`
   with WS close code **4002** (session revoked, see §6.4).

**Idempotent.** Revoking an already-revoked accesskey returns 200;
the operation is a no-op when nothing exists to delete.

---

## 5. Push registration (UnifiedPush + Web Push)

Per `V3_ARCHITECTURE.md` decision 6 as amended by DECISIONS 120/121:
the client registers through **UnifiedPush with whatever distributor
the user has** (ntfy, NextPush, Sunup, a self-hosted ntfy, …) or, in
`gms` builds and only after the user explicitly opts in, the
**embedded FCM distributor** that talks to Google Play services. The
server does not know or care which: every endpoint is a standard
**Web Push** endpoint (RFC 8030). The server publishes a wake
notification there when an undelivered message accumulates for an
offline user (see `SYNC_PROTOCOL.md` §12).

**Wire format of every push.** RFC 8030 `POST <endpoint>` with:
- body encrypted per RFC 8291 (`Content-Encoding: aes128gcm`) to the
  device's `p256dh` / `auth` keys;
- `Authorization: vapid t=<JWT>, k=<vapidPublicKey>` per RFC 8292
  (`aud` = the endpoint's origin, `sub` = the configured
  `--vapid-subject`, `exp` ≤ 12 h);
- `TTL: 86400`, `Urgency: high`.

The plaintext is wake-only, never message content:
```json
{ "t": "wake" }
```
The client treats any decrypted message as "pull now"
(`SYNC_PROTOCOL.md` §12); it ignores the body beyond that. What the
user sees is rendered on the phone from the local store once the pull
has landed (§12.1 there), per-chat mute included, so the server never
needs to know which chats are muted.

### 5.0 `GET /v3.0/push/vapid`

Returns the server's VAPID public key, which the client passes to
`UnifiedPush.register(vapid: …)` so the distributor (FCM in
particular) only accepts pushes signed by this server.

**Headers:** `Authorization: Bearer <accesskey>` (same gating as §5.1).
**Success response `200 OK`:**
```json
{ "vapidPublicKey": "BOr6…" }
```
`vapidPublicKey` is the uncompressed P-256 point, base64url without
padding (87 chars). It changes only when the operator rotates the
VAPID key pair; a client that sees a different key MUST re-register
with its distributor and re-post §5.1.

### 5.1 `POST /v3.0/push/topic`

Register or replace the push endpoint for the authenticated session.
(The path keeps its v3.0-draft name; it carries a Web Push endpoint,
not an ntfy topic.)

**Headers:** `Authorization: Bearer <accesskey>`
**Request body:**
```json
{
  "endpoint": "https://ntfy.sh/upAbC123…",
  "p256dh": "BNcR…",
  "auth": "tBHI…"
}
```

| Field | Type | Required | Constraint |
|---|---|---|---|
| `endpoint` | string \| null | yes | The UnifiedPush endpoint URL. `null` or `""` deregisters (then `p256dh`/`auth` are ignored). Otherwise MUST be `https`, ≤ 2048 chars, no userinfo, and its host MUST resolve only to public unicast addresses (no loopback, RFC 1918, link-local, CGNAT `100.64.0.0/10`, ULA `fc00::/7`, multicast or unspecified). Violations → `400 INVALID_PUSH_ENDPOINT`. |
| `p256dh` | string | when `endpoint` set | The device's ECDH public key from the UnifiedPush connector: uncompressed P-256 point, base64url, 65 bytes decoded. Else `400 INVALID_PUSH_KEYS`. |
| `auth` | string | when `endpoint` set | The 16-byte auth secret, base64url. Else `400 INVALID_PUSH_KEYS`. |

**Google push (decision 209).** A gms build that uses Google push sends
`{ "fcmToken": "<FCM registration token>" }` instead: exactly one of
`endpoint` and `fcmToken`, else `400 validation_failed`. The token is
`[A-Za-z0-9_:-]`, 32-4096 chars. It replaces the registration like an
endpoint does, and the server wakes it with an FCM HTTP v1 message:
data only (`{ "t": "wake" }`), `android.priority: HIGH`, TTL 24 h,
signed in as the Firebase project's service account. FCM answering 404
(`UNREGISTERED`) deletes the registration, as a 404/410 does for Web
Push. The SSRF rules below do not apply: the request always goes to
`fcm.googleapis.com`.

**Success response `200 OK`:**
```json
{ "status": true }
```

**Server storage.** `notification-ms` owns a table keyed by
`(user_id, deviceId)` holding `{ endpoint, p256dh, auth }`. A
registration replaces any prior one for the same key — at most one
endpoint per `(user_id, deviceId)`. The server MUST publish only to
the most recently registered endpoint.

**Why `(user_id, deviceId)` and not just `user_id`.** v3.0
is single-device per user, but the data model already supports
multi-device (one endpoint per device); v3.1 will switch on multiple
active sessions without a schema migration.

**Sending rules (SSRF and hygiene).** The server makes outbound
requests to client-supplied URLs, so at **send** time (not only at
registration, to defeat DNS rebinding) it MUST: resolve the host,
refuse if any resolved address is non-public (same list as above),
connect to a validated address, not follow redirects, use a 5 s
timeout, and ignore the response body. Responses:
- `201`/`200`/`202` — delivered to the push service.
- `404` / `410` — the endpoint is gone: delete the registration.
- `413` / `400` — log; never retry the same payload.
- `429` / `5xx` — retry later with backoff, honouring `Retry-After`.

**Dev escape hatch.** `--push-allow-private-endpoints` lets
`http` and private addresses through, for a local ntfy during
development. The ntfy URL must be reachable from both the emulator
and the server: e.g. the host's LAN IP with this flag. (`10.0.2.2`
only means "the host" from inside an emulator, so a server can't push
to it.) Like `--expose-dev-otp`, it MUST NOT be set in any real
deployment.

**Endpoint ownership.** The server does not verify that the client
owns the endpoint. Registering someone else's endpoint only means
your own wake-ups go to them, encrypted to keys you supplied, so
they can't read them and the payload says nothing anyway. There is
no third-party harm beyond a stray wake-up, bounded by §11 rate
limits.

### 5.2 Implicit deregistration

The server MUST deregister the push endpoint in four cases:
1. `POST /v3.0/auth/session/revoke` (logout).
2. Account deletion (§8).
3. Phone rebind (§9) — old session's endpoint stays registered until
   the rebind completes; on completion, the old session is revoked
   and its endpoint deregistered.
4. The push service answers `404` or `410` for the endpoint (§5.1).

Phone rebind keeping the same `user_id` means **no endpoint
migration is required** — the new session on the new phone
registers its own endpoint, the old one is dropped.

---

## 6. WebSocket authentication

The chat-server's `connection-gateway` accepts WS connections at
`wss://<host>/wss`. Authentication happens **before** the WS upgrade
completes, on the HTTP upgrade request itself.

### 6.1 Subprotocol-based auth

The client MUST pass the accesskey in the
`Sec-WebSocket-Protocol` header, prefixed with `accesskey.`:

```
GET /wss HTTP/1.1
Host: chat.vartalap
Upgrade: websocket
Connection: Upgrade
Sec-WebSocket-Key: <client-generated>
Sec-WebSocket-Version: 13
Sec-WebSocket-Protocol: accesskey.d4f5a1c9-1234-abcd-5678-ef01234abcde
```

Why the subprotocol header and not a query string or cookie:
- Query strings appear in nginx access logs; accesskeys would leak.
- Cookies require setting up cookie scope correctly for a non-
  browser client; subprotocol is universally supported by WS
  libraries on every platform.
- The `Sec-WebSocket-Protocol` header is the WS-native signaling
  channel and is consumed by the server pre-upgrade; it does not
  appear in subsequent frame logs.

### 6.2 Pre-upgrade validation

**Server MUST:**
1. Parse the `Sec-WebSocket-Protocol` header. If absent, malformed,
   or doesn't start with `accesskey.`, reject the upgrade with
   HTTP `401 Unauthorized` and the standard error envelope (§11):
   ```json
   {"error": {"code": "MISSING_ACCESSKEY", "message": "WebSocket subprotocol must carry accesskey"}}
   ```
2. Validate the accesskey against the `accesskeys` table. On
   invalid, expired, or revoked: reject with HTTP `401`:
   ```json
   {"error": {"code": "INVALID_ACCESSKEY", "message": "accesskey is not valid"}}
   ```
3. On success: complete the WS upgrade and echo the subprotocol back:
   ```
   HTTP/1.1 101 Switching Protocols
   Upgrade: websocket
   Connection: Upgrade
   Sec-WebSocket-Accept: <computed>
   Sec-WebSocket-Protocol: accesskey.<same-uuid>
   ```
4. Associate the connection with `(user_id, deviceId)`
   server-side. All op frames on this connection are authenticated
   as that `user_id`. Op frames MUST NOT carry a `user_id`
   field — the server derives it from the connection identity.

**Why pre-upgrade validation.** A WS connection that only validates
auth post-upgrade has a window where the connection counts toward
limits and consumes resources before being closed. Pre-upgrade
validation makes invalid-token traffic indistinguishable from a
malformed HTTP request — same handling, same metrics.

### 6.3 Mid-connection accesskey expiry

If the server detects an expired accesskey during op processing
(e.g., scheduled liveness check, or a downstream
`verifyAccessKey` returning invalid):

1. Server MUST emit a `reauth_required` WS frame:
   ```json
   { "type": "reauth_required" }
   ```
2. Server MUST close the connection with WebSocket close code
   **4001** ("accesskey expired, reauth required") and close
   reason `"accesskey_expired"`.
3. Any ops already accepted before expiry detection MUST stand —
   no rollback. Per-op ACKs for in-flight ops MAY be `auth_failure`
   for ops processed after the expiry detection window (see
   `SYNC_PROTOCOL.md` §15.4).

### 6.4 Mid-connection revocation

If the server revokes the accesskey while the connection is open
(e.g., `/session/revoke` was called from another client, or admin
intervention):

1. Server MUST emit a `reauth_required` frame.
2. Server MUST close with WebSocket close code **4002** ("session
   revoked") and close reason `"session_revoked"`.
3. The client SHOULD distinguish 4001 from 4002 — 4001 means
   "refresh and reconnect"; 4002 means "you are logged out, return
   to login screen."

### 6.5 Reserved WS close codes

| Code | Meaning | Client action |
|---|---|---|
| 1000 | Normal closure | Reconnect if app is foreground |
| 1001 | Going away (server restart) | Reconnect with backoff |
| 1006 | Abnormal closure (network) | Reconnect with backoff |
| 1008 | Policy violation | Log error; reconnect with backoff (likely client bug) |
| 1011 | Server internal error | Reconnect with backoff |
| 4001 | Accesskey expired | Refresh accesskey via §4.3, then reconnect |
| 4002 | Session revoked | Clear local credentials, return to login |
| 4003 | Phone rebind invalidation (see §9.4) | Refresh accesskey via §4.3, then reconnect with new credentials |

Codes 4000-4999 are reserved for application-defined meanings.
Server MUST NOT use codes outside the 4001-4003 range without
adding them to this table.

---

## 7. Contact discovery

Resolve a phone number (the user's contact-book entry) to a Vartalap
account. Used when the user opens "New chat" and selects a contact.

### 7.1 Privacy posture

The server does not learn plaintext phone numbers it doesn't already
know about. The client hashes phone numbers with SHA-256 before
sending; the server keys each hash with `PHONE_PEPPER` (§2.5) and
matches it against the phone keys in the `users` table, the only form
of a number it stores (decision 223).

This is a **soft privacy guarantee** — the hash space is small
enough (~10^10 possible E.164 numbers) that brute-force reversal is
trivial. The actual goal is:
- **Prevent casual log/breach exposure** of the user's contact list.
- **Prevent enumeration via discovery endpoint** by rate limit (§7.4).
- **Provide a bridge** to a stronger PSI scheme in v4 without
  breaking the discovery API shape.

PSI (private-set-intersection) is the proper fix. It is **deferred
to v4**. Do not redesign the v3.0 API on the assumption that it will
become PSI; the wire shape will likely change when PSI lands, and
that's fine.

A successful phone-hash match reveals only `(user_id, username)` —
never `phone` (§2.5) — to the requester, and only when the account's
discoverability (§7.7) lets this requester find it.

### 7.2 `POST /v3.0/contacts/lookup`

Look up a batch of phone hashes.

**Headers:** `Authorization: Bearer <accesskey>`
**Request body:**
```json
{
  "phoneHashes": [
    "5a8f2c1d…sha256_hex",
    "3b7e4a9c…sha256_hex"
  ]
}
```

| Field | Type | Required | Constraint |
|---|---|---|---|
| `phoneHashes` | array of strings | yes | SHA-256 hex (lowercase, 64 chars). 1-5,000 entries. Server rejects > 5,000 with `BATCH_TOO_LARGE`. |

**Hashing input.** The client MUST hash the canonical E.164
representation: leading `+`, country code, subscriber number, no
spaces, no formatting. Example:
```
SHA256("+919876543210") =
"5a8f2c1d3e4b6a7c9d8e0f1a2b3c4d5e6f7a8b9c0d1e2f3a4b5c6d7e8f9a0b1"
```
The server keys each hash with `PHONE_PEPPER` and matches the stored
phone keys (§2.5).

**Discoverability (§7.7).** A hash whose account is discoverable by
`nobody`, or by `chosen` without the requester's own number on its
list, is left out exactly like an unknown number. Every phone lookup
of the client comes here, a shared contact card's numbers too, so
every one respects it. A client that found someone earlier keeps its
cached match; the setting governs new lookups.

**Success response `200 OK`:**
```json
{
  "matches": [
    {
      "phoneHash": "5a8f2c1d…sha256_hex",
      "username": "alice_k",
      "user_id": "a3f2e8c5d"
    },
    {
      "phoneHash": "3b7e4a9c…sha256_hex",
      "username": null,
      "user_id": "b1c2d3e4f"
    }
  ]
}
```

| Field | Type | Meaning |
|---|---|---|
| `matches` | array | One entry per phone hash that resolved to a registered user. **Order is not preserved**; client matches by `phoneHash`. **Hashes that did not match are absent from the response** (negative results are not reported, only positive). |
| `matches[].phoneHash` | string | Echo of the input hash. |
| `matches[].username` | string \| null | The user's current username, or `null` only in the brief window before they complete the §2.4 mandatory username-pick step. |
| `matches[].user_id` | string | Canonical identity. **Client MUST cache this and use for all subsequent ops referencing the user.** |

**The username can change OR appear/disappear.** A subsequent
contact lookup of the same hash MAY return a different `username`
(rename), `null` (cleared), or a string where there was previously
`null` (set for the first time) — all for the same `user_id`. The
client MUST treat `user_id` as the identity, NOT `username` —
caching contacts as `(phoneHash → user_id)` is correct; caching as
`(phoneHash → username)` is a bug.

**Display.** Per §2.4 the client renders the contact-book name for
this contact, regardless of whether `username` is null. The
`username` field is informational (e.g., to show in a profile-
detail view) — it is not the primary display name.

### 7.3 What is NOT returned

- `phone`: the server does not echo plaintext phone (the client
  already has it).
- `displayName`, `avatarUrl`: profile data is fetched separately
  via §7.5 `GET /v3.0/users/<user_id>` once the client has the
  prefix. Keeps the contact-discovery surface narrow and the
  response small.

### 7.4 Quotas

Decision 208: at most 5,000 hashes per request, and no daily budget.
A per-day count blocks a real 2,000+ contact phonebook and delays
people who just joined, so the limits sit in the client instead:

- The client looks up only numbers it does not already know to be on
  Vartalap (no contact row with that `phone_hash`). Known numbers are
  never sent again.
- A number the lookup did not match cools down for 15 minutes before
  it is sent again.
- The client looks up at app start (when contacts permission is
  already granted) and whenever Contacts opens, so someone who just
  joined shows on the next start. More than 5,000 unknown numbers go
  in several requests.

The server adds only short windows (decision 223), never a daily
budget: 20 lookup requests a minute per account (`429 RATE_LIMITED`,
`retryAfterSec` 60), and 300 checks of `chosen` accounts a minute per
account (each costs a slow hash; past the budget those matches are
left out, and the client's 15 minute cooldown asks again). Signing up
needs a phone number and an OTP.

### 7.5 `GET /v3.0/users/<user_id>`

Fetch a user's public profile by prefix.

**Headers:** `Authorization: Bearer <accesskey>`

**Success response `200 OK`:**
```json
{
  "user_id": "a3f2e8c5d",
  "username": "alice_k",
  "displayName": "Alice K.",
  "avatarUrl": "https://media.vartalap/…/avatar.jpg",
  "statusText": "Off the grid"
}
```

`username`, `displayName`, `avatarUrl`, `statusText` MAY be `null`.
A user with no profile data set returns a record with `user_id`
populated and everything else `null` — that is a valid response,
not an error.

**No phone returned.** Once the requesting user has the
`user_id`, they have already done discovery (or were sent the
id in a fanout); the phone is irrelevant to subsequent
operations. The server MUST NOT include `phone` in this response.

**Privacy.** This endpoint is authenticated but does not gate by
"are these users in each other's contacts." Adding such gating is
deferred (it requires the client to share its contact graph with
the server, which conflicts with the privacy posture in §7.1).
v3.0 ships with the simple "any authenticated user can fetch any
public profile by prefix" rule.

**Errors:** `404 USER_NOT_FOUND` if the prefix is unrecognized or
belongs to a deleted account (the prefix tombstone is checked, see
§8.3).

### 7.6 `GET /v3.0/users/by-username/{username}` (added v1.1)

Resolve a username to a public profile. This is the discovery path
for the now-required, primary-public-identifier username (§2.4) —
the "find someone by their @handle" complement to §7.5's
by-`user_id` lookup and §7.2's by-phone-hash lookup.

**Headers:** `Authorization: Bearer <accesskey>`
**Query:** `?key=NNNN` — required only if the target user has a
`usernameKey` set (§4.5); omitted otherwise.

**Profile link / QR (client side, DECISIONS 152).** The profile QR
and link are `vartalap://u/<username>`, plus `?k=<key>` when the
owner's device knows its username key. The app resolves one with
this endpoint, passing `k` as `key`. Never the phone number (§2.5).

**Match.** Exact match, case-insensitive (`LOWER(username) =
LOWER(:input)`), consistent with the uniqueness rule in §2.4.

**Success response `200 OK`:** identical shape to §7.5
`GET /v3.0/users/<user_id>` — no `phone` (§2.5):
```json
{
  "user_id": "a3f2e8c5d",
  "username": "alice_k",
  "displayName": "Alice K.",
  "avatarUrl": "https://media.vartalap/…/avatar.jpg",
  "statusText": "Off the grid"
}
```

**Errors:** `404 USER_NOT_FOUND` if no active, non-tombstoned user
has that username, **or** if the user has a `usernameKey` set and
`?key=` is missing or does not match. The two cases are
**deliberately indistinguishable** — a wrong key MUST NOT be
reported differently from a nonexistent username, or the key stops
being a secret.

**The key gates discovery, not conversation.** Once this endpoint
has answered with a `user_id` the caller can open a DM with it
immediately: a DM id is derived from the pair and has no create
call to gate (`SYNC_PROTOCOL.md` §11.3). Making the handle
unresolvable to someone who does not hold the key is the only
place the key can do any work. Contacts resolved by phone hash
(§7.2) never encounter it at all.

**Rate limits.** Same class as contact-lookup (§7.4): 60/min/user,
5,000/day/IP. **Enumeration-resistance rationale:** unlike phone
hashes, usernames are public by design — for a user with no
`usernameKey`, this endpoint reveals nothing an attacker couldn't
already get by guessing handles and checking
`POST /v3.0/users/username/check` or the contact-book UI. For a
keyed user, the indistinguishable-404 rule above is the actual
defense; the rate limit still throttles brute-forcing the 4-digit
key space (10,000 combinations) against a known username.

---

### 7.7 `PUT /v3.0/users/me/discoverability` (decision 223)

Who may find this account by its phone number. Username lookup (§7.6)
is never affected.

**Headers:** `Authorization: Bearer <accesskey>`
**Request body:**
```json
{ "mode": "chosen", "phoneHashes": ["5a8f2c1d…sha256_hex"] }
```

| `mode` | Who finds the account through §7.2 |
|---|---|
| `everyone` | anyone with the number (exact match) |
| `chosen` | only the numbers in `phoneHashes` |
| `nobody` | nobody; by username only |

`phoneHashes` (SHA-256 hex like §7.2, at most 500) is required with
`chosen`, refused otherwise, and is the whole list each time. An
account that never chose is `everyone`. **Success `200 OK`:**
`{"mode": "chosen", "count": 1}` (distinct entries kept). 20 saves an
hour per account.

**Stored as tokens only.** Each entry is kept as
`scrypt(user_id + phone_key, salt = PHONE_PEPPER)`, with `phone_key`
the §2.5 key of the allowed number, so the list cannot be read back
and the server never needs the number. A lookup recomputes the
requester's token for each `chosen` match and checks it. Leaving
`chosen` deletes the tokens. The client keeps its own copy of the list
to show and edit; `GET /v3.0/users/me` returns only `discoverability`.

## 8. Logout and account deletion

### 8.1 Logout vs delete

Two different operations with different semantics:

| Operation | Endpoint | Effect |
|---|---|---|
| Logout | `POST /v3.0/auth/session/revoke` (§4.6) | Revokes credentials on this device. `user_id`, `username`, history, contacts, group memberships all preserved. User can log in again on the same or a different device. |
| Account delete | `POST /v3.0/users/me/delete` (§8.2) | Permanently removes the account. `username` and `user_id` are tombstoned; `phone` is released (becomes available for a new signup with a new account). |

### 8.2 `POST /v3.0/users/me/delete`

Permanently delete the authenticated user's account.

**Headers:** `Authorization: Bearer <accesskey>`
**Request body:**
```json
{
  "confirmation": "DELETE alice_k"
}
```

| Field | Type | Required | Constraint |
|---|---|---|---|
| `confirmation` | string | yes | Literal string `"DELETE "` followed by the user's current `username`. Server validates exact match. Reject with `INVALID_CONFIRMATION` otherwise. |

The confirmation string is intentionally human-typed and
case-sensitive. The client UI MUST present it as a typed-input
field, not a pre-filled or one-tap button. This is the
account-recovery boundary: there is no recovery for an accidentally
deleted account.

Username is always present at this point: `username` is required
(§2.4) and `POST /v3.0/users/me/delete` is not on the §2.4
gate-exempt list, so an account can only reach this endpoint with a
username already set. There is no phone fallback (phone is
strictly private, §2.5, and MUST NOT be surfaced in a
client-side-composed confirmation string either).

Example:
- User with `username: "alice_k"` types: `DELETE alice_k`

**Success response `200 OK`:**
```json
{ "status": true }
```

**Server side-effects, in order** (each cross-service step is best
effort and logged on failure; the account is gone once step 1 commits):
1. The `users` row becomes the tombstone: `deletedAt` is set and every
   other personal field is erased (`phone`, `phoneHash`, `displayName`,
   `avatarUrl`, `statusText`, `presence`, `lastSeenAt`,
   `usernameKeyHash`, `usernameChangedAt`, `createdAt`), and the DM
   contacts presence keeps (SYNC_PROTOCOL §22) go both ways. Only
   `user_id` and `username` remain, both reserved forever (8.3). Every lookup skips the row, so the phone is free for
   a fresh signup with a new `user_id` and `username: null`.
2. Every session is revoked and every device's published keys are
   deleted.
3. The gateway drops live WS connections (session revoked).
4. Every device's push topic is deleted (notification-ms).
5. The user leaves every group (channel-ms `/_internal/members/remove`),
   exactly as if they had left themselves: `ChannelMemberRemoved` to the
   members, who rotate the group key (decision 188); the owner role
   passes on, and an emptied group is deleted.
6. The current profile photo is deleted (media-ms
   `/_internal/files/delete`, only a file this user uploaded). Earlier
   photos were deleted when they were replaced.

An email request (decision 197) runs the same steps: the operator calls
profile-ms `POST /_internal/users/delete {phone, username}` from inside
the server, after checking the requester holds the number. `/_internal`
routes answer only on loopback.

**What persists about a deleted user:**
- Past message authorship in other users' local stores. Recipients
  who already received the user's messages keep them.
- The `(user_id, username)` tombstone, forever.
- Encrypted envelopes and message files already sent, until they
  expire: envelopes after their TTL (at most 30 days,
  `SYNC_PROTOCOL.md` §10.6), message files 30 days after they were
  last sent (decision 195).
- Database backups, for up to 7 days.

**What is permanently gone:**
- The user's own local data (the client deletes the account's
  database file on confirm, §8.4).
- Phone number, name, About, profile photo, sessions, keys, push
  registrations and group memberships.

### 8.3 Tombstone semantics

The tombstone is the `users` row itself, reduced to `(user_id,
username, deletedAt)` (8.2 step 1).

- A tombstoned `username` cannot be picked at signup (§3.2) or via
  `PATCH /v3.0/users/me` (§4.5): the unique index on `usernameLower`
  covers tombstones too.
- A tombstoned `user_id` cannot be assigned at signup (§2.3): the
  random pick is checked against every row, tombstones included.
- `GET /v3.0/users/<user_id>` (§7.5) returns `404
  USER_NOT_FOUND` for tombstoned prefixes — clients with cached
  references to a deleted user observe the deletion as a "user no
  longer exists" UI state, not a username collision.

The reason both `username` and `user_id` are tombstoned: the
`username` tombstone prevents impersonation ("DeletedAlice" is
gone, no one new takes it). The `user_id` tombstone is a
defense-in-depth: even if `users.user_id` is ever rebuilt or
restored from backup with a hole, the tombstone prevents
re-assignment.

### 8.4 The on-device store across logout and delete

The server keeps no message history, so a device's chats, messages
and contacts exist only in its local store. The client keeps one
database file per account, named by `user_id`
(`vartalap_v3_<user_id>.db`), and opens it only once the `user_id`
is known: from the restored session at boot, after OTP verify, or in
the background engine a push wake starts (which touches no store when
no one is signed in).

- **Logout** closes the account's store and keeps the file. A
  different account signing in on the device opens its own file and
  never sees the first one's data; signing back in with the same
  number (same `user_id`) reopens the file with its history intact.
- **Account delete** (§8.2) closes the store and deletes the file.
- Builds before this kept a single `vartalap_v3.db`, wiped at logout.
  At boot it is renamed to the restored session's file or, with no one
  signed in, deleted.

The session and profile fields in secure storage are still cleared at
logout; the server is the profile's source on the next login.

---

## 9. Phone rebind

When a user changes phone number, they MUST be able to keep their
account, history, contacts, and group memberships. Phone is a
login handle, not an identity (§2). The rebind flow proves
ownership of the new phone while authenticated on the old, then
swaps the bound phone column.

### 9.1 Flow overview

```
CLIENT (logged in, old accesskey)               SERVER
─────────────────────────────────               ──────
1. POST /v3.0/auth/phone/rebind/start
   { newPhone: "+919999988888" }                 →  validate new phone
                                                    not bound to another account
                                                 ←  { rebindSessionId, resendAfterSec, expiresInSec }
2. SMS arrives at +919999988888
3. POST /v3.0/auth/phone/rebind/verify
   { rebindSessionId, code }                     →  validate code
                                                    UPDATE users SET phone=:newPhone
                                                    WHERE user_id=:authenticated_prefix
                                                    invalidate sessions on old phone (none on new — same account)
                                                 ←  { user_id (echo), phone (new) }
```

**user_id is unchanged.** `username` is unchanged. All
references — message authorship, group memberships, contacts that
other users have cached — still resolve correctly.

### 9.2 `POST /v3.0/auth/phone/rebind/start`

**Headers:** `Authorization: Bearer <accesskey>`
**Request body:**
```json
{ "newPhone": "+919999988888" }
```

| Field | Type | Required | Constraint |
|---|---|---|---|
| `newPhone` | string | yes | E.164 format. Server rejects non-E.164 with `INVALID_PHONE_FORMAT`. Server rejects if `newPhone` equals the user's current `phone` with `SAME_PHONE`. A number bound to another `user_id` is texted like a free one; `PHONE_TAKEN` is answered only by rebind verify (decision 234). |

**Success response `200 OK`:**
```json
{
  "rebindSessionId": "01f0a3b4-7c2d-7000-8abc-def012345678",
  "resendAfterSec": 30,
  "expiresInSec": 600
}
```

Same shape as `/auth/otp/send`, but the session is bound to the
authenticated `user_id` server-side (the new phone is
remembered against this rebind session).

**Server MUST send SMS** to `newPhone` with the OTP code. The
old phone receives nothing (the user already has the accesskey;
no need to re-prove ownership of the old number).

### 9.3 `POST /v3.0/auth/phone/rebind/verify`

**Headers:** `Authorization: Bearer <accesskey>`
**Request body:**
```json
{
  "rebindSessionId": "01f0a3b4-7c2d-7000-8abc-def012345678",
  "code": "123456"
}
```

**Success response `200 OK`:**
```json
{
  "user_id": "a3f2e8c5d",
  "username": "alice_k"
}
```

**Server side-effects:**
1. Validate the OTP code, attempt count (§10), and that the
   `rebindSessionId` is bound to the authenticated `user_id`.
2. Once the code is proven (so the answer reveals nothing to a
   stranger): check that `newPhone` is not bound to another
   `user_id` (an existing account, or one that signed up between
   start and verify). On collision: reject with `PHONE_TAKEN`,
   the rebind is aborted.
3. `UPDATE users SET phone_key=:newPhoneKey WHERE user_id=:p` in a
   transaction.
4. Mark `rebindSessionId` consumed.
5. Accesskey and refresh token are **unchanged** — the rebind
   does not invalidate the current session. The client continues
   with the same credentials.

**Phone-rebind does not affect contact discovery for OTHER users
of this prefix.** Other users' cached `(phoneHash → user_id)`
mappings now point to the wrong hash. The proper resync is:
those clients re-hash their contact list periodically (§7.4 cache
TTL is 7 days). For users actively chatting with the rebinder,
the new phone is invisible — they reference by `user_id`,
which is unchanged.

### 9.4 Active sessions on the OLD phone after rebind

`user_id` is the session subject, not `phone`. The accesskey
issued before the rebind continues to work after it. There is no
"session on the old phone" — there are sessions on `(user_id,
deviceId)` pairs, all of which keep working.

If the rebind is performed on Device A, and the user has a session
on Device B that was created when the phone was the old number:
- Device B's accesskey continues to resolve to the same
  `user_id`.
- Device B is unaffected by the rebind.
- Device B will only learn the phone changed on next `GET
  /v3.0/users/me` or fanout that includes phone (none — phone is
  not in fanout payloads).

### 9.5 Account recovery (lost phone)

If the user loses access to BOTH the old and new phones (lost
device, lost SIM, ported number to a non-Vartalap-aware carrier),
the rebind flow is unavailable. **Account recovery in v3.0 is
manual:** the user emails an out-of-band recovery address
(documented in the app's support screen and on the website), the
operator reviews, and manually executes the phone update or
account deletion.

This is a deferred design: a self-service recovery flow (e.g.,
email verification fallback, recovery codes generated at signup)
is a v3.1+ topic. v3.0 ships with the manual path, documented as a
known limitation.

---

## 10. Rate limits

All limits are **TUNABLE** via `profile-ms` CLI flags. Defaults
below.

### 10.1 OTP send limits

| Scope | Limit | Window | Flag |
|---|---|---|---|
| Per phone | 3 sends | rolling 1h | `--otp-rate-phone-hour` |
| Per phone | 5 sends | rolling 24h | `--otp-rate-phone-day` |
| Per IP (IPv6: per /64) | 10 sends | rolling 1h | `--otp-rate-ip-hour` |
| Per IP (IPv6: per /64) | 30 sends | rolling 24h | `--otp-rate-ip-day` |
| Per install (`deviceId`, `/send` only) | 5 sends | rolling 24h | `--otp-rate-device-day` |
| All sends without a valid attestation, together (decision 278) | 20 sends | 1h | `--otp-rate-unattested-hour` (`OTP_RATE_UNATTESTED_HOUR`), with `--otp-attestation=on` (`OTP_ATTESTATION`) |

Decision 279: an IPv6 address counts as its /64 (a phone or a home gets a
whole /64, so per address it could rotate past the per-IP budgets), for
every per-IP budget. Each OTP 429 carries a message the app shows as is,
by `scope`: `phone` "Too many codes sent to this number…", `ip` "…from
this network…", `device` "…from this phone today…", `unattested` "Too
many sign-in attempts right now…". There is no cap on everyone together:
real sign-ups are never refused because others signed up.

Decision 282: a number the operator lists with a fixed code (the app
reviewers' sign-in in Play Console) spends none of these budgets: it
sends nothing, and its code is checked on the server.

Implementation: sliding-window counters in Redis, key
`otp:rate:phone:<phone>` and `otp:rate:ip:<ip>`. On in-memory
fallback (small deployments without Redis), limits apply per
`profile-ms` process — acceptable degradation for low-volume
deployments, documented as a horizontal-scaling gotcha.

On breach: HTTP `429 OTP_RATE_LIMITED` with `retryAfterSec`.

**Why three independent budgets.** Phone-hour and phone-day are
user-facing protections against SMS spam. IP-hour is an abuse
brake for an attacker cycling phone numbers from one host.

### 10.2 OTP verify limits

`/verify` is NOT rate-limited at the endpoint level. The
per-session attempt count (§10.3) is the right boundary: an attacker
trying to brute-force a 6-digit code needs to do it within the
session's `expiresInSec` (10 min default) and within the 5-attempt
cap, after which the session is locked and they need a fresh
`/send` (which IS rate-limited).

### 10.3 OTP attempt limit per session

5 wrong codes per session. On the 6th wrong submission:
- Server marks the session `locked`.
- Server returns HTTP `423 SESSION_LOCKED` with `retryAfterSec`
  set to remaining session lifetime.
- User must call `/send` to get a fresh session. The fresh `/send`
  counts toward the §10.1 phone limits.

### 10.4 Refresh-token limits

| Scope | Limit | Window |
|---|---|---|
| Per `(user_id, deviceId)` | 100 refreshes | rolling 1h |

A typical client refreshes at most once per session (proactively
when accesskey TTL drops below 48h). 100/hour is enormous headroom
that catches only pathological loops. On breach: HTTP `429
RATE_LIMITED`.

### 10.5 Contact discovery limits

See §7.4. (5,000 hashes per request, no daily budget, decision 208;
20 requests and 300 `chosen` checks a minute per account, decision 223.)

### 10.6 Profile update limits

| Scope | Limit | Window |
|---|---|---|
| Username changes per user | 1 | rolling 90 days (first-ever set is exempt; renames and clears consume the slot) |
| Other profile fields | 50 | rolling 1h |

Username churn is rate-limited because a username change is a
contact-cache invalidation event for everyone who has the old
name cached. Limiting to 5 per month is generous for legitimate
use and prevents harassment / impersonation games.

### 10.7 Phone-rebind limits

| Scope | Limit | Window |
|---|---|---|
| Per user_id | 3 rebinds | rolling 30 days |

Plus all the §10.1 OTP send limits apply to the rebind OTP.

### 10.8 Account-delete limits

No rate limit (it's a one-shot terminal operation), but the
confirmation string requirement (§8.2) is the human-friction brake.

### 10.9 Universal HTTP limits

Beyond the auth-specific limits above, nginx enforces:

| Scope | Limit |
|---|---|
| Request body size | 1 MiB |
| Concurrent connections per IP | 100 |
| Request rate per IP, all endpoints | 600/min |

These are not tunable per-endpoint; they catch shape-level abuse
that auth-specific limits don't see.

---

## 11. Error envelope and codes

### 11.1 Envelope shape

Every error response, on every endpoint, uses this shape:

```json
{
  "error": {
    "code": "OTP_RATE_LIMITED",
    "message": "Too many requests. Try again later.",
    "retryAfterSec": 1800,
    "scope": "phone"
  }
}
```

| Field | Type | Always present? | Meaning |
|---|---|---|---|
| `error.code` | string | yes | UPPER_SNAKE_CASE machine-readable code. Stable across versions. Client MUST handle unknown codes by surfacing `error.message` and treating as a generic retry-or-fail per HTTP status. |
| `error.message` | string | yes | Human-readable message in English. Suitable for logs and last-resort UI display. |
| `error.retryAfterSec` | integer | optional | Present on rate-limit and lock errors. Client MUST honor this minimum. |
| `error.scope` | string | optional | Disambiguates which limit was hit, for client UX. Values: `phone`, `ip`, `session`, `user`. |

`Content-Type: application/json; charset=utf-8` always.

### 11.2 Code reference

| HTTP | `code` | Endpoints | Meaning |
|---|---|---|---|
| 400 | `INVALID_PHONE_FORMAT` | OTP send, rebind start | `phone` not E.164 |
| 400 | `INVALID_USERNAME` | profile patch | `username` shape violation |
| 400 | `INVALID_USERNAME_KEY` | profile patch | `usernameKey` not 4 digits, or set while `username` is `null` |
| 400 | `INVALID_CONFIRMATION` | account delete | confirmation string mismatch |
| 400 | `INVALID_PUSH_ENDPOINT` | push topic | Endpoint not https, too long, has userinfo, or resolves to a non-public address (§5.1) |
| 400 | `INVALID_PUSH_KEYS` | push topic | `p256dh` / `auth` missing or malformed (§5.1) |
| 400 | `MALFORMED_REQUEST` | all | missing/extra fields, malformed JSON |
| 400 | `BATCH_TOO_LARGE` | contact lookup | > 5,000 hashes |
| 400 | `validation_failed` | all | catch-all schema rejection (lowercase intentionally; aligns with `SYNC_PROTOCOL.md` §8.4) |
| 401 | `MISSING_ACCESSKEY` | all authenticated | no Bearer header / no subprotocol |
| 401 | `INVALID_ACCESSKEY` | all authenticated | accesskey doesn't resolve, expired, or revoked |
| 401 | `INVALID_REFRESH_TOKEN` | session refresh | refresh token doesn't resolve, expired, or `deviceId` mismatch |
| 401 | `INVALID_CODE` | OTP verify, rebind verify | wrong OTP code |
| 403 | `USERNAME_REQUIRED` | all authenticated except the §2.4 gate-exempt list | `username` is `null`; client must complete `PATCH /v3.0/users/me` first |
| 404 | `SESSION_NOT_FOUND` | OTP verify, resend, rebind | unknown `sessionId` / `rebindSessionId` |
| 404 | `USER_NOT_FOUND` | GET /v3.0/users/*, GET /v3.0/users/by-username/* | prefix or username unrecognized, tombstoned, or (by-username) a `usernameKey` mismatch (§7.6, deliberately indistinguishable) |
| 409 | `USERNAME_TAKEN` | profile patch | username collides with active user or tombstone |
| 409 | `USERNAME_RESERVED` | profile patch | username is on the reserved-word list (§2.4) |
| 409 | `PHONE_TAKEN` | rebind verify only (decision 234) | newPhone is bound to another user_id |
| 409 | `SAME_PHONE` | rebind start | newPhone equals current phone |
| 410 | `SESSION_EXPIRED` | OTP verify | `sessionId` past `expiresInSec` |
| 410 | `SESSION_CONSUMED` | OTP verify | session already verified successfully |
| 410 | `RESEND_UNAVAILABLE` | OTP resend | the stored copy no longer decrypts (§3.3); call `/send` |
| 423 | `SESSION_LOCKED` | OTP verify | too many wrong codes (§10.3); resend required |
| 429 | `OTP_RATE_LIMITED` | OTP send | §10.1 limit hit; `retryAfterSec` present, `scope` set |
| 429 | `RATE_LIMITED` | all other | generic rate-limit code |
| 500 | `INTERNAL_ERROR` | all | server bug (operator alarm, e.g., user_id exhaustion §2.3) |
| 502 | `SMS_GATEWAY_ERROR` | OTP send, rebind start | downstream SMS gateway authoritatively refused (bad number, no credits) |
| 503 | `SMS_GATEWAY_UNAVAILABLE` | OTP send, rebind start | gateway unreachable; retry-eligible |

**Forward compat.** Servers MAY introduce new codes in this enum
without bumping the URL prefix. Clients MUST handle unknown codes
by:
- Reading `error.message` as fallback display text.
- Treating per HTTP status semantics (4xx = client request bad,
  5xx = server problem, retry).
- Logging the unknown code for debugging.

### 11.3 Intentional asymmetries

- `INVALID_CODE` is **401, not 400.** A wrong OTP code is an auth
  failure (the user failed to prove control of the phone), not a
  malformed-request error. Matters for UX: clients show wrong-code
  errors inline on the OTP-input field; show 400-class errors as
  form-validation messages.
- `SESSION_LOCKED` is **423, not 429.** 429 is rate-limiting
  (server pacing); 423 is locked-resource (session unusable until
  reset). Different client-side recovery — 429 means wait, 423
  means start over.
- `/verify` no longer takes a `username` field (see §3.2), so
  `USERNAME_TAKEN` is no longer reachable from the OTP path. It
  only arises on `PATCH /v3.0/users/me` (§4.5). Retrying the same
  PATCH with a different username is the recovery; the session
  is unaffected.

### 11.4 No information leaks

- `/send` MUST NOT distinguish "phone is registered" from "phone is
  unregistered" via HTTP status or error code. Both return the same 200
  body (decision 234; rate-limited via §10.1). The same holds for
  `/resend` and for rebind start (`PHONE_TAKEN` only at rebind verify).
- `/contacts/lookup` MUST NOT distinguish "no such user" from "user
  exists but has hidden their account" — there is no "hide account"
  feature in v3.0; if it lands later, it MUST be implemented as
  "absent from contact-lookup matches" (silent omission), not as
  an error code.

---

## 12. SmsSender interface

Preserved from v0.1 §8 unchanged. The pluggable interface keeps the
SMS gateway choice (Twilio vs sms-gate.app vs SMPP vs anything
else) deferred to deployment time.

```javascript
// services/profile-ms/auth-provider/sms-sender/sms-sender.js

class ISmsSender {
  /**
   * Send an SMS.
   * @param {{ phone: string, message: string, attemptId: string }} args
   * @returns {Promise<{ providerMessageId: string }>}
   * @throws {SmsGatewayError} on unrecoverable failure (bad number, no credits)
   * @throws {SmsGatewayUnavailableError} on transient failure (network, 5xx from gateway)
   */
  async send({ phone, message, attemptId }) {
    throw new Error('Not implemented');
  }

  async init() {}
  async dispose() {}
}
```

Implementations ship under `auth-provider/sms-sender/`:

- `sms-gate-app-sms-sender.js` (FOSS, old-phone-as-gateway via HTTP)
- `telegram-sms-sender.js` (testing without a SIM: each code goes to the
  operator's Telegram chat, who passes it on; decision 203)
- `mock-sms-sender.js` (keeps codes in memory; used by dev and
  the integration-test stub)

Picked via `--sms-sender=<code>` flag on `profile-ms`. Default
`mock` in dev config; production picks one based on the operator's
gateway choice.

**Message template:**
```
Your Vartalap code is 123456. Expires in 10 minutes. Do not share.
```

Keep under 160 chars so each OTP is a single SMS segment. English
only in v3.0; i18n is a v3.1+ topic that will require a per-user
language preference (currently absent — there's no locale on the
profile).

The `attemptId` field is the session's `sessionId` (or
`rebindSessionId`); the gateway implementation MAY use it for
gateway-side logging and dedup.

**Gateway error mapping.**
- `SmsGatewayError` → HTTP `502 SMS_GATEWAY_ERROR` (no retry; the
  number itself is bad or the account is out of credits).
- `SmsGatewayUnavailableError` → HTTP `503 SMS_GATEWAY_UNAVAILABLE`
  (retry-eligible; the gateway is temporarily unreachable).

The `/send` endpoint returns the appropriate HTTP code; the OTP
session is NOT created on either failure (so the user can retry
without a phantom session blocking them).

---

## 13. Integration points

This contract is implemented across three chat-server microservices
and consumed by one client package.

### 13.1 Server-side ownership

| Service | Owns | Endpoints |
|---|---|---|
| `profile-ms` | Identity, sessions, contacts, profile, account lifecycle | §3 (OTP), §4 (sessions, profile), §7 (contacts, incl. §7.6 by-username lookup), §8 (delete), §9 (rebind) |
| `notification-ms` | Push topic registry | §5 |
| `connection-gateway` | WebSocket handshake and pre-upgrade auth | §6 |

`message-ms`, `channel-ms`, `delivery-manager` are not auth services
but they consume the auth output: they receive the `user_id`
from `connection-gateway` (for WS-bound ops) or from the
`Authorization: Bearer` header validation (for REST-bound ops; they
delegate validation to `profile-ms` via an existing
`verifyAccessKey` internal call).

### 13.2 Client-side consumption

The Vartalap mobile client (`packages/auth_client/`, to be
created) implements:
- OTP send/verify/resend HTTP calls.
- Session refresh on the proactive 48h schedule.
- Profile fetch and patch.
- Contact-discovery lookup with local cache.
- Push topic registration (called after ntfy app subscribes the
  client to a topic).
- WebSocket connect with subprotocol auth (delegated to the
  transport package).
- Account delete and phone-rebind UX.

The `user_id` is consumed by:
- `packages/spike_sync/` for UUIDv7 generation
  (`SPIKE_B_SYNC.md` §4).
- `packages/transport/` for the `x-user` legacy header on routes
  that still use it.
- All op payloads that reference users — author, recipient, group
  member, fanout target.

### 13.3 Bootstrap order

A fresh client install performs:

**Required, in order:**
1. `POST /v3.0/auth/otp/send` (collect phone)
2. `POST /v3.0/auth/otp/verify` (collect 6-digit code)
3. `PATCH /v3.0/users/me` (`username`) — **mandatory, no skip**.
   Required whenever step 2 returns `isNew: true`, or whenever
   `GET /v3.0/users/me` returns `username: null` (e.g., a resumed
   signup). Every route other than the §2.4 gate-exempt list
   (`GET`/`PATCH /v3.0/users/me`, `POST /v3.0/users/username/check`,
   `POST /v3.0/auth/session/*`, `POST /v3.0/auth/phone/rebind/*`)
   returns `403 USERNAME_REQUIRED` until this completes.

After step 2 the client has `user_id`, `accesskey`, `refreshToken`,
but per step 3 cannot do much else until a username is set. WS
connection (§6) and sync (`SYNC_PROTOCOL.md`) are not gated by
username, so they can proceed in parallel with step 3.

**Optional follow-ups, any order, any time, can be deferred or
skipped (but not before step 3 completes):**

| Call | Purpose | Skip impact |
|---|---|---|
| `GET /v3.0/push/vapid` + `POST /v3.0/push/topic` | Register a Web Push endpoint (§5) | User receives messages only when foreground (no wake-on-message). Recommended right after the push choice on first launch. |
| `PATCH /v3.0/users/me` (`usernameKey`) | Optionally gate discovery of the username with a 4-digit key | Username stays discoverable by anyone who knows it (§7.6). |
| `PATCH /v3.0/users/me` (`displayName`, `avatarUrl`, `statusText`) | Profile metadata | Other users see fallback display per §2.4 resolution rule. |
| `POST /v3.0/contacts/lookup` | Find Vartalap-using contacts | The "new chat" picker has no contact suggestions; user can still start chats by phone if they know one. |

The client MUST prompt for a username immediately after step 2, with
no skip option (it is not optional, per §2.4), and SHOULD prompt for
push registration right after. There is no required state beyond
`(user_id, accesskey, refreshToken, username)`.

---

## 14. Security considerations

### 14.1 Token storage

- `accesskey`, `refreshToken`, `user_id`, `deviceId` MUST be
  stored in `flutter_secure_storage` (Android Keystore-backed).
- Plaintext SharedPreferences storage of any of these values is a
  v3 release blocker. Code review MUST flag this.

### 14.2 Transport

- All HTTP and WS traffic MUST be over TLS 1.2+.
- Server certificate pinning is **deferred to v3.1** — adds
  operational overhead (cert rotation breaks pinned clients
  unannounced); v3.0 relies on Android's system trust store.

### 14.3 Bearer token in WebSocket subprotocol

The `Sec-WebSocket-Protocol: accesskey.<token>` header carries the
accesskey in a place that:
- Does not appear in HTTP access logs (logged frame-level).
- Is consumed pre-upgrade so it does not appear in WS frame logs.
- Is sent over TLS.

Risk: a CDN or reverse proxy that logs request headers verbosely
would log the accesskey. Operators MUST scrub
`Sec-WebSocket-Protocol` from access-log formats. Documented as
operator obligation.

### 14.4 Phone-hash brute force

SHA-256 of an E.164 phone is trivially brute-forceable (~10^10
input space, modern hardware), so what the client sends protects
little. What the server stores is keyed with `PHONE_PEPPER`, kept
outside the database: a database copy alone reveals no number. With
the pepper too, numbers can be tested at HMAC speed; `chosen` lists
cost a scrypt per guess. The pepper cannot be rotated (the server has
no numbers to re-key; deployment README "Phone pepper"). The §7.4
limits and §7.7 discoverability are the defense against lookup
enumeration. PSI or OPRF lookup later closes the gap.

### 14.5 OTP code handling

- 6 digits, generated uniformly from `000000`-`999999` using a
  cryptographic RNG (`crypto.randomInt` in Node, NOT
  `Math.random`). Leading zeros preserved (stored as string).
- Verification uses a salted scrypt hash (`helper.hashSecret`), never plaintext.
- A separate AES-256-GCM encrypted copy supports same-code resend (§3.3).
  Use a random 12-byte nonce and 16-byte authentication tag, with the session id
  as associated data. The 32-byte `OTP_ENCRYPTION_KEY` stays outside the DB.
- Sessions expire after 10 minutes; Mongo's TTL index or the PostgreSQL
  60-second sweep removes them. Every request checks expiry before use.

### 14.6 SMS gateway sender ID

If the chosen gateway supports configurable sender ID, set it to
`Vartalap`. Reduces user confusion and SMS phishing risk (a code
arriving from a random shortcode is more likely to be ignored or
flagged). Operator concern — not enforced in code.

### 14.7 Username squatting

The 1-change-per-90-days limit (§10.6) prevents one user from
holding many usernames in rotation. Combined with the tombstone
permanence (§8.3), the surface for squatting and impersonation is
small but non-zero. v3.0 ships with this; v3.1 may add admin tools
to release a tombstoned name on operator review.

### 14.8 What v3.0 explicitly does NOT defend

- Sophisticated phone-number-takeover attacks (SIM swap,
  port-out fraud). Defense requires step-up verification (e.g.,
  passkey, security key) which is a v4+ feature.
- Coordinated mass-signup abuse. Hand-tuning rate limits and
  CAPTCHA on suspicious signup is a v3.1 operations concern.
- WebSocket DDoS. Connection-rate limiting is nginx's job and is
  not specified here.

---

## 15. Deferred to v3.1+

Acknowledged gaps. Client and server MUST NOT assume any of these
ship in v3.0.

- **A second concurrent device.** v3.0 = one active session per user.
  Everything *below* that cap is already built and is not deferred:
  the session subject is `(user_id, deviceId)` (§1.2, trim 12), the
  delivery registry, undelivered queue and push topic key per device,
  and fanout addresses devices rather than users — skipping only the
  sending device, so a user's own other devices are ordinary
  recipients. v3.1 raises `max_devices` above 1 and adds QR pairing;
  neither is a wire change, which is why the keying was not left to
  v3.1 to introduce.
- **Voice-call OTP fallback.** Some users can't receive SMS
  (landlines, VoIP). A `/send` option `{channel: "voice"}` with
  TTS code delivery is a v3.1 candidate.
- **Email OTP fallback.** Same shape, separate `SmsSender`-equivalent
  (`EmailSender`) implementation.
- **PSI contact discovery.** §7.1 covers the rationale.
- **Self-service account recovery.** Manual email recovery is the
  v3.0 fallback (§9.5).
- **Step-up authentication for sensitive ops.** Phone-rebind and
  account-delete currently require only the active accesskey;
  v3.1 may require fresh OTP for these.
- **Session pinning by IP / device fingerprint.** v3.0 trusts
  `(user_id, deviceId)` as the session boundary (§1.2); v3.1 may add
  IP-change anomaly detection.
- **i18n for SMS templates and error messages.** English-only in
  v3.0 (§12).
- **TLS certificate pinning.** §14.2.
- **Stateless WS authentication via signed token (JWT).** v3.0
  validates the WS handshake by looking up the accesskey against
  `profile-ms` (Redis cache + DB fallback). A future option is to
  issue a short-lived signed token (JWT, HS256/EdDSA) at OTP verify
  and on session refresh, and have `connection-gateway` validate the
  signature locally with no per-connect REST/cache call. **Considered
  and rejected for v3.0** — the upside (cheaper WS handshake) does
  not pay off at v3.0's expected scale (single-region, single-device,
  ≤100k concurrent WS), and `connection-gateway` already needs Redis
  for pub/sub fanout (`SYNC_PROTOCOL.md` §16) so "truly stateless
  gateway" is not achievable anyway. Revisit when WS connect p99 is
  measurably dominated by accesskey lookup, or when multi-region
  deployment puts `profile-ms` far from the gateway. If pursued, the
  natural shape is: long-ish TTL (≈1h) JWT issued alongside accesskey,
  client sends as the `Sec-WebSocket-Protocol` subprotocol, gateway
  validates signature only, mid-connection revocation continues to
  use the existing close-code-4002 server-push path (§6.4).

---

## 16. Appendix: example flows

### 16.1 Signup (new user)

```
1. CLIENT: POST /v3.0/auth/otp/send
   { phone: "+919876543210", deviceId: "01f0a3b4-…" }
   ← 200 { sessionId: "01f0…", resendAfterSec: 30,
           expiresInSec: 600 }

2. SMS arrives.

3. CLIENT: POST /v3.0/auth/otp/verify
   { sessionId: "01f0…", code: "123456",
     deviceId: "01f0a3b4-…" }
   ← 200 { status: true,
           user_id: "a3f2e8c5d",
           username: null,
           phone: "+919876543210",
           accesskey: "d4f5a1c9-…",
           refreshToken: "rt_8f7a…",
           accesskeyExpiresAt: 1747267200000,
           refreshTokenExpiresAt: 1752451200000,
           isNew: true }

4. CLIENT stores user_id, accesskey, refreshToken in
   flutter_secure_storage.
   At this point the user can already send and receive messages.

5. CLIENT opens WS (can happen in parallel with the optional
   follow-ups below):
   GET /wss
   Sec-WebSocket-Protocol: accesskey.d4f5a1c9-…
   ← 101 Switching Protocols
   ← Sec-WebSocket-Protocol: accesskey.d4f5a1c9-…

6. [MANDATORY, no skip] CLIENT: PATCH /v3.0/users/me
   Authorization: Bearer d4f5a1c9-…
   { username: "alice_k", displayName: "Alice K." }
   ← 200 { user_id: "a3f2e8c5d", username: "alice_k",
           phone: "+919876543210", displayName: "Alice K.",
           avatarUrl: null, statusText: null,
           createdAt: 1744675200000 }
   USER MAY NOT SKIP — until this succeeds, steps 7 and 8 (and
   everything else not on the §2.4 gate-exempt list) return
   403 USERNAME_REQUIRED. displayName MAY still be omitted/null.

7. [Optional, prompted] CLIENT fetches the VAPID key, registers with
   the chosen UnifiedPush distributor, then posts the endpoint:
   GET /v3.0/push/vapid  ← 200 { vapidPublicKey: "BOr6…" }
   POST /v3.0/push/topic
   Authorization: Bearer d4f5a1c9-…
   { endpoint: "https://ntfy.sh/upAbC123…", p256dh: "BNcR…",
     auth: "tBHI…" }
   ← 200 { status: true }
   USER MAY SKIP — messages arrive only when app is foreground.

8. [Optional] CLIENT: POST /v3.0/contacts/lookup
   Authorization: Bearer d4f5a1c9-…
   { phoneHashes: ["sha256(+919999988888)", …] }
   ← 200 { matches: [ { phoneHash: "…", username: "bob_t",
                        user_id: "b1c2d3e4f" },
                      { phoneHash: "…", username: null,
                        user_id: "c2d3e4f5a" } ] }
   USER MAY SKIP — no auto-suggest in "new chat" picker.
```

### 16.2 Returning user

```
1. CLIENT: POST /v3.0/auth/otp/send
   { phone: "+919876543210", deviceId: "01f0a3b4-…" }
   ← 200 { sessionId: "01f0…", resendAfterSec: 30,
           expiresInSec: 600 }

2. SMS arrives. (Identical to signup: nothing before /verify says the
   account exists, decision 234.)

3. CLIENT: POST /v3.0/auth/otp/verify
   { sessionId: "01f0…", code: "123456",
     deviceId: "01f0a3b4-…" }
   ← 200 { status: true,
           user_id: "a3f2e8c5d",
           username: "alice_k",
           phone: "+919876543210",
           accesskey: "new-accesskey",
           refreshToken: "rt_new",
           accesskeyExpiresAt: …,
           refreshTokenExpiresAt: …,
           isNew: false }
   (`username` reflects whatever the user has currently set, which
    may be null if they previously cleared it.)

4. CLIENT proceeds as in 16.1 from step 4. Steps 6-8 are still
   optional; CLIENT MAY re-register the push topic if it is a fresh
   install on a previously-used device.
```

### 16.3 Expired accesskey, proactive refresh

```
1. CLIENT detects accesskeyExpiresAt - now < 48h.

2. CLIENT: POST /v3.0/auth/session/refresh
   { refreshToken: "rt_8f7a…",
     deviceId: "01f0a3b4-…" }
   ← 200 { user_id: "a3f2e8c5d",
           accesskey: "fresh-accesskey",
           refreshToken: "rt_fresh",
           accesskeyExpiresAt: 1749859200000,
           refreshTokenExpiresAt: 1755043200000 }

3. CLIENT updates flutter_secure_storage with new tokens.

4. CLIENT continues using fresh accesskey on next requests.
   Old accesskey is invalid as of step 2; any in-flight WS
   connection using the old accesskey will hit reauth_required
   on the next op (§6.3) — client transparently reconnects.
```

### 16.4 Phone rebind

```
PRE-CONDITION: alice_k is logged in with phone=+919876543210,
               accesskey=d4f5a1c9-…, user_id=a3f2e8c5d.

1. CLIENT (alice taps "change phone" in settings):
   POST /v3.0/auth/phone/rebind/start
   Authorization: Bearer d4f5a1c9-…
   { newPhone: "+919999988888" }
   ← 200 { rebindSessionId: "01f1…", resendAfterSec: 30,
           expiresInSec: 600 }

2. SMS arrives at +919999988888.

3. CLIENT: POST /v3.0/auth/phone/rebind/verify
   Authorization: Bearer d4f5a1c9-…
   { rebindSessionId: "01f1…", code: "654321" }
   ← 200 { user_id: "a3f2e8c5d",
           username: "alice_k",
           phone: "+919999988888" }

4. CLIENT updates locally-cached phone display.
   accesskey, refreshToken, user_id UNCHANGED.
   All channel memberships, message authorship, contact entries
   for alice_k continue to work — they reference user_id.

5. Other users' contact caches still resolve sha256(+919876543210)
   to user_id=a3f2e8c5d for up to 7 days (§7.4 cache TTL),
   then re-hash and observe the new phone.
```

### 16.5 Account delete

```
PRE-CONDITION: alice_k is logged in (has set username "alice_k").

1. CLIENT (alice taps "delete account" in settings, types
   confirmation matching her current username):
   POST /v3.0/users/me/delete
   Authorization: Bearer d4f5a1c9-…
   { confirmation: "DELETE alice_k" }
   ← 200 { status: true }

2. CLIENT clears flutter_secure_storage and deletes the account's
   local store file (§8.4).
3. CLIENT returns user to OTP signup screen.

4. SERVER side-effects (in transaction):
   - INSERT INTO tombstones (user_id, username, deleted_at)
     VALUES ('a3f2e8c5d', 'alice_k', NOW())
   - DELETE FROM users WHERE user_id='a3f2e8c5d'
       (releases phone +919876543210)
   - DELETE FROM accesskeys, refresh_tokens, notification_topics
   - Drop active WS with code 4002.

5. The phone +919876543210 is now available for a fresh signup.
   A new signup creates a new user_id with username: null until
   the new user completes the mandatory username-pick step (§2.4);
   they cannot reuse 'alice_k' — it's tombstoned forever.

6. Other users' contact caches that reference user_id=a3f2e8c5d
   will, on next GET /v3.0/users/a3f2e8c5d, receive 404
   USER_NOT_FOUND. Their UI shows the §2.4 fallback for an
   unresolvable identity (the contact-book name they have for this
   person, if any, else a "deleted user" placeholder — never phone,
   which is strictly private).
```

There is no "no-username" variant: `username` is required (§2.4)
and `POST /v3.0/users/me/delete` is not on the gate-exempt list, so
every account that can reach this endpoint already has a username,
and `DELETE <username>` (§8.2) is the only confirmation form.

---

## 17. E2EE public-key directory (server foundation, 2026-10-20)

These endpoints are implemented on the production monolith. Client message
encryption is still pending: key registration alone does **not** enable E2EE.
All three endpoints require a valid accesskey and the username gate (§2.4).
The server stores public keys only; clients must verify signed-prekey signatures
against the identity key and apply their local identity-trust policy.

### 17.1 `PUT /v3.0/keys/me`

Registers or replenishes keys for the authenticated session's `(user_id,
deviceId)`. Request JSON cannot supply either owner identifier or any private
field. Unknown fields are rejected.

```json
{
  "identityKey": "<base64 33-byte Signal public key>",
  "registrationId": 42,
  "signedPreKey": {
    "id": 1,
    "publicKey": "<base64 33-byte Signal public key>",
    "signature": "<base64 64-byte signature>"
  },
  "preKeys": [{"id": 0, "publicKey": "<base64 33-byte Signal public key>"}]
}
```

Public keys use Signal's `0x05` prefix; encodings are canonical padded base64.
`registrationId` is an integer 1–16383. All prekey ids are integers 0–16777215.
`preKeys` is required, may be empty, contains no duplicate ids, and has at most
200 entries; the server holds at most 200 unclaimed prekeys for one device.

Within an identity generation, upload **strictly increasing new prekey ids**.
Ids at or below the greatest previously uploaded id are ignored on retry,
including consumed ids; retries cannot resurrect a one-time key. Replenish
with new ids. Keep the registration id stable for an identity. A signed-prekey
id cannot be overwritten with different key bytes/signature, and retrying an
older signed prekey does not roll back the currently published one.

Success `200` is the public bundle below, plus `preKeyCount`. The first upload
allocates a random UUID `generation`. Replenishment/rotation with the same
identity preserves it; a changed identity replaces the old generation and
retires its remaining public prekeys. Clients must pin identity keys and warn
about new/changed identities; this endpoint cannot make first-contact trust
safe against a malicious server.

Conflicts are `409 KEY_CONFLICT` or `409 PREKEY_CAPACITY`. A competing state
update that exhausts the bounded retry window returns `503 KEYS_BUSY`; retry
with backoff. Budget: 60 publications per account per hour. A concurrent
account deletion, or a newer login that signed this phone out (§3.2), purges
the registration instead of leaving an orphan bundle (`401`).

### 17.2 `GET /v3.0/keys/{userId}`

`userId` is the 9-character lowercase hex account id. Success `200`:

```json
{
  "devices": [{
    "deviceId": "<installation id>",
    "generation": "<UUID>",
    "identityKey": "<public key>",
    "registrationId": 42,
    "signedPreKey": {"id": 1, "publicKey": "<public key>", "signature": "<signature>"}
  }]
}
```

An existing account without registered keys returns an empty list. No one-time
prekeys, internal revisions or counters appear in this response. Unknown/deleted
accounts return `404 KEYS_NOT_FOUND`.

### 17.3 `POST /v3.0/keys/{userId}/claim`

Body: `{"deviceId":"<installation id>","generation":"<UUID from directory>"}`.
Success `200` is that public bundle plus `preKey: {id, publicKey}`. The selected
one-time key is removed in the same atomic revision update; concurrent claims
cannot receive the same key. If none remain, `preKey` is `null` (Signal's
signed-prekey-only initialization is possible; never substitute plaintext).
A missing device or stale generation returns `404 KEYS_NOT_FOUND`; refetch the
directory and apply the identity-trust policy before trying another generation.

Without `deviceId` and `generation` (decision 401) it takes a key of each device
the account has, in one request, and answers `{"devices": [<bundle with preKey>]}`,
empty when none has keys: a first message needs no directory read before it. A
server from before that answers `400`, and the client does the two requests.

Directory reads and claims share budgets of 1000 requests/account/hour and
2000 requests/IP/hour. Exceeded publication/read budgets return
`429 RATE_LIMITED`. The limits use the service's configured cache backend.

### 17.4 Persistence and lifecycle

Mongo `device_keys` has a unique `(user_id, deviceId)` index. PostgreSQL
`device_keys` has the same primary key and stores the record as JSONB. Both
replace only an expected revision, so upload, claim and replenishment races
preserve each other's updates. The internal revision is never returned.

Logout revokes the authentication session and push endpoint but retains the
published key generation, just as it retains the phone's local history. It
can still receive encrypted messages for later re-login on the same phone. A
login on another phone deletes every other device's keys (§3.2), so the
directory lists at most one device this release; a phone that signs in again
later re-publishes and gets a new generation. Account deletion purges every
published generation.
The server never receives private keys or attachment decryption keys.

### 17.5 Client encryption (enabled, decisions 183, 184, 188)

`vartalap_transport` exposes typed `AuthClient.publishDeviceKeys`,
`getDeviceKeys` and `claimDeviceKeys`; their JSON boundary validates key
sizes/prefixes, canonical encodings, ids, generations and duplicates, and a
claim must match the requested device/generation. The Signal library verifies
the signed prekey's signature when it builds a session from a claimed bundle.

`packages/vartalap_crypto` (plain Dart, shared with the mock server's simulated
users) holds the rest. `E2eeRecordStore` keeps serialized Signal state in the
account database, wrapped with a per-account key from secure storage:
ChaCha20-Poly1305 (version 2; version 1 AES-256-GCM records still open), AAD
binding version, account, namespace and record key, a random 12-byte nonce per
write. Mutations require the caller's SQLite `Transaction`; the library's
stores are built per transaction, so a failed decrypt rolls back everything the
library wrote (it saves a forged first message's identity before the MAC fails).

Each phone creates its identity on first open, publishes it with the newest
one-time prekeys at account open and when the username lands, tops the server
up below 20 and rotates its signed prekey every 30 days, keeping the previous
one. Message sealing, groups, re-sends and attachments are described in
SYNC_PROTOCOL §6a.7.

Identity pins are WhatsApp style (decision 184): one pin per `user_id`, never
per generation or device, since with one active phone per account (§3.2) a
contact's new phone is a new `deviceId`. A different identity is accepted,
replaces the pin and puts "X's security code changed" in every chat with them;
it never blocks sending. First contact adds nothing. Chat info's Encryption
row shows the 60-digit safety number (Signal's numeric fingerprint over both
identity keys). Linked devices later need a pin per device plus device approval.

Account startup initializes the records before the scheduler or inbound
receiver, through the same path in foreground and push-wake engines. Key
creation is serialized by the account database transaction. A random 32-byte
wrapping key is persisted in secure storage before the first encrypted record;
a key-check record detects lost, corrupt or substituted keys on reopen.
Existing records with an unavailable key never silently get replacement keys:
the account stays closed and the app shows "Can't unlock your messages" with
Try again and Reset encryption. Reset deletes this phone's crypto records and
wrapping key (chats stay) and the account reopens as a new identity. A push
wake skips the account instead of crashing. A fresh database replaces any
orphan keychain item left by an uninstall. Logout keeps the key; successful
account deletion removes it after the account writer teardown. Android
secure-storage errors do not reset the storage container. Crypto keys on Apple
platforms use non-synchronizing, device-only access after first unlock. Boot
discards an orphan saved auth session when its account DB is absent; login
opens the account DB before publishing its accesskey for a background engine.

Android disables automatic backup and excludes app data from cloud backup and
device transfer. iOS excludes the Documents directory before Flutter starts.
Physical backup/restore and locked background-wake checks remain release
gates. Secure-storage completion is not a proven power-loss durability
guarantee. Accepted without cross-engine locking: a push-wake engine that
still holds the database while the foreground deletes the account writes into
the unlinked file, which goes when it closes; its accesskey is already revoked
and its copy of the wrapping key dies with its isolate seconds later.

### 17.6 The quantum prekey (SYNC_PROTOCOL §6a.9)

`PUT /keys/me` also takes an optional

```json
"quantumPreKey": {"id": 1, "publicKey": "<base64 1569 bytes, first 0x08>", "signature": "<base64 64-byte signature>"}
```

a Kyber-1024 key signed by the identity key; one per device, not used up by a
claim. A higher id replaces it, a lower one is ignored, the same id with other
bytes is `409 KEY_CONFLICT`. An upload without one removes it: that phone is
back on a build that cannot use it.

The key is returned, as `quantumPreKey` (`null` when there is none), only to a
caller that asks: `GET /keys/{userId}?quantum=true`, `"quantum": true` in the
claim's body, or an upload that carried one. Apps from before it refuse a
bundle with a field they do not know, so it must never be sent unasked.

---

