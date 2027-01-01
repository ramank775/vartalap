//! 1:1 sessions: X3DH and the Double Ratchet, message version 3, as
//! `SessionBuilder`, `SessionCipher` and `RatchetingSession` do it in
//! libsignal_protocol_dart with our patches (decisions 260, 261).

use aes::cipher::{block_padding::Pkcs7, BlockModeDecrypt, BlockModeEncrypt, KeyIvInit};
use hkdf::Hkdf;
use hmac::{Hmac, KeyInit, Mac};
use prost::Message;
use sha2::Sha256;

use crate::curve::{self, KeyPair};
use crate::devices::devices;
use crate::proto::{
    Chain, ChainKey, IdentityKeyPair, MessageKey, PendingPreKey, PreKeyRecord, PreKeySignalMessage,
    Session, SessionRecord, SignalMessage, SignedPreKeyRecord,
};
use crate::signal::QuantumKey;
use crate::{Error, Records, Result};

/// The message version in the high half, the newest we know in the low one.
pub const VERSION: u8 = 0x33;
const SESSION_VERSION: u32 = 3;
const MAC: usize = 8;
/// How far ahead of the last message one may be, and the keys kept for those
/// skipped.
pub const MAX_SKIP: u32 = 2000;
const MAX_CHAINS: usize = 5;
const MAX_ARCHIVED: usize = 40;

/// Another phone's published keys, claimed from the server to start a session.
#[derive(Clone, Debug)]
pub struct Bundle {
    pub registration_id: u32,
    pub identity: Vec<u8>,
    pub signed_pre_key_id: u32,
    pub signed_pre_key: Vec<u8>,
    pub signature: Vec<u8>,
    pub pre_key: Option<(u32, Vec<u8>)>,
    /// Of a phone that speaks the new version.
    pub quantum: Option<QuantumKey>,
}

/// A session's record key: the library's address, whose device number is
/// always 1; ours is text and goes in the name (`signalAddress`).
pub fn address(user: &str, device: &str) -> String {
    format!("{user}.{device}:1")
}

pub fn hmac(key: &[u8], data: &[&[u8]]) -> Hmac<Sha256> {
    let mut mac = Hmac::<Sha256>::new_from_slice(key).expect("any length is a key");
    data.iter().for_each(|part| mac.update(part));
    mac
}

pub fn derive<const N: usize>(salt: &[u8], secret: &[u8], info: &str) -> [u8; N] {
    let mut out = [0; N];
    Hkdf::<Sha256>::new(Some(salt), secret)
        .expand(info.as_bytes(), &mut out)
        .expect("a short output");
    out
}

pub fn encrypt_cbc(key: &[u8], iv: &[u8], plain: &[u8]) -> Result<Vec<u8>> {
    Ok(cbc::Encryptor::<aes::Aes256>::new_from_slices(key, iv)
        .map_err(|_| Error::Invalid("message key"))?
        .encrypt_padded_vec::<Pkcs7>(plain))
}

pub fn decrypt_cbc(key: &[u8], iv: &[u8], sealed: &[u8]) -> Result<Vec<u8>> {
    cbc::Decryptor::<aes::Aes256>::new_from_slices(key, iv)
        .map_err(|_| Error::Invalid("message key"))?
        .decrypt_padded_vec::<Pkcs7>(sealed)
        .map_err(|_| Error::Invalid("padding"))
}

pub fn field<T>(value: Option<T>) -> Result<T> {
    value.ok_or(Error::Invalid("incomplete message"))
}

/// A stored record that does not parse is damaged storage, not a bad message.
pub fn stored<T: Message + Default>(bytes: &[u8]) -> Result<T> {
    T::decode(bytes).map_err(|e| Error::Storage(e.to_string()))
}

pub fn wire<T: Message + Default>(bytes: &[u8]) -> Result<T> {
    T::decode(bytes).map_err(|_| Error::Invalid("malformed message"))
}

/// The body after the version byte, if it is a version we speak.
pub fn versioned(bytes: &[u8]) -> Result<&[u8]> {
    match bytes {
        [version, body @ ..] if version >> 4 == VERSION >> 4 => Ok(body),
        _ => Err(Error::Invalid("message version")),
    }
}

