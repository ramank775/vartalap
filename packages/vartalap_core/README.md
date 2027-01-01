# The core, and Vartalap on it

Rust, built into the Android app by `hook/build.dart`.

| `rust/` | Knows |
|---|---|
| `crypto` | How a message is encrypted, for several devices a person. Nothing of what is in it. |
| `core` (`courier`) | Our chat server's envelope, and everything between two phones: open it, take nothing twice, ask again for one that is lost, the queue of what goes out, a push that finds the app closed. |
| `vartalap` | What is in a message, where it is kept, receipts, groups, and what a notification says. The library the phone loads. |

`vartalap` uses `core`, and `core` uses `crypto`, never the other way round. A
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
