# The core, and Vartalap on it

Rust, built into the Android app by `hook/build.dart`.

| `rust/` | Knows |
|---|---|
| `crypto` | How a message is encrypted, for several devices a person. Nothing of what is in it. |
| `core` (`courier`) | Our chat server's envelope, and everything between two phones: open it, take nothing twice, ask again for one that is lost, the queue of what goes out (`turn` for an app that is open), a push that finds the app closed. |
| `net` | HTTPS to one server, its question in the first packet (TLS early data) once it has been there before. |
| `vartalap` | What is in a message, where it is kept, receipts, groups, attachments, and what a notification says. The library the phone loads. |

While the app is open, `lib/` is its way in: `Core` has the library do one thing
at a time on a thread of its own, JSON in and out. What goes over the socket is
sent that way (`CoreSender` in `packages/vartalap_sync`): the core says what, and
the app is its wire. Only what the server holds for us the core fetches itself,
for the early data (`Core.fetch`). With the app closed, or before Flutter is up,
Kotlin calls it (`Core.kt`).

`vartalap` uses `core` and `net`, and `core` uses `crypto`, never the other way round. A
new kind of message changes only `vartalap`, and `docs/proto`, from which the
Dart and the Rust types are both made.

## Another app on the core

`rust/core/tests/another_app.rs` is one, whole: a tally people keep together,
whose messages are four bytes. An app gives the core a type with `courier::App`,
which says what to do with a message's bytes, who is in a group, and how an op
goes out; with `wake::Wakes` a push to the closed app works too. What the app
stores is in one transaction with the message: both are kept or neither.

The two are joined when the app is built, so an app pays nothing for it on the
phone. An `App` written in Dart is possible while the app runs, but a closed app
has no Dart: a push would have to start Flutter first.

The encryption contains Signal's library (AGPL-3.0), and the rest is GPL-3.0: an
app given to people with this in it has to be open source too.