impl ChainKey {
    fn new(key: &[u8], index: u32) -> ChainKey {
        ChainKey {
            index: Some(index),
            key: Some(key.to_vec()),
        }
    }

    fn next(&self) -> Result<ChainKey> {
        let key = hmac(self.key(), &[&[2]]).finalize().into_bytes();
        let index = self
            .index()
            .checked_add(1)
            .ok_or(Error::Invalid("counter"))?;
        Ok(ChainKey::new(&key, index))
    }

    fn message_key(&self) -> MessageKey {
        let secret = hmac(self.key(), &[&[1]]).finalize().into_bytes();
        let keys: [u8; 80] = derive(&[0; 32], &secret, "WhisperMessageKeys");
        MessageKey {
            index: Some(self.index()),
            cipher_key: Some(keys[..32].to_vec()),
            mac_key: Some(keys[32..64].to_vec()),
            iv: Some(keys[64..].to_vec()),
        }
    }
}

/// One Diffie-Hellman step: the next root key and the chain it starts.
fn ratchet(root: &[u8], theirs: &[u8], ours: &[u8]) -> Result<(Vec<u8>, ChainKey)> {
    let keys: [u8; 64] = derive(root, &curve::agree(theirs, ours)?, "WhisperRatchet");
    Ok((keys[..32].to_vec(), ChainKey::new(&keys[32..], 0)))
}

impl Session {
    fn begin(
        ours: &IdentityKeyPair,
        theirs: &[u8],
        secrets: &[[u8; 32]],
    ) -> (Session, Vec<u8>, ChainKey) {
        let mut master = vec![0xff; 32];
        secrets.iter().for_each(|secret| master.extend(secret));
        let keys: [u8; 64] = derive(&[0; 32], &master, "WhisperText");
        let session = Session {
            version: Some(SESSION_VERSION),
            local_identity: Some(ours.public_key().to_vec()),
            remote_identity: Some(theirs.to_vec()),
            ..Default::default()
        };
        (session, keys[..32].to_vec(), ChainKey::new(&keys[32..], 0))
    }

    /// We write first, to the phone [`Bundle`] is from.
    fn to(ours: &IdentityKeyPair, our_registration: u32, bundle: &Bundle) -> Result<Session> {
        if !curve::verify(&bundle.identity, &bundle.signed_pre_key, &bundle.signature) {
            return Err(Error::Invalid("signature on the phone's keys"));
        }
        let base = KeyPair::generate();
        let mut secrets = vec![
            curve::agree(&bundle.signed_pre_key, ours.private_key())?,
            curve::agree(&bundle.identity, &base.private)?,
            curve::agree(&bundle.signed_pre_key, &base.private)?,
        ];
        if let Some((_, key)) = &bundle.pre_key {
            secrets.push(curve::agree(key, &base.private)?);
        }
        let (mut session, root, chain) = Session::begin(ours, &bundle.identity, &secrets);
        let sending = KeyPair::generate();
        let (root, sending_chain) = ratchet(&root, &bundle.signed_pre_key, &sending.private)?;
        session.add_receiver_chain(&bundle.signed_pre_key, chain);
        session.set_sender_chain(sending, sending_chain);
        session.root_key = Some(root);
        session.pending_pre_key = Some(PendingPreKey {
            pre_key_id: bundle.pre_key.as_ref().map(|(id, _)| *id),
            base_key: Some(base.public.clone()),
            signed_pre_key_id: Some(bundle.signed_pre_key_id as i32),
        });
        session.local_registration_id = Some(our_registration);
        session.remote_registration_id = Some(bundle.registration_id);
        session.alice_base_key = Some(base.public);
        Ok(session)
    }

