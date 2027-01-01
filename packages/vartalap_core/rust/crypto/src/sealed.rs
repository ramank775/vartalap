//! Our sealed payload (SYNC_PROTOCOL §6a.7, decisions 188 and 218) over the
//! sessions, as the Dart `E2eeCrypto` and `E2eeOperationContext`.

use chacha20poly1305::{
    aead::{Aead, KeyInit},
    ChaCha20Poly1305,
};
use sha2::{Digest, Sha256};
use uuid::Uuid;

use crate::session::{self, address, Bundle};
use crate::{curve, group, signal, Error, Records, Result};

const MARKER: u8 = 0x45;
const FORMAT: u8 = 2;
const FIRST: u8 = 1;
const MESSAGE: u8 = 2;
const GROUP: u8 = 3;
/// A 1:1 message to several devices: how many, then for each its id (16
/// bytes), its kind (a 1:1 one of either version), a 2-byte length and the Signal
/// message; the rest is the content, if it was worth sealing only once.
const DEVICES: u8 = 6;
/// The same three of the new version ([`signal`]).
const SIGNAL_FIRST: u8 = 7;
const SIGNAL_MESSAGE: u8 = 8;
const SIGNAL_GROUP: u8 = 9;
/// What such a device finds inside: the payload itself, or the key and the
/// SHA-256 of the content. It says which, so the server cannot take the
/// content away unseen.
const WHOLE: u8 = 0;
const SHARED: u8 = 1;
/// Above this many bytes sharing takes less room.
const SHARE_ABOVE: usize = 64;
/// First byte of a 1:1 plaintext that hands over a group key: the group's id
/// (16 bytes) and the key follow.
const GROUP_KEY: u8 = 0x4b;
/// The same of the new version; its key says the group itself.
const SIGNAL_GROUP_KEY: u8 = 0x4c;

/// Which of the two encryptions is in use with a phone (decision 396).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Version {
    /// Ours, as in the Dart code.
    Old,
    /// Signal's library, with quantum-safe keys.
    New,
}

/// What an op's envelope says of it. It is not sent again inside: each side
/// hashes the envelope it holds, so a moved or altered one does not open.
#[derive(Clone, Debug, Default)]
pub struct Context {
    pub op_id: String,
    pub channel_id: String,
    pub sender_user: String,
    pub sender_device: String,
    /// The other person of a 1:1, empty in a group.
    pub peer: String,
    pub ephemeral: bool,
    pub ttl_sec: u32,
}

#[derive(Debug, Default, PartialEq, Eq)]
pub struct Opened {
    /// What the sender's app put in; empty for a group key, which is taken here.
    pub payload: Vec<u8>,
    /// The op this one re-sends; empty for none.
    pub retry_of: String,
    /// The sender has a new phone: their chat says "security code changed".
    pub identity_changed: bool,
}

/// A device to seal for: the peer's, or another one of our own.
pub struct Target<'a> {
    pub user: &'a str,
    pub device: &'a str,
    /// Its keys, claimed to start a session; none when there is one.
    pub claimed: Option<&'a Bundle>,
}

/// One use of a random key, so the nonce can be fixed.
fn content_cipher(key: &[u8]) -> Result<ChaCha20Poly1305> {
    ChaCha20Poly1305::new_from_slice(key).map_err(|_| Error::Invalid("content key"))
}

fn uuid(text: &str) -> Result<Uuid> {
    Uuid::parse_str(text).map_err(|_| Error::Invalid("id"))
}

fn id_text(bytes: &[u8]) -> String {
    Uuid::from_slice(bytes).unwrap_or_default().to_string()
}

impl Context {
    fn tag(&self) -> Vec<u8> {
        let mut sha = Sha256::new();
        for field in [
            self.op_id.as_str(),
            &self.channel_id,
            &self.sender_user,
            &self.sender_device,
            if self.ephemeral { "1" } else { "0" },
            &self.peer,
            &self.ttl_sec.to_string(),
        ] {
            sha.update((field.len() as u32).to_be_bytes());
            sha.update(field);
        }
        sha.finalize()[..16].to_vec()
    }

    fn encode(&self, payload: &[u8], retry_of: &str) -> Result<Vec<u8>> {
        let retry = if retry_of.is_empty() {
            vec![]
        } else {
            uuid(retry_of)?.as_bytes().to_vec()
        };
        Ok([
            &[FORMAT],
            &self.tag()[..],
            &[retry.len() as u8],
            &retry,
            payload,
        ]
        .concat())
    }

