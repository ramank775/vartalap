//! A new phone's keys. Vartalap's are made by its Dart code until that has moved.

use prost::Message;

use crate::curve::{self, KeyPair};
use crate::proto::{IdentityKeyPair, PreKeyRecord, SignedPreKeyRecord};
use crate::{Bundle, Records, Result};

/// Makes this phone's identity, its signed key and one key for a single use,
/// and gives what to publish of them.
pub fn create_keys(records: &mut impl Records) -> Result<Bundle> {
    let (identity, signed, once) = (
        KeyPair::generate(),
        KeyPair::generate(),
        KeyPair::generate(),
    );
    let signature = curve::sign(&identity.private, &signed.public)?.to_vec();
    // as the Dart `generateRegistrationId`: 1 to 16380
    let registration_id = 1 + u32::from_be_bytes(curve::random()) % 16380;
    let published = Bundle {
        registration_id,
        identity: identity.public.to_vec(),
        signed_pre_key_id: 1,
        signed_pre_key: signed.public.to_vec(),
        signature: signature.clone(),
        pre_key: Some((1, once.public.to_vec())),
        quantum: None,
    };
    records.write("self", "registration", &registration_id.to_be_bytes())?;
    let identity = IdentityKeyPair {
        public_key: Some(identity.public),
        private_key: Some(identity.private),
    };
    records.write("self", "identity", &identity.encode_to_vec())?;
    let signed = SignedPreKeyRecord {
        id: Some(1),
        public_key: Some(signed.public),
        private_key: Some(signed.private),
        signature: Some(signature),
        timestamp: Some(0),
    };
    records.write("signed_prekey", "1", &signed.encode_to_vec())?;
    let once = PreKeyRecord {
        id: Some(1),
        public_key: Some(once.public),
        private_key: Some(once.private),
    };
    records.write("prekey", "1", &once.encode_to_vec())?;
    Ok(published)
}