    /// They wrote first, on keys we published.
    fn from(
        ours: &IdentityKeyPair,
        our_registration: u32,
        message: &PreKeySignalMessage,
        signed: SignedPreKeyRecord,
        one_time: Option<PreKeyRecord>,
    ) -> Result<Session> {
        let theirs = message.identity_key();
        let mut secrets = vec![
            curve::agree(theirs, signed.private_key())?,
            curve::agree(message.base_key(), ours.private_key())?,
            curve::agree(message.base_key(), signed.private_key())?,
        ];
        if let Some(key) = one_time {
            secrets.push(curve::agree(message.base_key(), key.private_key())?);
        }
        let (mut session, root, chain) = Session::begin(ours, theirs, &secrets);
        let ratchet_key = KeyPair {
            public: signed.public_key().to_vec(),
            private: signed.private_key().to_vec(),
        };
        session.set_sender_chain(ratchet_key, chain);
        session.root_key = Some(root);
        session.local_registration_id = Some(our_registration);
        session.remote_registration_id = Some(message.registration_id());
        session.alice_base_key = Some(message.base_key().to_vec());
        Ok(session)
    }

    fn add_receiver_chain(&mut self, ratchet_key: &[u8], chain_key: ChainKey) {
        self.receiver_chains.push(Chain {
            ratchet_key: Some(ratchet_key.to_vec()),
            chain_key: Some(chain_key),
            ..Default::default()
        });
        if self.receiver_chains.len() > MAX_CHAINS {
            self.receiver_chains.remove(0);
        }
    }

    fn set_sender_chain(&mut self, key: KeyPair, chain_key: ChainKey) {
        self.sender_chain = Some(Chain {
            ratchet_key: Some(key.public),
            ratchet_key_private: Some(key.private),
            chain_key: Some(chain_key),
            message_keys: vec![],
        });
    }

    /// The key for message [counter] of the chain under [theirs], the chain
    /// moved past it and the keys of those skipped kept.
    fn message_key(&mut self, theirs: &[u8], counter: u32) -> Result<MessageKey> {
        if !self
            .receiver_chains
            .iter()
            .any(|c| c.ratchet_key() == theirs)
        {
            let sender = field(self.sender_chain.as_ref())?;
            let sent = sender.chain_key.as_ref().map_or(0, |k| k.index());
            let (root, receiving) = ratchet(self.root_key(), theirs, sender.ratchet_key_private())?;
            let new = KeyPair::generate();
            let (root, sending) = ratchet(&root, theirs, &new.private)?;
            self.root_key = Some(root);
            self.add_receiver_chain(theirs, receiving);
            self.previous_counter = Some(sent.saturating_sub(1));
            self.set_sender_chain(new, sending);
        }
        let chain = self
            .receiver_chains
            .iter_mut()
            .find(|c| c.ratchet_key() == theirs)
            .expect("there or just added");
        let mut key = chain.chain_key.clone().unwrap_or_default();
        if key.index() > counter {
            let kept = chain.message_keys.iter().position(|k| k.index() == counter);
            return kept
                .map(|at| chain.message_keys.remove(at))
                .ok_or(Error::Duplicate);
        }
        if counter - key.index() > MAX_SKIP {
            return Err(Error::Invalid("too far ahead"));
        }
        while key.index() < counter {
            chain.message_keys.push(key.message_key());
            if chain.message_keys.len() > MAX_SKIP as usize {
                chain.message_keys.remove(0);
            }
            key = key.next()?;
        }
        chain.chain_key = Some(key.next()?);
        Ok(key.message_key())
    }

    fn decrypt(&mut self, serialized: &[u8]) -> Result<Vec<u8>> {
        if self.sender_chain.is_none() || self.version() != SESSION_VERSION {
            return Err(Error::Invalid("no session"));
        }
        let body = versioned(serialized)?;
        let body = &body[..body
            .len()
            .checked_sub(MAC)
            .ok_or(Error::Invalid("too short"))?];
        let message: SignalMessage = wire(body)?;
        let theirs = field(message.ratchet_key.as_deref())?;
        curve::point(theirs)?;
        let counter = field(message.counter)?;
        let ciphertext = field(message.ciphertext.as_deref())?;
        let keys = self.message_key(theirs, counter)?;
        let (signed, mac) = serialized.split_at(serialized.len() - MAC);
        hmac(
            keys.mac_key(),
            &[self.remote_identity(), self.local_identity(), signed],
        )
        .verify_truncated_left(mac)
        .map_err(|_| Error::Invalid("mac"))?;
        let plain = decrypt_cbc(keys.cipher_key(), keys.iv(), ciphertext)?;
        self.pending_pre_key = None;
        Ok(plain)
    }
}