    fn decode(&self, plain: &[u8]) -> Result<Opened> {
        if plain.len() < 18 || plain[0] != FORMAT {
            return Err(Error::Invalid("frame"));
        }
        if plain[1..17] != self.tag() {
            return Err(Error::Invalid("not this envelope's"));
        }
        let (retry_of, payload) = match plain[17] {
            0 => (String::new(), &plain[18..]),
            16 if plain.len() >= 34 => (id_text(&plain[18..34]), &plain[34..]),
            _ => return Err(Error::Invalid("frame")),
        };
        Ok(Opened {
            payload: payload.to_vec(),
            retry_of,
            identity_changed: false,
        })
    }

    fn inbox_key(&self) -> String {
        format!(
            "{}/{}/{}/{}",
            self.channel_id, self.sender_user, self.sender_device, self.op_id
        )
    }

    fn own_group_key(&self) -> String {
        group::name(&self.channel_id, &self.sender_user, &self.sender_device)
    }
}

/// The payload sealed in the envelope [context] describes. It stays staged in
/// the records until [`applied`]: an op opens only once, and a crash or a
/// second delivery must not lose it. [me]: this device's id.
pub fn open(
    records: &mut impl Records,
    me: &str,
    context: &Context,
    sealed: &[u8],
) -> Result<Opened> {
    let inbox_key = context.inbox_key();
    if records.read("keys_taken", &inbox_key)?.is_some() {
        return Ok(Opened::default());
    }
    if let Some(staged) = records.read("inbox", &inbox_key)? {
        let opened = context.decode(&staged)?;
        return Ok(opened);
    }
    let [MARKER, FORMAT, kind, body @ ..] = sealed else {
        return Err(Error::Invalid("not sealed"));
    };
    let sender = address(&context.sender_user, &context.sender_device);
    let (kind, body, shared) = match *kind {
        DEVICES => {
            let (kind, body, content) = for_device(body, uuid(me)?.as_bytes())?;
            (kind, body, Some(content))
        }
        kind => (kind, body, None),
    };
    let (mut plain, identity_changed) = match kind {
        FIRST => session::decrypt_first(records, &sender, body)?,
        MESSAGE => session::decrypt(records, &sender, body)?,
        SIGNAL_FIRST | SIGNAL_MESSAGE => {
            signal::decrypt(records, &sender, body, kind == SIGNAL_FIRST)?
        }
        GROUP => (
            group::decrypt(records, &context.own_group_key(), body)?,
            false,
        ),
        SIGNAL_GROUP => (
            signal::group_decrypt(records, uuid(&context.channel_id)?, &sender, body)?,
            false,
        ),
        _ => return Err(Error::Invalid("kind")),
    };
    let mut opened = context.decode(&plain)?;
    if let Some(content) = shared {
        opened.payload = match &opened.payload[..] {
            [WHOLE, payload @ ..] if content.is_empty() => payload.to_vec(),
            [SHARED, rest @ ..]
                if rest.len() == 64 && rest[32..] == Sha256::digest(content)[..] =>
            {
                content_cipher(&rest[..32])?
                    .decrypt(&[0; 12].into(), content)
                    .map_err(|_| Error::Invalid("content"))?
            }
            _ => return Err(Error::Invalid("content")),
        };
        plain = context.encode(&opened.payload, &opened.retry_of)?;
    }
    opened.identity_changed = identity_changed;
    if !matches!(kind, GROUP | SIGNAL_GROUP) {
        // a message from a phone proves it is that user's current one
        records.write(
            "peer_device",
            &context.sender_user,
            context.sender_device.as_bytes(),
        )?;
        if let [marker @ (GROUP_KEY | SIGNAL_GROUP_KEY), rest @ ..] = &opened.payload[..] {
            if *marker == SIGNAL_GROUP_KEY {
                signal::accept(records, &sender, rest)?;
            } else {
                let (id, key) = rest
                    .split_at_checked(16)
                    .ok_or(Error::Invalid("group key"))?;
                let name = group::name(&id_text(id), &context.sender_user, &context.sender_device);
                group::accept(records, &name, key)?;
            }
            records.write("keys_taken", &inbox_key, &[0])?;
            return Ok(Opened {
                identity_changed,
                ..Default::default()
            });
        }
    }
    if !context.ephemeral {
        records.write("inbox", &inbox_key, &plain)?;
    }
    Ok(opened)
}

/// Whether this phone has published a key for the new encryption. Its app says
/// so in what it sends, and the other phone moves over ([`could_move`]).
pub fn takes_quantum(records: &impl Records) -> Result<bool> {
    Ok(records.read("self", "quantum_prekey")?.is_some())
}

/// Whether we still write to this phone in the old version: if it takes the
/// new one, its keys are worth fetching.
pub fn could_move(records: &impl Records, user: &str, device: &str) -> Result<bool> {
    Ok(version(records, user, device)? == Some(Version::Old))
}

