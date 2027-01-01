//! Several devices to a person, and a server that is not to be trusted. That
//! phones on the Dart code read this and are read by it is tested from there
//! (test/services/rust_crypto_test.dart).

use std::collections::HashMap;
use std::time::{Duration, SystemTime};

use prost::Message;

use crate::curve;
use crate::proto::{IdentityKeyPair, PreKeyRecord, SignedPreKeyRecord};
use crate::*;

struct Phone {
    user: &'static str,
    id: String,
    rows: HashMap<(String, String), Vec<u8>>,
    /// Published by a phone that speaks the new version.
    quantum: Option<QuantumKey>,
    /// Its disk fails.
    broken: bool,
}

impl Records for Phone {
    fn read(&self, namespace: &str, key: &str) -> Result<Option<Vec<u8>>> {
        if self.broken && namespace == "signal_session" {
            return Err(Error::Storage("the disk".into()));
        }
        Ok(self.rows.get(&(namespace.into(), key.into())).cloned())
    }
    fn write(&mut self, namespace: &str, key: &str, value: &[u8]) -> Result<()> {
        self.rows
            .insert((namespace.into(), key.into()), value.to_vec());
        Ok(())
    }
    fn remove(&mut self, namespace: &str, key: &str) -> Result<()> {
        self.rows.remove(&(namespace.into(), key.into()));
        Ok(())
    }
}

const GROUP: &str = "0190aaaa-bbbb-7ccc-8ddd-eeeeffff0001";

fn phone(user: &'static str, number: u8) -> Phone {
    let id = format!("0190aaaa-0000-4000-8000-0000000000{number:02x}");
    let mut phone = Phone {
        user,
        id,
        rows: HashMap::new(),
        quantum: None,
        broken: false,
    };
    own_keys(&mut phone, 0, false).unwrap();
    phone
}

/// A phone that speaks the new version too.
fn new_phone(user: &'static str, number: u8) -> Phone {
    let mut phone = phone(user, number);
    phone.quantum = Some(quantum_key(&mut phone, SystemTime::now()).unwrap());
    phone
}

/// The kind of each device's part, or of a message to one.
fn kinds(sealed: &[u8]) -> Vec<u8> {
    let (mut kinds, mut rest) = (vec![], &sealed[4..]);
    if sealed[2] != 6 {
        return vec![sealed[2]];
    }
    for _ in 0..sealed[3] {
        kinds.push(rest[16]);
        rest = &rest[19 + u16::from_be_bytes([rest[17], rest[18]]) as usize..];
    }
    kinds
}

impl Phone {
    fn bundle(&self) -> Bundle {
        let get = |ns: &str, key: &str| self.read(ns, key).unwrap().unwrap();
        let signed = SignedPreKeyRecord::decode(&get("signed_prekey", "1")[..]).unwrap();
        // used up by whoever wrote first: the server then gives none
        let one_time = self.read("prekey", "1").unwrap();
        let one_time = one_time.map(|key| PreKeyRecord::decode(&key[..]).unwrap());
        Bundle {
            registration_id: u32::from_be_bytes(get("self", "registration").try_into().unwrap()),
            identity: self.device().identity,
            signed_pre_key_id: 1,
            signed_pre_key: signed.public_key().to_vec(),
            signature: signed.signature().to_vec(),
            pre_key: one_time.map(|key| (1, key.public_key().to_vec())),
            quantum: self.quantum.clone(),
        }
    }

    fn device(&self) -> Device {
        let identity = self.read("self", "identity").unwrap().unwrap();
        let identity = IdentityKeyPair::decode(&identity[..])
            .unwrap()
            .public_key()
            .to_vec();
        Device {
            id: self.id.clone(),
            identity,
        }
    }

    fn context(&self, op: u8, peer: &str) -> Context {
        Context {
            op_id: format!("0190aaaa-1111-7000-8000-0000000000{op:02x}"),
            channel_id: if peer.is_empty() {
                GROUP.into()
            } else {
                "dm".into()
            },
            sender_user: self.user.into(),
            sender_device: self.id.clone(),
            peer: peer.into(),
            ..Default::default()
        }
    }