impl SessionRecord {
    /// [next] becomes the current session, the one before it is archived. Not what
    /// a reset left, which is none: it would push out one that they still use.
    fn promote(&mut self, next: Session) {
        let before = self.current.replace(next);
        if let Some(before) = before.filter(|s| *s != Session::default()) {
            self.previous.insert(0, before);
            self.previous.truncate(MAX_ARCHIVED);
        }
    }

    /// Each try is on a copy: a failed one leaves its session as it was.
    fn decrypt(&mut self, serialized: &[u8]) -> Result<Vec<u8>> {
        let mut session = self.current.clone().unwrap_or_default();
        match session.decrypt(serialized) {
            Ok(plain) => {
                self.current = Some(session);
                return Ok(plain);
            }
            Err(Error::Invalid(_)) => {}
            Err(other) => return Err(other),
        }
        for at in 0..self.previous.len() {
            let mut session = self.previous[at].clone();
            match session.decrypt(serialized) {
                Ok(plain) => {
                    self.previous.remove(at);
                    self.promote(session);
                    return Ok(plain);
                }
                Err(Error::Invalid(_)) => {}
                Err(other) => return Err(other),
            }
        }
        Err(Error::Invalid("no session opens it"))
    }
}

pub fn identity(records: &impl Records) -> Result<(IdentityKeyPair, u32)> {
    let read = |key| {
        records
            .read("self", key)?
            .ok_or(Error::Storage(format!("no {key} of our own")))
    };
    let registration = read("registration")?;
    let registration = registration
        .try_into()
        .map_err(|_| Error::Storage("registration".into()))?;
    Ok((
        stored(&read("identity")?)?,
        u32::from_be_bytes(registration),
    ))
}

/// Keeps [key] as the user's identity, whatever it was before (decision 184:
/// never blocks). True when it changed: their chat says so. A device their main
/// phone vouched for is no change.
pub fn pin(records: &mut impl Records, address: &str, key: &[u8]) -> Result<bool> {
    let (user, device) = address.split_once('.').unwrap_or((address, ""));
    let device = device.strip_suffix(":1").unwrap_or(device);
    if devices(records, user)?
        .iter()
        .any(|d| d.id == device && d.identity == key)
    {
        return Ok(false);
    }
    let before = records.read("identity_pin", user)?;
    if before.as_deref() == Some(key) {
        return Ok(false);
    }
    records.write("identity_pin", user, key)?;
    Ok(before.is_some())
}

fn load(records: &impl Records, address: &str) -> Result<Option<SessionRecord>> {
    records
        .read("session", address)?
        .map(|bytes| stored(&bytes))
        .transpose()
}

/// A session to send on: a reset one (decision 261) has a record, but none.
pub fn can_send(records: &impl Records, address: &str) -> Result<bool> {
    let current = load(records, address)?.and_then(|r| r.current);
    Ok(current.is_some_and(|s| s.sender_chain.is_some()))
}

/// Retires the session with [address] (decision 261): the next message starts a
/// new one, and what they sent on the old one still opens.
pub fn archive(records: &mut impl Records, address: &str) -> Result<()> {
    if let Some(mut record) = load(records, address)? {
        record.promote(Session::default());
        records.write("session", address, &record.encode_to_vec())?;
    }
    Ok(())
}

/// Starts a session with the phone at [address] on its claimed keys.
pub fn start(records: &mut impl Records, address: &str, bundle: &Bundle) -> Result<bool> {
    let (ours, registration) = identity(records)?;
    let session = Session::to(&ours, registration, bundle)?;
    let mut record = load(records, address)?.unwrap_or_default();
    record.promote(session);
    records.write("session", address, &record.encode_to_vec())?;
    pin(records, address, &bundle.identity)
}

