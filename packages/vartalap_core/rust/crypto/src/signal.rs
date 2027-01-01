//! The new version (decision 396): Signal's own library, whose sessions a
//! quantum computer does not open either. It is used with a phone that has
//! published a [`QuantumKey`]; [`crate::session`] and [`crate::group`] are the
//! old one and go when every phone has.
//!
//! Its records lie beside the old one's, and the identity is the same one, so
//! moving over changes no security code.

use std::cell::{Cell, RefCell};
use std::future::Future;
use std::pin::pin;
use std::task::{Context, Poll, Waker};
use std::time::{Duration, SystemTime};

use async_trait::async_trait;
use libsignal_protocol::*;
use rand::{rngs::OsRng, TryRngCore};
use uuid::Uuid;

use crate::session::{self, Bundle};
use crate::{Error, Records, Result};

type SignalResult<T> = std::result::Result<T, SignalProtocolError>;

/// As for the signed prekey: a new one after 30 days, the one before it kept
/// for sessions started on it meanwhile.
const KEY_AGE: Duration = Duration::from_secs(30 * 24 * 60 * 60);

/// The key a phone publishes to say it speaks this version.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct QuantumKey {
    pub id: u32,
    pub key: Vec<u8>,
    pub signature: Vec<u8>,
}

/// Our records as the stores Signal's calls take, several at a time.
struct Store<'a, R> {
    records: &'a RefCell<&'a mut R>,
    /// An identity we pinned was replaced.
    changed: &'a Cell<bool>,
}

impl<R> Clone for Store<'_, R> {
    fn clone(&self) -> Self {
        *self
    }
}
impl<R> Copy for Store<'_, R> {}

fn storage(error: Error) -> SignalProtocolError {
    SignalProtocolError::ApplicationCallbackError("records", Box::new(error))
}

impl From<SignalProtocolError> for Error {
    fn from(error: SignalProtocolError) -> Error {
        use SignalProtocolError::*;
        match error {
            DuplicatedMessage(..) => Error::Duplicate,
            SessionNotFound(_) | NoSenderKeyState { .. } => Error::NoSession,
            ApplicationCallbackError(_, cause) => {
                let cause: &(dyn std::error::Error + 'static) = &*cause;
                let ours = cause.downcast_ref::<Error>().cloned();
                ours.unwrap_or_else(|| Error::Storage(cause.to_string()))
            }
            other => Error::Refused(other.to_string()),
        }
    }
}

impl<R: Records> Store<'_, R> {
    fn read(&self, namespace: &str, key: &str) -> SignalResult<Option<Vec<u8>>> {
        self.records.borrow().read(namespace, key).map_err(storage)
    }
    fn write(&self, namespace: &str, key: &str, value: &[u8]) -> SignalResult<()> {
        let mut records = self.records.borrow_mut();
        records.write(namespace, key, value).map_err(storage)
    }
}

/// The record key of an address, as the old version's.
fn record(address: &ProtocolAddress) -> String {
    format!("{}:1", address.name())
}

fn sender_key(sender: &ProtocolAddress, group: Uuid) -> String {
    format!("{group}::{}::1", sender.name())
}

#[async_trait(?Send)]
impl<R: Records> SessionStore for Store<'_, R> {
    async fn load_session(&self, address: &ProtocolAddress) -> SignalResult<Option<SessionRecord>> {
        let bytes = self.read("signal_session", &record(address))?;
        bytes.map(|b| SessionRecord::deserialize(&b)).transpose()
    }
    async fn store_session(
        &mut self,
        address: &ProtocolAddress,
        session: &SessionRecord,
    ) -> SignalResult<()> {
        self.write("signal_session", &record(address), &session.serialize()?)
    }
}

#[async_trait(?Send)]
impl<R: Records> IdentityKeyStore for Store<'_, R> {
    async fn get_identity_key_pair(&self) -> SignalResult<IdentityKeyPair> {
        let bytes = self.read("self", "identity")?.unwrap_or_default();
        IdentityKeyPair::try_from(&bytes[..])
    }
    async fn get_local_registration_id(&self) -> SignalResult<u32> {
        let (_, id) = session::identity(&**self.records.borrow()).map_err(storage)?;
        Ok(id)
    }
    async fn save_identity(
        &mut self,
        address: &ProtocolAddress,
        identity: &IdentityKey,
    ) -> SignalResult<IdentityChange> {
        let mut records = self.records.borrow_mut();
        let changed = session::pin(&mut **records, &record(address), &identity.serialize())
            .map_err(storage)?;
        self.changed.set(self.changed.get() || changed);
        Ok(if changed {
            IdentityChange::ReplacedExisting
        } else {
            IdentityChange::NewOrUnchanged
        })
    }
    /// Decision 184: a new identity is said in the chat and never blocks.
    async fn is_trusted_identity(
        &self,
        _: &ProtocolAddress,
        _: &IdentityKey,
        _: Direction,
    ) -> SignalResult<bool> {
        Ok(true)
    }
    async fn get_identity(&self, address: &ProtocolAddress) -> SignalResult<Option<IdentityKey>> {
        let user = address.name().split('.').next().unwrap_or_default();
        let bytes = self.read("identity_pin", user)?;
        bytes.map(|b| IdentityKey::decode(&b)).transpose()
    }
}

