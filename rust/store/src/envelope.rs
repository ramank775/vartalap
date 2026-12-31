//! An op as the server sends it, its ids in text, and what the ids say.

use prost::Message;
use sha2::{Digest, Sha256};
use uuid::Uuid;

use crate::proto::wire;

/// The Dart `InboundEnvelope`.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Envelope {
    pub op_id: String,
    /// A group's UUID, or a DM's derived `d…` id.
    pub channel_id: String,
    /// From the op id's user bits; empty for a server event without one.
    pub sender_user: String,
    /// Empty on a server event.
    pub sender_device: String,
    /// A DM's other person as its sender named them, so us; empty in a group.
    pub peer: String,
    pub payload: Vec<u8>,
    pub ephemeral: bool,
    pub ttl_sec: u32,
    pub flags: u32,
    pub server_ms: i64,
}

/// First byte of the server's own events; a phone's payloads never start so.
pub const SERVER_EVENT: u8 = 0x53;

impl Envelope {
    /// None for a malformed one: the server never sends it, and nothing could
    /// apply it.
    pub fn from_wire(bytes: &[u8]) -> Option<Envelope> {
        let env = wire::Envelope::decode(bytes).ok()?;
        let op_id = Uuid::from_slice(&env.op_id).ok()?;
        // a server event carries the server's own op id, whose user bits name
        // someone only in a UUIDv7 it minted with them
        let named = env.payload.first() != Some(&SERVER_EVENT) || op_id.get_version_num() == 7;
        let sender_user = if named {
            user_of(&op_id)
        } else {
            String::new()
        };
        let (channel_id, peer) = match (&env.peer[..], &env.channel_id[..]) {
            ([], group) => (Uuid::from_slice(group).ok()?.to_string(), String::new()),
            (peer, []) if !sender_user.is_empty() => {
                let peer = user_text(peer)?;
                (dm_channel(&sender_user, &peer), peer)
            }
            _ => return None,
        };
        let sender_device = match &env.sender_device_id[..] {
            [] => String::new(),
            id => Uuid::from_slice(id).ok()?.to_string(),
        };
        Some(Envelope {
            op_id: op_id.to_string(),
            channel_id,
            sender_user,
            sender_device,
            peer,
            payload: env.payload,
            ephemeral: env.ephemeral,
            ttl_sec: env.ttl_sec,
            flags: env.flags,
            server_ms: env.server_timestamp_ms as i64,
        })
    }

    /// The sender's clock when it made the op; 0 for an id that is no UUID.
    pub fn client_ms(&self) -> i64 {
        let hex: String = self.op_id.chars().filter(|c| *c != '-').collect();
        match hex.get(..12) {
            Some(ms) if hex.len() == 32 => i64::from_str_radix(ms, 16).unwrap_or(0),
            _ => 0,
        }
    }
}

/// The user id in a UUIDv7 of ours: the 36 bits after the variant.
pub fn user_of(id: &Uuid) -> String {
    let bits = id
        .as_bytes()
        .iter()
        .fold(0u128, |all, b| all << 8 | u128::from(*b));
    format!("{:09x}", (bits >> 26) & 0xf_ffff_ffff)
}

fn user_text(bytes: &[u8]) -> Option<String> {
    match bytes {
        [0..=0x0f, _, _, _, _] => {
            let hex: String = bytes.iter().map(|b| format!("{b:02x}")).collect();
            Some(hex[1..].into())
        }
        _ => None,
    }
}

/// When a UUIDv7 was made; none for another id.
pub fn made_ms(id: &str) -> Option<i64> {
    let id = Uuid::parse_str(id).ok()?;
    let ms = id.as_bytes()[..6]
        .iter()
        .fold(0, |all, b| all << 8 | i64::from(*b));
    (id.get_version_num() == 7).then_some(ms)
}

/// The id of two people's chat, which both sides work out from their user ids.
pub fn dm_channel(a: &str, b: &str) -> String {
    let (low, high) = if a <= b { (a, b) } else { (b, a) };
    let hash = Sha256::digest(format!("{low}\0{high}"));
    let hex: String = hash.iter().map(|b| format!("{b:02x}")).collect();
    format!("d{}", &hex[..31])
}

pub fn is_dm(channel: &str) -> bool {
    channel.len() == 32
        && channel.starts_with('d')
        && channel
            .bytes()
            .all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}