/// The next message to [address], whether it is one that starts the session
/// (it does until they answer), and whether their identity changed.
pub fn encrypt(
    records: &mut impl Records,
    address: &str,
    plain: &[u8],
) -> Result<(Vec<u8>, bool, bool)> {
    let mut record = load(records, address)?.ok_or(Error::NoSession)?;
    let session = record.current.as_mut().ok_or(Error::NoSession)?;
    let previous_counter = session.previous_counter();
    let chain = session.sender_chain.as_mut().ok_or(Error::NoSession)?;
    let chain_key = chain.chain_key.clone().unwrap_or_default();
    let keys = chain_key.message_key();
    let mut message = vec![VERSION];
    SignalMessage {
        ratchet_key: chain.ratchet_key.clone(),
        counter: Some(chain_key.index()),
        previous_counter: Some(previous_counter),
        ciphertext: Some(encrypt_cbc(keys.cipher_key(), keys.iv(), plain)?),
    }
    .encode(&mut message)
    .expect("a Vec grows");
    chain.chain_key = Some(chain_key.next()?);
    let mac = hmac(
        keys.mac_key(),
        &[
            session.local_identity(),
            session.remote_identity(),
            &message,
        ],
    )
    .finalize()
    .into_bytes();
    message.extend(&mac[..MAC]);
    let first = session.pending_pre_key.is_some();
    if let Some(pending) = &session.pending_pre_key {
        let mut wrapped = vec![VERSION];
        PreKeySignalMessage {
            registration_id: Some(session.local_registration_id()),
            pre_key_id: pending.pre_key_id,
            signed_pre_key_id: Some(pending.signed_pre_key_id() as u32),
            base_key: pending.base_key.clone(),
            identity_key: session.local_identity.clone(),
            message: Some(message),
        }
        .encode(&mut wrapped)
        .expect("a Vec grows");
        message = wrapped;
    }
    let theirs = session.remote_identity().to_vec();
    records.write("session", address, &record.encode_to_vec())?;
    Ok((message, first, pin(records, address, &theirs)?))
}

/// A message on a session we have, and whether their identity changed.
pub fn decrypt(
    records: &mut impl Records,
    address: &str,
    message: &[u8],
) -> Result<(Vec<u8>, bool)> {
    let mut record = load(records, address)?.ok_or(Error::Invalid("no session"))?;
    let plain = record.decrypt(message)?;
    let theirs = record
        .current
        .as_ref()
        .map(|s| s.remote_identity().to_vec())
        .unwrap_or_default();
    let changed = pin(records, address, &theirs)?;
    records.write("session", address, &record.encode_to_vec())?;
    Ok((plain, changed))
}

/// A message that starts a session, or repeats the start of one.
pub fn decrypt_first(
    records: &mut impl Records,
    address: &str,
    message: &[u8],
) -> Result<(Vec<u8>, bool)> {
    let message: PreKeySignalMessage = wire(versioned(message)?)?;
    let (base, theirs) = (
        field(message.base_key.as_deref())?,
        field(message.identity_key.as_deref())?,
    );
    curve::point(base)?;
    curve::point(theirs)?;
    let signed_id = field(message.signed_pre_key_id)?;
    let inner = field(message.message.as_deref())?;
    let mut record = load(records, address)?.unwrap_or_default();
    let mut used = None;
    let known = record
        .current
        .iter()
        .chain(&record.previous)
        .any(|s| s.alice_base_key() == base);
    if !known {
        let key = |namespace, id: u32| -> Result<Vec<u8>> {
            records
                .read(namespace, &id.to_string())?
                .ok_or(Error::Invalid("a key of ours that is gone"))
        };
        let signed = stored(&key("signed_prekey", signed_id)?)?;
        let one_time = message
            .pre_key_id
            .map(|id| stored(&key("prekey", id)?))
            .transpose()?;
        let (ours, registration) = identity(records)?;
        record.promote(Session::from(
            &ours,
            registration,
            &message,
            signed,
            one_time,
        )?);
        used = message.pre_key_id;
    }
    let changed = pin(records, address, theirs)?;
    let plain = record.decrypt(inner)?;
    records.write("session", address, &record.encode_to_vec())?;
    if let Some(id) = used {
        records.remove("prekey", &id.to_string())?;
    }
    Ok((plain, changed))
}