#[async_trait(?Send)]
impl<R: Records> PreKeyStore for Store<'_, R> {
    async fn get_pre_key(&self, id: PreKeyId) -> SignalResult<PreKeyRecord> {
        let bytes = self.read("prekey", &u32::from(id).to_string())?;
        PreKeyRecord::deserialize(&bytes.ok_or(SignalProtocolError::InvalidPreKeyId)?)
    }
    async fn save_pre_key(&mut self, id: PreKeyId, key: &PreKeyRecord) -> SignalResult<()> {
        self.write("prekey", &u32::from(id).to_string(), &key.serialize()?)
    }
    async fn remove_pre_key(&mut self, id: PreKeyId) -> SignalResult<()> {
        let mut records = self.records.borrow_mut();
        records
            .remove("prekey", &u32::from(id).to_string())
            .map_err(storage)
    }
}

#[async_trait(?Send)]
impl<R: Records> SignedPreKeyStore for Store<'_, R> {
    async fn get_signed_pre_key(&self, id: SignedPreKeyId) -> SignalResult<SignedPreKeyRecord> {
        let bytes = self.read("signed_prekey", &u32::from(id).to_string())?;
        SignedPreKeyRecord::deserialize(&bytes.ok_or(SignalProtocolError::InvalidSignedPreKeyId)?)
    }
    async fn save_signed_pre_key(
        &mut self,
        id: SignedPreKeyId,
        key: &SignedPreKeyRecord,
    ) -> SignalResult<()> {
        self.write(
            "signed_prekey",
            &u32::from(id).to_string(),
            &key.serialize()?,
        )
    }
}

#[async_trait(?Send)]
impl<R: Records> KyberPreKeyStore for Store<'_, R> {
    async fn get_kyber_pre_key(&self, id: KyberPreKeyId) -> SignalResult<KyberPreKeyRecord> {
        let bytes = self.read("quantum_prekey", &u32::from(id).to_string())?;
        KyberPreKeyRecord::deserialize(&bytes.ok_or(SignalProtocolError::InvalidKyberPreKeyId)?)
    }
    async fn save_kyber_pre_key(
        &mut self,
        id: KyberPreKeyId,
        key: &KyberPreKeyRecord,
    ) -> SignalResult<()> {
        self.write(
            "quantum_prekey",
            &u32::from(id).to_string(),
            &key.serialize()?,
        )
    }
    /// The key serves many senders, so a first message sent again by the
    /// server would start its session anew: each one's own key counts once.
    async fn mark_kyber_pre_key_used(
        &mut self,
        id: KyberPreKeyId,
        _: SignedPreKeyId,
        base_key: &PublicKey,
    ) -> SignalResult<()> {
        let id = u32::from(id).to_string();
        let mut used = self.read("quantum_used", &id)?.unwrap_or_default();
        let base_key = base_key.serialize();
        if used.chunks(base_key.len()).any(|key| *key == *base_key) {
            return Err(SignalProtocolError::InvalidMessage(
                CiphertextMessageType::PreKey,
                "the start of a session we had".into(),
            ));
        }
        used.extend_from_slice(&base_key);
        self.write("quantum_used", &id, &used)
    }
}

#[async_trait(?Send)]
impl<R: Records> SenderKeyStore for Store<'_, R> {
    async fn store_sender_key(
        &mut self,
        sender: &ProtocolAddress,
        group: Uuid,
        key: &SenderKeyRecord,
    ) -> SignalResult<()> {
        self.write(
            "signal_sender_key",
            &sender_key(sender, group),
            &key.serialize()?,
        )
    }
    async fn load_sender_key(
        &mut self,
        sender: &ProtocolAddress,
        group: Uuid,
    ) -> SignalResult<Option<SenderKeyRecord>> {
        let bytes = self.read("signal_sender_key", &sender_key(sender, group))?;
        bytes.map(|b| SenderKeyRecord::deserialize(&b)).transpose()
    }
}