/// This device's part of a message to several, and the content they share.
fn for_device<'a>(body: &'a [u8], me: &[u8]) -> Result<(u8, &'a [u8], &'a [u8])> {
    let short = Error::Invalid("too short");
    let (count, mut rest) = body.split_first().ok_or(short.clone())?;
    let mut ours = None;
    for _ in 0..*count {
        let (head, after) = rest.split_at_checked(19).ok_or(short.clone())?;
        let length = u16::from_be_bytes([head[17], head[18]]) as usize;
        let (message, after) = after.split_at_checked(length).ok_or(short.clone())?;
        if head[..16] == *me && matches!(head[16], FIRST | MESSAGE | SIGNAL_FIRST | SIGNAL_MESSAGE)
        {
            ours = Some((head[16], message));
        }
        rest = after;
    }
    // sent before its sender knew of this device: asked for again like any
    // message that does not open
    let (kind, message) = ours.ok_or(Error::Invalid("not for this device"))?;
    Ok((kind, message, rest))
}

/// The receiver stored what [`open`] gave it: the staged copy can go.
pub fn applied(records: &mut impl Records, context: &Context) -> Result<()> {
    records.remove("inbox", &context.inbox_key())
}

/// [user]'s phone, if there is a session to send to it on. None: claim its
/// keys from the server and give them to [`seal_dm`].
pub fn session_device(records: &impl Records, user: &str) -> Result<Option<String>> {
    let Some(device) = records.read("peer_device", user)? else {
        return Ok(None);
    };
    let device = String::from_utf8(device).map_err(|_| Error::Storage("peer_device".into()))?;
    Ok(version(records, user, &device)?.map(|_| device))
}

/// [user]'s phone [device] could not open what we sent at [sent]: the next message
/// to it starts a new session. Once is enough for all that went before: they may
/// ask for hundreds, and with a session for each they would lose the good ones.
pub fn reset_session(
    records: &mut impl Records,
    user: &str,
    device: &str,
    sent: i64,
    now: i64,
) -> Result<()> {
    let to = address(user, device);
    let last = records.read("session_reset", &to)?;
    let last = last.and_then(|at| std::str::from_utf8(&at).ok()?.parse().ok());
    // one from the future: the clock was set back
    if last.is_some_and(|last| sent < last && last <= now) {
        return Ok(());
    }
    session::archive(records, &to)?;
    signal::archive(records, &to)?;
    records.write("session_reset", &to, now.to_string().as_bytes())?;
    records.write("peer_device", user, device.as_bytes())
}

/// The version we would seal in for this phone; none without a session.
pub fn version(records: &impl Records, user: &str, device: &str) -> Result<Option<Version>> {
    let to = address(user, device);
    Ok(if signal::can_send(records, &to)? {
        Some(Version::New)
    } else {
        session::can_send(records, &to)?.then_some(Version::Old)
    })
}

fn start(records: &mut impl Records, to: &str, bundle: &Bundle) -> Result<bool> {
    match &bundle.quantum {
        Some(quantum) => signal::start(records, to, bundle, quantum),
        None => {
            // gone back to a build without the new version
            records.remove("signal_session", to)?;
            session::start(records, to, bundle)
        }
    }
}

/// Starts a session with [user]'s phone [device] on the keys the server gave
/// for it: what is sealed for them from now on goes there. True when its user's
/// identity changed.
pub fn start_session(
    records: &mut impl Records,
    user: &str,
    device: &str,
    keys: &Bundle,
) -> Result<bool> {
    let changed = start(records, &address(user, device), keys)?;
    records.write("peer_device", user, device.as_bytes())?;
    Ok(changed)
}

/// Seals [plain] for one phone, in the version of the keys claimed from it or,
/// with none claimed, of the session we have. The kind, the message, and
/// whether its user's identity changed.
fn seal_for(
    records: &mut impl Records,
    user: &str,
    device: &str,
    claimed: Option<&Bundle>,
    plain: &[u8],
) -> Result<(u8, Vec<u8>, bool)> {
    let to = address(user, device);
    let started = match claimed {
        Some(bundle) => start(records, &to, bundle)?,
        None => false,
    };
    let version = version(records, user, device)?.ok_or(Error::NoSession)?;
    let (message, first, changed) = match version {
        Version::New => signal::encrypt(records, &to, plain)?,
        Version::Old => session::encrypt(records, &to, plain)?,
    };
    let kind = match (version, first) {
        (Version::Old, true) => FIRST,
        (Version::Old, false) => MESSAGE,
        (Version::New, true) => SIGNAL_FIRST,
        (Version::New, false) => SIGNAL_MESSAGE,
    };
    Ok((kind, message, started || changed))
}

