//! Our sealed payload (SYNC_PROTOCOL §6a.7, decisions 188 and 218) over the
//! sessions, as the Dart `E2eeCrypto` and `E2eeOperationContext`.

use chacha20poly1305::{
    aead::{Aead, KeyInit},
    ChaCha20Poly1305,
};
use sha2::{Digest, Sha256};

use crate::session::{self, address, Bundle};
use crate::{curve, group, Error, Records, Result};

const MARKER: u8 = 0x45;
const FORMAT: u8 = 2;
const FIRST: u8 = 1;
const MESSAGE: u8 = 2;
const GROUP: u8 = 3;
/// A 1:1 message to several devices: how many, then for each its id (16
/// bytes), its kind (FIRST or MESSAGE), a 2-byte length and the Signal
/// message; the rest is the content, if it was worth sealing only once.
const DEVICES: u8 = 6;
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
    /// The `ChatPayload`; empty for a group key, which is taken here.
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

fn uuid_bytes(text: &str) -> Result<Vec<u8>> {
    let hex: String = text.chars().filter(|c| *c != '-').collect();
    if text.len() != 36 || hex.len() != 32 || !hex.is_ascii() {
        return Err(Error::Invalid("id"));
    }
    (0..32)
        .step_by(2)
        .map(|at| u8::from_str_radix(&hex[at..at + 2], 16).map_err(|_| Error::Invalid("id")))
        .collect()
}

fn uuid_text(bytes: &[u8]) -> String {
    let hex: String = bytes.iter().map(|b| format!("{b:02x}")).collect();
    [
        &hex[..8],
        &hex[8..12],
        &hex[12..16],
        &hex[16..20],
        &hex[20..],
    ]
    .join("-")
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
            uuid_bytes(retry_of)?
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
            16 if plain.len() >= 34 => (uuid_text(&plain[18..34]), &plain[34..]),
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
        return context.decode(&staged);
    }
    let [MARKER, FORMAT, kind, body @ ..] = sealed else {
        return Err(Error::Invalid("not sealed"));
    };
    let sender = address(&context.sender_user, &context.sender_device);
    let (kind, body, shared) = match *kind {
        DEVICES => {
            let (kind, body, content) = for_device(body, &uuid_bytes(me)?)?;
            (kind, body, Some(content))
        }
        kind => (kind, body, None),
    };
    let (mut plain, identity_changed) = match kind {
        FIRST => session::decrypt_first(records, &sender, body)?,
        MESSAGE => session::decrypt(records, &sender, body)?,
        GROUP => (
            group::decrypt(records, &context.own_group_key(), body)?,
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
    if kind != GROUP {
        // a message from a phone proves it is that user's current one
        records.write(
            "peer_device",
            &context.sender_user,
            context.sender_device.as_bytes(),
        )?;
        if let [GROUP_KEY, rest @ ..] = &opened.payload[..] {
            if rest.len() < 16 {
                return Err(Error::Invalid("group key"));
            }
            let (id, key) = rest.split_at(16);
            let name = group::name(&uuid_text(id), &context.sender_user, &context.sender_device);
            group::accept(records, &name, key)?;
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

/// This device's part of a message to several, and the content they share.
fn for_device<'a>(body: &'a [u8], me: &[u8]) -> Result<(u8, &'a [u8], &'a [u8])> {
    let short = Error::Invalid("too short");
    let (count, mut rest) = body.split_first().ok_or(short.clone())?;
    let mut ours = None;
    for _ in 0..*count {
        let (head, after) = rest.split_at_checked(19).ok_or(short.clone())?;
        let length = u16::from_be_bytes([head[17], head[18]]) as usize;
        let (message, after) = after.split_at_checked(length).ok_or(short.clone())?;
        if head[..16] == *me && matches!(head[16], FIRST | MESSAGE) {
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
    Ok(session::can_send(records, &address(user, &device))?.then_some(device))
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
    let mut changed = false;
    let device = match claimed {
        Some((device, bundle)) => {
            changed = session::start(records, &address(&context.peer, device), bundle)?;
            records.write("peer_device", &context.peer, device.as_bytes())?;
            device.to_string()
        }
        None => session_device(records, &context.peer)?.ok_or(Error::NoSession)?,
    };
    let plain = context.encode(payload, retry_of)?;
    let (message, first, pinned) =
        session::encrypt(records, &address(&context.peer, &device), &plain)?;
    let kind = if first { FIRST } else { MESSAGE };
    Ok((
        [&[MARKER, FORMAT, kind], &message[..]].concat(),
        changed || pinned,
    ))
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
        let to = address(target.user, target.device);
        let started = match target.claimed {
            Some(bundle) => session::start(records, &to, bundle)?,
            None => false,
        };
        let (message, first, pinned) = session::encrypt(records, &to, &plain)?;
        if (started || pinned) && !changed.iter().any(|u| u == target.user) {
            changed.push(target.user.to_string());
        }
        sealed.extend(uuid_bytes(target.device)?);
        sealed.push(if first { FIRST } else { MESSAGE });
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
pub fn seal_group(
    records: &mut impl Records,
    context: &Context,
    payload: &[u8],
    retry_of: &str,
) -> Result<Vec<u8>> {
    let plain = context.encode(payload, retry_of)?;
    let message = group::encrypt(records, &context.own_group_key(), &plain)?;
    Ok([&[MARKER, FORMAT, GROUP], &message[..]].concat())
}

/// The 1:1 payload that hands a member our key for the group, made if there
/// is none yet.
pub fn group_key(
    records: &mut impl Records,
    group: &str,
    user: &str,
    device: &str,
) -> Result<Vec<u8>> {
    let key = group::distribution(records, &group::name(group, user, device))?;
    Ok([&[GROUP_KEY], &uuid_bytes(group)?[..], &key].concat())
}