    /// Seals for all of [to], on their sessions or, without one, new ones.
    fn seal(&mut self, context: &Context, payload: &[u8], to: &[&Phone]) -> Vec<u8> {
        let bundles: Vec<Option<Bundle>> = to
            .iter()
            .map(|p| {
                let known = version(self, p.user, &p.id).unwrap();
                // as the app: an old session moves over once both have a key
                let both_new = self.quantum.is_some() && p.quantum.is_some();
                let stay = match known {
                    None => false,
                    Some(Version::Old) => !both_new,
                    Some(Version::New) => true,
                };
                let mut bundle = p.bundle();
                bundle.quantum = bundle.quantum.filter(|_| both_new);
                (!stay).then_some(bundle)
            })
            .collect();
        let targets: Vec<Target> = to
            .iter()
            .zip(&bundles)
            .map(|(p, bundle)| Target {
                user: p.user,
                device: &p.id,
                claimed: bundle.as_ref(),
            })
            .collect();
        seal_devices(self, context, payload, "", &targets)
            .unwrap()
            .0
    }

    fn open(&mut self, context: &Context, sealed: &[u8]) -> Result<Opened> {
        let me = self.id.clone();
        let before = self.rows.clone();
        let opened = open(self, &me, context, sealed);
        if opened.is_err() {
            self.rows = before;
        }
        opened
    }
}