/// Signal's calls are async for stores that make them wait; ours never do.
fn done<T>(call: impl Future<Output = SignalResult<T>>) -> Result<T> {
    match pin!(call).poll(&mut Context::from_waker(Waker::noop())) {
        Poll::Ready(result) => Ok(result?),
        Poll::Pending => unreachable!("a store that waits"),
    }
}

/// [`session::address`] as Signal's. Its library authenticates the addresses
/// only when they are ids of Signal's own kind; ours are in the tag of
/// [`crate::Context`], so its "local address" has nothing to say here.
fn signal_address(address: &str) -> ProtocolAddress {
    let name = address.strip_suffix(":1").unwrap_or(address);
    let first = DeviceId::new(1).expect("1 is in range");
    ProtocolAddress::new(name.into(), first)
}

/// Runs [call] on [records]; with its result, whether an identity changed.
fn with<R: Records, T>(
    records: &mut R,
    call: impl FnOnce(Store<'_, R>) -> Result<T>,
) -> Result<(T, bool)> {
    let changed = Cell::new(false);
    let result = call(Store {
        records: &RefCell::new(records),
        changed: &changed,
    })?;
    Ok((result, changed.get()))
}

/// This phone's key to publish: made when there is none, a new one when it is
/// 30 days old.
pub fn quantum_key(records: &mut impl Records, now: SystemTime) -> Result<QuantumKey> {
    let (key, _) = with(records, |mut store| {
        let current = match store.read("self", "quantum_prekey")? {
            Some(id) => u32::from_be_bytes(
                id.try_into()
                    .map_err(|_| Error::Storage("quantum_prekey".into()))?,
            ),
            None => 0,
        };
        if current > 0 {
            let key = done(store.get_kyber_pre_key(current.into()))?;
            let made = SystemTime::UNIX_EPOCH
                + Duration::from_millis(key.timestamp().map_err(Error::from)?.epoch_millis());
            if now.duration_since(made).unwrap_or_default() < KEY_AGE {
                return Ok(key);
            }
        }
        let identity = done(store.get_identity_key_pair())?;
        let next = current + 1;
        let key = KyberPreKeyRecord::generate(
            kem::KeyType::Kyber1024,
            next.into(),
            identity.private_key(),
        )?;
        done(store.save_kyber_pre_key(next.into(), &key))?;
        store.write("self", "quantum_prekey", &next.to_be_bytes())?;
        let mut records = store.records.borrow_mut();
        let old = current.saturating_sub(1).to_string();
        records.remove("quantum_prekey", &old)?;
        records.remove("quantum_used", &old)?;
        Ok(key)
    })?;
    Ok(QuantumKey {
        id: key.id()?.into(),
        key: key.public_key()?.serialize().into_vec(),
        signature: key.signature()?,
    })
}

/// The 60 digits two people can compare (decision 184): the same on both phones,
/// unless someone is between them. None before a message went between the two.
// ponytail: of the phone each has; with linked devices, of their main ones
pub fn safety_number(records: &impl Records, me: &str, user: &str) -> Result<Option<String>> {
    let Some(theirs) = records.read("identity_pin", user)? else {
        return Ok(None);
    };
    let (ours, _) = crate::session::identity(records)?;
    let key = |bytes: &[u8]| IdentityKey::decode(bytes).map_err(Error::from);
    Fingerprint::new(
        2,
        5200,
        me.as_bytes(),
        &key(ours.public_key())?,
        user.as_bytes(),
        &key(&theirs)?,
    )
    .and_then(|both| both.display_string())
    .map(Some)
    .map_err(|why| Error::Refused(why.to_string()))
}

fn point(key: &[u8]) -> Result<PublicKey> {
    Ok(PublicKey::deserialize(key).map_err(SignalProtocolError::from)?)
}

/// Whether there is a session to send to [address] on.
pub fn can_send(records: &impl Records, address: &str) -> Result<bool> {
    let Some(bytes) = records.read("signal_session", address)? else {
        return Ok(false);
    };
    let session = SessionRecord::deserialize(&bytes)?;
    // not one they left unanswered for 30 days: `encrypt` refuses it too
    let usable =
        session.has_usable_sender_chain(SystemTime::now(), SessionUsabilityRequirements::NotStale);
    Ok(usable?)
}

/// As [`session::archive`].
pub fn archive(records: &mut impl Records, address: &str) -> Result<()> {
    if let Some(bytes) = records.read("signal_session", address)? {
        let mut session = SessionRecord::deserialize(&bytes)?;
        session.archive_current_state()?;
        records.write("signal_session", address, &session.serialize()?)?;
    }
    Ok(())
}

/// Starts a session with the phone at [address] on its claimed keys. True when
/// its user's identity changed.
pub fn start(
    records: &mut impl Records,
    address: &str,
    bundle: &Bundle,
    quantum: &QuantumKey,
) -> Result<bool> {
    let to = signal_address(address);
    let one_time = match &bundle.pre_key {
        Some((id, key)) => Some(((*id).into(), point(key)?)),
        None => None,
    };
    let bundle = PreKeyBundle::new(
        bundle.registration_id,
        to.device_id(),
        one_time,
        bundle.signed_pre_key_id.into(),
        point(&bundle.signed_pre_key)?,
        bundle.signature.clone(),
        quantum.id.into(),
        kem::PublicKey::deserialize(&quantum.key)?,
        quantum.signature.clone(),
        IdentityKey::decode(&bundle.identity)?,
    )?;
    let ((), changed) = with(records, |store| {
        let (mut sessions, mut identities) = (store, store);
        done(process_prekey_bundle(
            &to,
            &to,
            &mut sessions,
            &mut identities,
            &bundle,
            SystemTime::now(),
            &mut OsRng.unwrap_err(),
        ))
    })?;
    Ok(changed)
}

/// As [`session::encrypt`].
pub fn encrypt(
    records: &mut impl Records,
    address: &str,
    plain: &[u8],
) -> Result<(Vec<u8>, bool, bool)> {
    let to = signal_address(address);
    let (message, changed) = with(records, |store| {
        let (mut sessions, mut identities) = (store, store);
        done(message_encrypt(
            plain,
            &to,
            &to,
            &mut sessions,
            &mut identities,
            SystemTime::now(),
            &mut OsRng.unwrap_err(),
        ))
    })?;
    let first = matches!(message, CiphertextMessage::PreKeySignalMessage(_));
    Ok((message.serialize().to_vec(), first, changed))
}

/// As [`session::decrypt`] and, for [first], [`session::decrypt_first`].
pub fn decrypt(
    records: &mut impl Records,
    address: &str,
    message: &[u8],
    first: bool,
) -> Result<(Vec<u8>, bool)> {
    let from = signal_address(address);
    let message = if first {
        CiphertextMessage::PreKeySignalMessage(PreKeySignalMessage::try_from(message)?)
    } else {
        CiphertextMessage::SignalMessage(SignalMessage::try_from(message)?)
    };
    with(records, |store| {
        let (mut sessions, mut identities) = (store, store);
        let (mut one_time, signed, mut quantum) = (store, store, store);
        done(message_decrypt(
            &message,
            &from,
            &from,
            &mut sessions,
            &mut identities,
            &mut one_time,
            &signed,
            &mut quantum,
            &mut OsRng.unwrap_err(),
        ))
    })
}

/// Our key for [group], made if there is none, as handed to a member.
pub fn distribution(records: &mut impl Records, group: Uuid, address: &str) -> Result<Vec<u8>> {
    let us = signal_address(address);
    let (key, _) = with(records, |mut store| {
        done(create_sender_key_distribution_message(
            &us,
            group,
            &mut store,
            &mut OsRng.unwrap_err(),
        ))
    })?;
    Ok(key.serialized().to_vec())
}

/// Our key for [group] goes: the next one is another.
pub fn drop_group(records: &mut impl Records, group: Uuid, address: &str) -> Result<()> {
    records.remove(
        "signal_sender_key",
        &sender_key(&signal_address(address), group),
    )
}

/// Takes the key a member at [address] handed us. It says which group.
pub fn accept(records: &mut impl Records, address: &str, key: &[u8]) -> Result<()> {
    let from = signal_address(address);
    let key = SenderKeyDistributionMessage::try_from(key)?;
    let ((), _) = with(records, |mut store| {
        done(process_sender_key_distribution_message(
            &from, &key, &mut store,
        ))
    })?;
    Ok(())
}

pub fn group_encrypt(
    records: &mut impl Records,
    group: Uuid,
    address: &str,
    plain: &[u8],
) -> Result<Vec<u8>> {
    let us = signal_address(address);
    let (message, _) = with(records, |mut store| {
        done(libsignal_protocol::group_encrypt(
            &mut store,
            &us,
            group,
            plain,
            &mut OsRng.unwrap_err(),
        ))
    })?;
    Ok(message.serialized().to_vec())
}

pub fn group_decrypt(
    records: &mut impl Records,
    group: Uuid,
    address: &str,
    message: &[u8],
) -> Result<Vec<u8>> {
    if SenderKeyMessage::try_from(message)?.distribution_id() != group {
        return Err(Error::Invalid("another group's"));
    }
    let from = signal_address(address);
    let (plain, _) = with(records, |mut store| {
        done(libsignal_protocol::group_decrypt(
            message, &mut store, &from,
        ))
    })?;
    Ok(plain)
}
