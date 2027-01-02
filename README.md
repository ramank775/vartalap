# Vartalap

A private space for your family and close friends.

Vartalap is an Android messenger for the people closest to you. Nobody can
message you until you accept their invite, and it is simple enough for
parents and grandparents to use. This repository is the Flutter app; the
server is [ramank775/chat-server](https://github.com/ramank775/chat-server).

- Website: [vartalap.one9x.org](https://vartalap.one9x.org)
- Google Play: [com.one9x.vartalap](https://play.google.com/store/apps/details?id=com.one9x.vartalap)
- APK without Google code: [GitHub releases](https://github.com/ramank775/vartalap/releases)

Signing in needs an Indian (+91) mobile number. Android 7.0 or newer.

## Features

- **Only people you accept.** Someone who wants to chat sends an invite; you
  Accept, Decline, or Decline and block. Adding you to a group is an invite
  too.
- **Your number stays private.** It is never shown. You choose who can find
  you by it: everyone, only people you choose, or nobody. People can always
  find you by your exact @username.
- **Labels.** Family, Friends, Close or your own. They decide who sees your
  timeline posts and your last seen, and they stay on your phone.
- **Private timeline.** Text or photo posts for the labels you choose, in
  time order, no algorithm. Only you see who reacted. Posts last 24 hours.
- **Occasion albums.** An album in a chat for a wedding, a trip or a
  birthday; everyone in the chat can add photos. Kept for 90 days.
- **Live location** for 15 minutes, 1 hour or 8 hours, and optionally let
  someone you trust turn it on when they need to find you.
- **Chats and groups** (up to 100 people) with photos, videos and documents
  up to 25 MB, voice notes, contacts, locations and events.
- **Timed messages** that delete themselves, and **secure messages** (for
  things like passwords) that stay hidden until the other person unlocks
  them.
- **Simple for elderly users.** Find family from the phone's contacts, send
  a voice note when typing is hard, invite someone not yet on Vartalap by
  text message.
- Free, no ads, no analytics, no trackers.

## Builds

Four variants: app `dev` / `prod` times push `foss` / `gms`.

| Flavor | What it is |
| ------ | ---------- |
| `foss` | No Google or Firebase code at all. Notifications through a UnifiedPush app such as [ntfy](https://ntfy.sh/). The GitHub release APK (`prodFoss`). |
| `gms`  | The same app plus Firebase Cloud Messaging only, for optional Google Play services push. The Play Store build (`prodGms`). |
| `prod` | App id `com.one9x.vartalap`. |
| `dev`  | App id `com.one9x.vartalap.dev`, named "Vartalap Dev", installs beside the release app. |

All builds are the same app and talk to each other. `scripts/degoogle_gate.sh`
(run in CI on every change and on every release APK and bundle) fails any
change that puts Google code into `foss`. Min SDK 24 (Android 7.0), target
SDK 36.

## Build and run

Needs Flutter (CI uses 3.47.9, stable channel), the Android SDK with an NDK
and Java 17, and for the core in Rust (`packages/vartalap_core`)
[rustup](https://rustup.rs), which fetches the right compiler by itself, and
`protoc`, `cmake` and `libclang`. Debug and release builds both sign with the keystore named in
`android/key.properties` (`storePassword`, `keyPassword`, `keyAlias`,
`storeFile`; not in git), so create one for your own key.

```bash
git clone https://github.com/ramank775/vartalap.git
cd vartalap
flutter pub get
flutter run --flavor devFoss    # or devGms for Google push
```

Without `--dart-define` values the app talks to the production server,
`vartalapapp.one9x.com`. To use your own
[chat-server](https://github.com/ramank775/chat-server) (its local stack
listens on port 8085; `10.0.2.2` is the host as seen from the Android
emulator):

```bash
flutter run --flavor devFoss \
  --dart-define=API_URL=http://10.0.2.2:8085 \
  --dart-define=WS_URL=ws://10.0.2.2:8085/wss
```

Or run the in-repo mock server, which accepts any 6-digit OTP, and point the
app at port 9777 the same way:

```bash
dart run tools/mock_server.dart --port 9777
```

Release builds:

```bash
flutter build apk --release --flavor prodFoss
python3 scripts/firebase_config.py <google-services.json>   # prodGms needs the Firebase config
flutter build appbundle --release --flavor prodGms
```

`scripts/firebase_config.py` writes `android/app/src/prodGms/res/values/firebase.xml`
(not in git); a `prodGms` release refuses to build without it.

## Tests

What CI runs (`.github/actions/check`):

```bash
bash scripts/degoogle_gate.sh
flutter pub get
for d in packages/*/ tools/; do (cd "$d" && dart pub get); done
flutter analyze
flutter test $(find test -name '*_test.dart' ! -path 'test/integration/*')
for d in packages/*/; do [ -d "$d/test" ] || continue; (cd "$d" && dart test); done
(cd tools && dart analyze)
```

Against a running chat-server stack (two client stacks in process, the dev
OTP endpoint):

```bash
flutter test test/integration/real_server_test.dart \
  --dart-define=REAL_SERVER_URL=http://localhost:8085
```

`test/integration/real_keys_test.dart` does the same with two phones on the Rust
core (`REAL_SERVER_URL` in the environment).

`integration_test/smoke_test.dart` drives the real UI on an emulator; the
command is in its header.

## How it works

- `lib/`: the app. `packages/`: `vartalap_store` (the SQLite local store),
  `vartalap_sync` (outbound op scheduler), `vartalap_transport` (WebSocket
  and REST, auth), `vartalap_proto` (generated protobuf wire schema) and
  `vartalap_core`, the core in Rust: on Android it encrypts, stores, sends and
  receives, and answers a push without starting Flutter. `vartalap_crypto` and
  `libsignal_protocol_dart` (our patched copy of the pure Dart Signal library)
  do that where the core cannot. `tools/`: the mock server.
  `docs/`: architecture and sync protocol notes.
- Chat history lives on the phone. The server keeps each message for up to
  30 days so the recipient's phone can collect it, then deletes it.
- One-to-one chats use Signal protocol sessions, with quantum-safe keys between
  phones that both have them; groups use Sender Keys.
  Photos, voice notes and files are encrypted on the phone before upload,
  and their key travels inside the message. The server relays ciphertext.
  Timeline posts, album photos, profiles and group names are not end-to-end
  encrypted. The [privacy policy](https://vartalap.one9x.org/privacy-policy)
  lists exactly what the server stores and can see.
- Push: a small wake-up with no message content, through a UnifiedPush app
  (Web Push) or, on `gms` builds when the user picks it, Firebase Cloud
  Messaging. The app then fetches the message itself.

## Releases

Version and build number are in `pubspec.yaml` (`3.0.1+90`: versionName
3.0.1, versionCode 90). Pushing a `v*` tag makes CI check the code, build the
signed `prodGms` bundle and `prodFoss` APK, verify the signing key and the
degoogle gate on both, and upload them with R8 mapping files as a workflow
artifact. The bundle goes to Play Console and the foss APK (with
`SHA256SUMS`) to the GitHub release by hand.

v3.0.0 was released on 2026-11-29: the GitHub release
[v3.0.0](https://github.com/ramank775/vartalap/releases/tag/v3.0.0) carries
the foss APK, and Google Play gets 3.0.1 (build 90).

Work happens on the `v3.0` branch; `master` follows it at releases. The v2
app is on the `v2` branch. Vartalap 3.0 is a fresh start: v2 chats and logins
do not carry over, and 3.0 cannot exchange messages with v2. Settings ›
Account › Download v2 chats saves a copy of the old chats.

## Contributing

See [CONTRIBUTING.md](./CONTRIBUTING.md) and the
[Code of Conduct](./CODE_OF_CONDUCT.md) (Contributor Covenant).

- Bugs: [open an issue](https://github.com/ramank775/vartalap/issues/new?assignees=&labels=bug&template=bug_report.md&title=%5BBUG%5D)
  or email reports-vartalap@one9x.org (where the app's crash and connection
  reports go).
- Feature ideas: [feature request](https://github.com/ramank775/vartalap/issues/new?assignees=&labels=enhancement&template=feature_request.md&title=%5BFEAT%5D).
- Security issues: see [SECURITY.md](./SECURITY.md) (security@one9x.org).

## Links

- [Privacy policy](https://vartalap.one9x.org/privacy-policy)
- [Terms of use](https://vartalap.one9x.org/terms)
- [Delete your account](https://vartalap.one9x.org/delete-account)
- [Server: ramank775/chat-server](https://github.com/ramank775/chat-server)

## License

[GPL-3.0](./LICENCE)

## Contact

vartalap@one9x.org, also for complaints to our Grievance Officer (see the
[privacy policy](https://vartalap.one9x.org/privacy-policy#grievance)).
