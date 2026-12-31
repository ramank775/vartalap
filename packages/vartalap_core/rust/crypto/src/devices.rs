//! Whose phone is whose: an account's devices, signed by its main phone
//! (SYNC_PROTOCOL §6a.8). The server hands the list out, but cannot add a
//! device to it: a contact would send to that one too, and nobody would see.

use prost::Message;

use crate::proto::{DeviceEntry, DeviceList, IdentityKeyPair};
use crate::session::{stored, wire};
use crate::{curve, Error, Records, Result};

/// Said before the list when signing, so the signature is good for nothing
/// else the identity key signs.
const PURPOSE: &[u8] = b"VartalapDevices1";
const SIGNATURE: usize = 64;
const RECORDS: &str = "device_list";

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Device {
    pub id: String,
    pub identity: Vec<u8>,
}

/// This account's list, signed by this phone, the main one, which comes first.
/// [revision] goes up with every change.
pub fn sign_devices(
    records: &impl Records,
    user: &str,
    revision: u32,
    devices: &[Device],
) -> Result<Vec<u8>> {
    let ours = records
        .read("self", "identity")?
        .ok_or(Error::Storage("no identity of our own".into()))?;
    let ours: IdentityKeyPair = stored(&ours)?;
    if devices.first().map(|d| &d.identity[..]) != Some(ours.public_key()) {
        return Err(Error::Invalid("the main phone comes first"));
    }
    let list = DeviceList {
        user: Some(user.into()),
        revision: Some(revision),
        devices: devices
            .iter()
            .map(|d| DeviceEntry {
                id: Some(d.id.clone()),
                identity: Some(d.identity.clone()),
            })
            .collect(),
    }
    .encode_to_vec();
    let signature = curve::sign(ours.private_key(), &[PURPOSE, &list].concat())?;
    Ok([&signature[..], &list].concat())
}

/// Checks and keeps the list the server gave for [user]. True when their main
/// phone is another one than before (decision 184: accepted, and said in the
/// chat). An older list than the one we have is refused.
pub fn accept_devices(records: &mut impl Records, user: &str, signed: &[u8]) -> Result<bool> {
    if signed.len() < SIGNATURE {
        return Err(Error::Invalid("too short"));
    }
    let (signature, bytes) = signed.split_at(SIGNATURE);
    let list: DeviceList = wire(bytes)?;
    let main = list.devices.first().ok_or(Error::Invalid("no devices"))?;
    if list.user() != user || !curve::verify(main.identity(), &[PURPOSE, bytes].concat(), signature)
    {
        return Err(Error::Invalid("signature on the device list"));
    }
    for (at, device) in list.devices.iter().enumerate() {
        curve::point(device.identity())?;
        if device.id().is_empty() || list.devices[..at].iter().any(|d| d.id() == device.id()) {
            return Err(Error::Invalid("device list"));
        }
    }
    let before = load(records, user)?;
    let same_phone = |l: &DeviceList| {
        l.devices
            .first()
            .is_some_and(|d| d.identity == main.identity)
    };
    if before.is_some_and(|b| same_phone(&b) && b.revision() > list.revision()) {
        return Err(Error::Invalid("an old device list"));
    }
    let pinned = records.read("identity_pin", user)?;
    let changed = pinned.as_deref().is_some_and(|key| key != main.identity());
    records.write("identity_pin", user, main.identity())?;
    records.write(RECORDS, user, bytes)?;
    Ok(changed)
}

fn load(records: &impl Records, user: &str) -> Result<Option<DeviceList>> {
    records
        .read(RECORDS, user)?
        .map(|bytes| stored(&bytes))
        .transpose()
}

/// [user]'s devices, the main one first; empty before any list came.
pub fn devices(records: &impl Records, user: &str) -> Result<Vec<Device>> {
    let list = load(records, user)?.unwrap_or_default();
    Ok(list
        .devices
        .into_iter()
        .map(|d| Device {
            id: d.id.unwrap_or_default(),
            identity: d.identity.unwrap_or_default(),
        })
        .collect())
}
