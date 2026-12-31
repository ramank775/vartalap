//! Several devices to a person, and a server that is not to be trusted. That
//! phones on the Dart code read this and are read by it is tested from there
//! (test/services/rust_crypto_test.dart).

use std::collections::HashMap;

use prost::Message;

use crate::curve::{self, KeyPair};
use crate::proto::{IdentityKeyPair, PreKeyRecord, SignedPreKeyRecord};
use crate::*;

struct Phone {
    user: &'static str,
    id: String,
    rows: HashMap<(String, String), Vec<u8>>,
}

impl Records for Phone {
    fn read(&self, namespace: &str, key: &str) -> Result<Option<Vec<u8>>> {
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
    };
    let (identity, signed, one_time) = (
        KeyPair::generate(),
        KeyPair::generate(),
        KeyPair::generate(),
    );
    let signature = curve::sign(&identity.private, &signed.public)
        .unwrap()
        .to_vec();
    let mut put = |ns: &str, key: &str, value: Vec<u8>| phone.write(ns, key, &value).unwrap();
    put("self", "registration", 7u32.to_be_bytes().to_vec());
    put(
        "self",
        "identity",
        IdentityKeyPair {
            public_key: Some(identity.public),
            private_key: Some(identity.private),
        }
        .encode_to_vec(),
    );
    put(
        "signed_prekey",
        "1",
        SignedPreKeyRecord {
            id: Some(1),
            public_key: Some(signed.public),
            private_key: Some(signed.private),
            signature: Some(signature),
            timestamp: Some(0),
        }
        .encode_to_vec(),
    );
    put(
        "prekey",
        "1",
        PreKeyRecord {
            id: Some(1),
            public_key: Some(one_time.public),
            private_key: Some(one_time.private),
        }
        .encode_to_vec(),
    );
    phone
}

impl Phone {
    fn bundle(&self) -> Bundle {
        let get = |ns: &str, key: &str| self.read(ns, key).unwrap().unwrap();
        let signed = SignedPreKeyRecord::decode(&get("signed_prekey", "1")[..]).unwrap();
        // used up by whoever wrote first: the server then gives none
        let one_time = self.read("prekey", "1").unwrap();
        let one_time = one_time.map(|key| PreKeyRecord::decode(&key[..]).unwrap());
        Bundle {
            registration_id: 7,
            identity: self.device().identity,
            signed_pre_key_id: 1,
            signed_pre_key: signed.public_key().to_vec(),
            signature: signed.signature().to_vec(),
            pre_key: one_time.map(|key| (1, key.public_key().to_vec())),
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
                let known = session::can_send(self, &session::address(p.user, &p.id)).unwrap();
                (!known).then(|| p.bundle())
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

#[test]
fn every_device_opens_one_message_and_answers() {
    let (mut phone_a, mut tablet_a) = (phone("alice", 1), phone("alice", 2));
    let (mut phone_b, mut tablet_b, mut stranger) =
        (phone("bob", 3), phone("bob", 4), phone("bob", 5));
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
            assert!(
                sealed.len() < 5000 + 3 * 250,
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
    for at in 0..first.len() {
        let mut bad = first.clone();
        bad[at] ^= 1;
        // a changed part of another device's is not ours to notice
        if let Ok(opened) = b.open(&one, &bad) {
            assert_eq!(opened.payload, long, "byte {at}");
        }
        b.rows.retain(|(ns, _), _| ns != "inbox" && ns != "session");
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
    let (mut a, mut b, mut tablet) = (phone("alice", 1), phone("bob", 2), phone("bob", 3));
    let user_device = (a.user, a.id.clone());
    let key = group_key(&mut a, GROUP, user_device.0, &user_device.1).unwrap();
    let hand_out = a.context(1, "bob");
    let sealed = a.seal(&hand_out, &key, &[&b, &tablet]);
    let context = a.context(2, "");
    let message = seal_group(&mut a, &context, b"to all", "").unwrap();
    for device in [&mut b, &mut tablet] {
        assert_eq!(
            device.open(&context, &message),
            Err(Error::Invalid("no group key"))
        );
        assert_eq!(device.open(&hand_out, &sealed).unwrap(), Opened::default());
        assert_eq!(device.open(&context, &message).unwrap().payload, b"to all");
    }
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