/// Seals [payload] for the 1:1 [context] names, and says whether the peer's
/// identity changed. [claimed]: the peer's phone and its keys, to start a
/// session with it.
pub fn seal_dm(
    records: &mut impl Records,
    context: &Context,
    payload: &[u8],
    retry_of: &str,
    claimed: Option<(&str, &Bundle)>,
) -> Result<(Vec<u8>, bool)> {
    let device = match claimed {
        Some((device, _)) => {
            records.write("peer_device", &context.peer, device.as_bytes())?;
            device.to_string()
        }
        None => session_device(records, &context.peer)?.ok_or(Error::NoSession)?,
    };
    let plain = context.encode(payload, retry_of)?;
    let bundle = claimed.map(|(_, bundle)| bundle);
    let (kind, message, changed) = seal_for(records, &context.peer, &device, bundle, &plain)?;
    Ok(([&[MARKER, FORMAT, kind], &message[..]].concat(), changed))
}

/// Seals [payload] for every one of [targets]: the peer's devices and our own
/// others. Says whose identity changed. With one target in all use
/// [`seal_dm`], which builds from before this read too.
pub fn seal_devices(
    records: &mut impl Records,
    context: &Context,
    payload: &[u8],
    retry_of: &str,
    targets: &[Target],
) -> Result<(Vec<u8>, Vec<String>)> {
    let count = u8::try_from(targets.len()).map_err(|_| Error::Invalid("too many devices"))?;
    let (each, content) = if payload.len() > SHARE_ABOVE {
        let key: [u8; 32] = curve::random();
        let content = content_cipher(&key)?
            .encrypt(&[0; 12].into(), payload)
            .map_err(|_| Error::Invalid("payload"))?;
        (
            [&[SHARED], &key[..], &Sha256::digest(&content)].concat(),
            content,
        )
    } else {
        ([&[WHOLE], payload].concat(), vec![])
    };
    let plain = context.encode(&each, retry_of)?;
    let mut sealed = vec![MARKER, FORMAT, DEVICES, count];
    let mut changed = vec![];
    for target in targets {
        let (kind, message, theirs_changed) =
            seal_for(records, target.user, target.device, target.claimed, &plain)?;
        if theirs_changed && !changed.iter().any(|u| u == target.user) {
            changed.push(target.user.to_string());
        }
        sealed.extend(uuid(target.device)?.as_bytes());
        sealed.push(kind);
        sealed.extend(
            u16::try_from(message.len())
                .map_err(|_| Error::Invalid("too long"))?
                .to_be_bytes(),
        );
        sealed.extend(message);
    }
    sealed.extend(content);
    Ok((sealed, changed))
}

/// Seals [payload] for the group [context] names, on the key its members have.
/// [version]: the new one once [`version`] says so of every device in it.
pub fn seal_group(
    records: &mut impl Records,
    context: &Context,
    payload: &[u8],
    retry_of: &str,
    version: Version,
) -> Result<Vec<u8>> {
    let plain = context.encode(payload, retry_of)?;
    let (kind, message) = match version {
        Version::Old => (
            GROUP,
            group::encrypt(records, &context.own_group_key(), &plain)?,
        ),
        Version::New => {
            let us = address(&context.sender_user, &context.sender_device);
            let group = uuid(&context.channel_id)?;
            (
                SIGNAL_GROUP,
                signal::group_encrypt(records, group, &us, &plain)?,
            )
        }
    };
    Ok([&[MARKER, FORMAT, kind], &message[..]].concat())
}

/// Someone left [group]: the next message to it is on a new key, which only
/// those who get it then can read.
pub fn drop_group_key(
    records: &mut impl Records,
    group: &str,
    user: &str,
    device: &str,
    version: Version,
) -> Result<()> {
    match version {
        Version::Old => records.remove("sender_key", &group::name(group, user, device)),
        Version::New => signal::drop_group(records, uuid(group)?, &address(user, device)),
    }
}

/// The 1:1 payload that hands a member our key for the group, made if there
/// is none yet.
pub fn group_key(
    records: &mut impl Records,
    group: &str,
    user: &str,
    device: &str,
    version: Version,
) -> Result<Vec<u8>> {
    let id = uuid(group)?;
    if version == Version::New {
        let key = signal::distribution(records, id, &address(user, device))?;
        return Ok([&[SIGNAL_GROUP_KEY], &key[..]].concat());
    }
    let key = group::distribution(records, &group::name(group, user, device))?;
    Ok([&[GROUP_KEY], &id.as_bytes()[..], &key].concat())
}