type Make = fn(&'static str, u8) -> Phone;

#[test]
fn every_device_opens_one_message_and_answers() {
    every_device_opens(phone, phone);
    every_device_opens(phone, new_phone);
    every_device_opens(new_phone, new_phone);
}

fn every_device_opens(old: Make, new: Make) {
    let (mut phone_a, mut tablet_a) = (new("alice", 1), old("alice", 2));
    let (mut phone_b, mut tablet_b) = (new("bob", 3), old("bob", 4));
    let mut stranger = new("bob", 5);
    for (op, payload) in [
        vec![],
        b"short".to_vec(),
        vec![b'x'; 64],
        vec![b'x'; 65],
        vec![b'x'; 5000],
    ]
    .iter()
    .enumerate()
    {
        let context = phone_a.context(op as u8, "bob");
        let sealed = phone_a.seal(&context, payload, &[&phone_b, &tablet_b, &tablet_a]);
        if payload.len() == 5000 {
            // until a device answers, the new version repeats its 1.6 KB key
            let each = if phone_b.quantum.is_some() { 2000 } else { 250 };
            assert!(
                sealed.len() < 5000 + 3 * each,
                "sealed once, not three times: {}",
                sealed.len()
            );
        }
        for device in [&mut phone_b, &mut tablet_b, &mut tablet_a] {
            assert_eq!(device.open(&context, &sealed).unwrap().payload, *payload);
            // staged: a second delivery opens too, until it was stored
            assert_eq!(device.open(&context, &sealed).unwrap().payload, *payload);
            applied(device, &context).unwrap();
            assert_eq!(device.open(&context, &sealed), Err(Error::Duplicate));
        }
        assert_eq!(
            stranger.open(&context, &sealed),
            Err(Error::Invalid("not for this device"))
        );

        let context = tablet_b.context(100 + op as u8, "alice");
        let sealed = tablet_b.seal(&context, payload, &[&phone_a, &tablet_a, &phone_b]);
        for device in [&mut phone_a, &mut tablet_a, &mut phone_b] {
            assert_eq!(device.open(&context, &sealed).unwrap().payload, *payload);
        }
    }
}

#[test]
fn the_server_can_change_nothing_unseen() {
    nothing_unseen(phone);
    nothing_unseen(new_phone);
}

fn nothing_unseen(phone: Make) {
    let (mut a, mut b, mut tablet) = (phone("alice", 1), phone("bob", 2), phone("bob", 3));
    let (one, two) = (a.context(1, "bob"), a.context(2, "bob"));
    let (long, other) = (vec![b'x'; 500], vec![b'y'; 500]);
    let first = a.seal(&one, &long, &[&b, &tablet]);
    let second = a.seal(&two, &other, &[&b, &tablet]);
    let content = 500 + 16;
    let cut = first[..first.len() - content].to_vec();
    let swapped = [&cut[..], &second[second.len() - content..]].concat();
    for bad in [cut, swapped] {
        assert_eq!(b.open(&one, &bad), Err(Error::Invalid("content")));
    }
    let length = |at: usize| u16::from_be_bytes([first[at + 17], first[at + 18]]) as usize;
    let other_part = 4 + 19 + length(4);
    let other_message = other_part + 19..other_part + 19 + length(other_part);
    assert_eq!(other_message.end, first.len() - content);
    let before = b.rows.clone();
    for at in 0..first.len() {
        b.rows = before.clone();
        let mut bad = first.clone();
        bad[at] ^= 1;
        match b.open(&one, &bad) {
            Ok(opened) => assert_eq!(opened.payload, long, "byte {at}"),
            // a changed message to another device is not ours to notice
            Err(_) => assert!(!other_message.contains(&at), "byte {at}"),
        }
        assert!(tablet.open(&two, &bad).is_err());
    }
    // content put on a message that had none
    let three = a.context(3, "bob");
    let short = a.seal(&three, b"short", &[&b, &tablet]);
    assert_eq!(
        tablet.open(&three, &[&short[..], b"more"].concat()),
        Err(Error::Invalid("content"))
    );
    assert_eq!(tablet.open(&three, &short).unwrap().payload, b"short");
}

#[test]
fn only_the_main_phone_adds_a_device() {
    let (mut a, main, mut tablet, mut planted) = (
        phone("alice", 1),
        phone("bob", 2),
        phone("bob", 3),
        phone("bob", 4),
    );
    let alone = sign_devices(&main, "bob", 1, &[main.device()]).unwrap();
    let both = sign_devices(&main, "bob", 2, &[main.device(), tablet.device()]).unwrap();
    assert!(!accept_devices(&mut a, "bob", &alone).unwrap());
    assert!(!accept_devices(&mut a, "bob", &both).unwrap());
    assert_eq!(
        devices(&a, "bob").unwrap(),
        [main.device(), tablet.device()]
    );

    // the server's own additions: unsigned, signed by the added one, for
    // someone else, or an old list to hide a removal
    let mut forged = both.clone();
    *forged.last_mut().unwrap() ^= 1;
    assert!(accept_devices(&mut a, "bob", &forged).is_err());
    assert!(sign_devices(&planted, "bob", 3, &[main.device(), planted.device()]).is_err());
    assert!(accept_devices(&mut a, "carol", &both).is_err());
    assert_eq!(
        accept_devices(&mut a, "bob", &alone),
        Err(Error::Invalid("an old device list"))
    );
    assert_eq!(devices(&a, "bob").unwrap().len(), 2);

    // a listed device is no new security code, one that is not listed is
    let context = tablet.context(1, "alice");
    let sealed = tablet.seal(&context, b"hi", &[&a]);
    assert!(!a.open(&context, &sealed).unwrap().identity_changed);
    let context = planted.context(2, "alice");
    let sealed = planted.seal(&context, b"hi", &[&a]);
    assert!(a.open(&context, &sealed).unwrap().identity_changed);

    // a new main phone starts over, and the chat says so
    let next = phone("bob", 6);
    let list = sign_devices(&next, "bob", 1, &[next.device()]).unwrap();
    assert!(accept_devices(&mut a, "bob", &list).unwrap());
    assert_eq!(devices(&a, "bob").unwrap(), [next.device()]);
}

#[test]
fn a_group_key_reaches_every_device() {
    group_key_reaches(phone, Version::Old);
    group_key_reaches(new_phone, Version::New);
}

fn group_key_reaches(phone: Make, version: Version) {
    let (mut a, mut b, mut tablet) = (phone("alice", 1), phone("bob", 2), phone("bob", 3));
    let id = a.id.clone();
    let key = group_key(&mut a, GROUP, "alice", &id, version).unwrap();
    let hand_out = a.context(1, "bob");
    let sealed = a.seal(&hand_out, &key, &[&b, &tablet]);
    let mut sent: Vec<_> = (2..8)
        .map(|op| {
            let context = a.context(op, "");
            let text = [b"to all ", &[op][..]].concat();
            let message = seal_group(&mut a, &context, &text, "", version).unwrap();
            (context, text, message)
        })
        .collect();
    sent.reverse(); // the last one first
    for device in [&mut b, &mut tablet] {
        assert!(device.open(&sent[0].0, &sent[0].2).is_err(), "no key yet");
        assert_eq!(device.open(&hand_out, &sealed).unwrap(), Opened::default());
        for (context, text, message) in &sent {
            assert_eq!(device.open(context, message).unwrap().payload, *text);
            applied(device, context).unwrap();
            assert_eq!(device.open(context, message), Err(Error::Duplicate));
        }
        // another member cannot pass it off as theirs
        let mut stolen = sent[0].0.clone();
        stolen.sender_user = "carol".into();
        assert!(device.open(&stolen, &sent[0].2).is_err());
    }
}

/// [from] writes to [to], who reads it; the kind it went in.
fn say(from: &mut Phone, to: &mut Phone, op: u8) -> u8 {
    let context = from.context(op, to.user);
    let sealed = from.seal(&context, &[op], &[&*to]);
    let opened = to.open(&context, &sealed).unwrap();
    assert_eq!(opened.payload, [op]);
    assert!(!opened.identity_changed, "the same phone, the same code");
    applied(to, &context).unwrap();
    kinds(&sealed)[0]
}

#[test]
fn a_chat_moves_to_the_new_version_and_back() {
    let (mut a, mut b) = (phone("alice", 1), phone("bob", 2));
    assert_eq!([say(&mut a, &mut b, 1), say(&mut b, &mut a, 2)], [1, 2]);
    // both update; one from before is still on its way
    let late = b.context(3, "alice");
    let late_sealed = b.seal(&late, b"late", &[&a]);
    for phone in [&mut a, &mut b] {
        phone.quantum = Some(quantum_key(phone, SystemTime::now()).unwrap());
    }
    assert_eq!([say(&mut a, &mut b, 4), say(&mut b, &mut a, 5)], [7, 8]);
    assert_eq!(a.open(&late, &late_sealed).unwrap().payload, b"late");
    assert_eq!([say(&mut a, &mut b, 6), say(&mut b, &mut a, 7)], [8, 8]);

    // b goes back to a build that knows only the old one, and says so by its
    // published keys, which a claims when b asks for a message again
    b.quantum = None;
    b.rows.retain(|(ns, _), _| ns != "signal_session");
    let (context, bundle) = (a.context(8, "bob"), b.bundle());
    let sealed = seal_dm(&mut a, &context, b"back", "", Some((&b.id, &bundle))).unwrap();
    assert_eq!((kinds(&sealed.0), sealed.1), (vec![1], false));
    assert_eq!(b.open(&context, &sealed.0).unwrap().payload, b"back");
    assert_eq!([say(&mut b, &mut a, 9), say(&mut a, &mut b, 10)], [2, 2]);
}

#[test]
fn a_message_says_its_phone_takes_the_new_version() {
    // in whatever way their app does
    let (mut a, mut b) = (phone("alice", 1), phone("bob", 2));
    let mut op = 0;
    let mut send = |from: &mut Phone, to: &mut Phone, claimed: Option<&Bundle>| {
        op += 1;
        let context = from.context(op, to.user);
        let claimed = claimed.map(|bundle| (&to.id[..], bundle));
        let payload = [takes_quantum(from).unwrap().into()];
        let (sealed, _) = seal_dm(from, &context, &payload, "", claimed).unwrap();
        let opened = to.open(&context, &sealed).unwrap();
        assert_eq!(opened.payload, payload);
        // a second delivery says the same
        assert_eq!(to.open(&context, &sealed).unwrap(), opened);
        let can_move = payload == [1] && could_move(to, from.user, &from.id).unwrap();
        (sealed[2], can_move)
    };
    let bundle = b.bundle();
    assert_eq!(send(&mut a, &mut b, Some(&bundle)), (1, false));
    assert_eq!(send(&mut b, &mut a, None), (2, false));
    // b updates: its next message on the old session says so
    b.quantum = Some(quantum_key(&mut b, SystemTime::now()).unwrap());
    assert_eq!(send(&mut a, &mut b, None), (2, false));
    assert_eq!(send(&mut b, &mut a, None), (2, true));
    // the server hides the key: still the old one, and the next one says it again
    let hidden = Bundle {
        quantum: None,
        ..b.bundle()
    };
    assert_eq!(send(&mut a, &mut b, Some(&hidden)).0, 1);
    assert_eq!(send(&mut b, &mut a, None), (2, true));
    // a claims b's keys: moved, and nothing more to do
    let bundle = b.bundle();
    assert_eq!(send(&mut a, &mut b, Some(&bundle)), (7, false));
    assert_eq!(send(&mut b, &mut a, None), (8, false));
    assert_eq!(send(&mut a, &mut b, None), (8, false));
}

/// Each one's messages come in the order they were sent, as the server has them,
/// some late and some never. In any order, one in a hundred such talks has a
/// message that does not open when both started at once, and so has one that is
/// more than five answers late: the library keeps no more. The app asks for those
/// again.
#[test]
fn a_talk_in_the_new_version_late_lost_and_both_at_once() {
    let (mut a, mut b) = (new_phone("alice", 1), new_phone("bob", 2));
    let mut waiting = [vec![], vec![]];
    for op in 0..120u8 {
        // both write before either has read: two sessions are started
        let from_a = op == 0 || op > 1 && curve::random::<1>()[0] < 128;
        let (from, to) = if from_a { (&mut a, &b) } else { (&mut b, &a) };
        let context = from.context(op, to.user);
        let sealed = from.seal(&context, &[b'x'; 90], &[to]);
        waiting[from_a as usize].push((context, sealed));
        while waiting[0].len() + waiting[1].len() > 6 {
            let from_a = curve::random::<1>()[0] < 128;
            if waiting[from_a as usize].is_empty() {
                continue;
            }
            let (context, sealed) = waiting[from_a as usize].remove(0);
            if op % 9 == 0 {
                continue; // lost
            }
            let to = if from_a { &mut b } else { &mut a };
            let opened = to.open(&context, &sealed).unwrap();
            assert_eq!(opened.payload, [b'x'; 90]);
        }
    }
}

#[test]
fn the_start_of_a_session_counts_once() {
    let (mut a, mut b) = (new_phone("alice", 1), new_phone("bob", 2));
    b.rows.remove(&("prekey".into(), "1".into())); // none left on the server
    let context = a.context(0, "bob");
    let sealed = a.seal(&context, b"once", &[&b]);
    b.open(&context, &sealed).unwrap();
    applied(&mut b, &context).unwrap();
    assert_eq!(b.open(&context, &sealed), Err(Error::Duplicate));
    // so many sessions later that b no longer has that one
    for op in 1..8 {
        a.rows.retain(|(ns, _), _| ns != "signal_session");
        assert_eq!(say(&mut a, &mut b, op), 7);
    }
    assert!(matches!(
        b.open(&context, &sealed),
        Err(Error::Refused(_) | Error::Duplicate)
    ));
}

#[test]
fn a_quantum_key_lasts_30_days_and_the_one_before_it_30_more() {
    let (mut a, mut b) = (new_phone("alice", 1), new_phone("bob", 2));
    let day = Duration::from_secs(24 * 60 * 60);
    let first = b.quantum.clone().unwrap();
    let now = SystemTime::now();
    assert_eq!(quantum_key(&mut b, now + 29 * day).unwrap(), first);
    let context = a.context(1, "bob");
    let sealed = a.seal(&context, b"on the first", &[&b]);

    let second = quantum_key(&mut b, now + 31 * day).unwrap();
    assert_eq!((first.id, second.id), (1, 2));
    assert_ne!(first.key, second.key);
    let before = b.rows.clone();
    assert_eq!(b.open(&context, &sealed).unwrap().payload, b"on the first");
    b.rows = before;
    // the key is as old as the clock says, so this makes the third
    assert_eq!(quantum_key(&mut b, now + 62 * day).unwrap().id, 3);
    assert!(matches!(b.open(&context, &sealed), Err(Error::Refused(_))));
}

#[test]
fn a_failing_disk_is_not_a_bad_message() {
    let (mut a, mut b) = (new_phone("alice", 1), new_phone("bob", 2));
    let context = a.context(1, "bob");
    let sealed = a.seal(&context, b"hi", &[&b]);
    b.broken = true;
    let failed = b.open(&context, &sealed);
    assert_eq!(failed, Err(Error::Storage("the disk".into())));
    b.broken = false;
    assert_eq!(b.open(&context, &sealed).unwrap().payload, b"hi");
}

#[test]
fn a_record_opens_only_under_its_own_name_and_account() {
    let cipher = RecordCipher::new("alice", [7; 32]);
    let sealed = cipher.seal("session", "bob.x:1", b"state");
    assert_eq!(
        cipher.open("session", "bob.x:1", &sealed).unwrap(),
        b"state"
    );
    assert!(cipher.open("session", "eve.x:1", &sealed).is_err());
    assert!(RecordCipher::new("bob", [7; 32])
        .open("session", "bob.x:1", &sealed)
        .is_err());
}

#[test]
fn one_new_session_is_enough_for_all_that_went_before() {
    let (mut a, b) = (phone("alice", 1), phone("bob", 2));
    let to = crate::session::address(b.user, &b.id);
    start_session(&mut a, b.user, &b.id, &b.bundle()).unwrap();
    let on = |a: &Phone| version(a, b.user, &b.id).unwrap().is_some();
    let reset = |a: &mut Phone, sent, now, want_new: bool| {
        start_session(a, b.user, &b.id, &b.bundle()).unwrap();
        let old = a.read("session", &to).unwrap();
        reset_session(a, b.user, &b.id, sent, now).unwrap();
        assert_eq!(on(a), !want_new, "sent at {sent}, at {now}");
        assert_eq!(a.read("session", &to).unwrap() != old, want_new);
    };
    reset(&mut a, 90, 100, true);
    reset(&mut a, 90, 105, false);
    reset(&mut a, 99, 110, false);
    // one that went on the new session did not open either
    reset(&mut a, 100, 120, true);
    reset(&mut a, 119, 130, false);
    // the clock was set back: to do it once too often does no harm
    reset(&mut a, 40, 50, true);
    // and another phone of theirs is another matter
    reset_session(&mut a, b.user, "another", 10, 60).unwrap();
    assert_eq!(session_device(&a, b.user).unwrap(), None);
}

#[test]
fn a_reset_takes_no_place_among_the_old_sessions() {
    let (mut a, mut b) = (phone("alice", 1), phone("bob", 2));
    let first = a.context(1, b.user);
    let sealed = a.seal(&first, b"on the old one", &[&b]);
    for n in 0..100 {
        reset_session(&mut b, a.user, &a.id, n, n).unwrap();
    }
    // b wrote too, and was asked for it a hundred times over
    let bob = b.context(2, a.user);
    let theirs = b.seal(&bob, b"hi", &[&a]);
    for n in 0..100 {
        reset_session(&mut b, a.user, &a.id, n, n).unwrap();
    }
    a.open(&bob, &theirs).unwrap();
    let again = a.context(3, b.user);
    let answer = a.seal(&again, b"on yours", &[&b]);
    for (context, sealed) in [(again, answer), (first, sealed)] {
        b.open(&context, &sealed).unwrap();
    }
}
