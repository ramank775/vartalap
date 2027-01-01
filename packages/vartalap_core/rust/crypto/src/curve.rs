//! Curve25519 keys as Signal writes them (a type byte, 5, before a public
//! key), their agreement, and XEdDSA signatures with the same keys.

use curve25519_dalek::{
    edwards::EdwardsPoint, montgomery::MontgomeryPoint, scalar::clamp_integer, scalar::Scalar,
};
use sha2::{Digest, Sha512};

use crate::{Error, Result};

const TYPE: u8 = 5;

#[derive(Clone)]
pub struct KeyPair {
    /// With the type byte.
    pub public: Vec<u8>,
    pub private: Vec<u8>,
}

pub fn random<const N: usize>() -> [u8; N] {
    let mut bytes = [0; N];
    getrandom::fill(&mut bytes).expect("the system has random bytes");
    bytes
}

impl KeyPair {
    pub fn generate() -> KeyPair {
        let private = clamp_integer(random());
        let mut public = vec![TYPE];
        public.extend(EdwardsPoint::mul_base_clamped(private).to_montgomery().0);
        KeyPair {
            public,
            private: private.to_vec(),
        }
    }
}

/// The 32 bytes of a public key that has its type byte.
pub fn point(public: &[u8]) -> Result<[u8; 32]> {
    match public {
        [TYPE, key @ ..] if key.len() == 32 => Ok(key.try_into().unwrap()),
        _ => Err(Error::Invalid("public key")),
    }
}

fn private_key(private: &[u8]) -> Result<[u8; 32]> {
    private
        .try_into()
        .map_err(|_| Error::Invalid("private key"))
}

pub fn agree(public: &[u8], private: &[u8]) -> Result<[u8; 32]> {
    let shared = MontgomeryPoint(point(public)?)
        .mul_clamped(private_key(private)?)
        .0;
    // a low-order point: the "secret" would be known to anyone
    if shared == [0; 32] {
        return Err(Error::Invalid("public key"));
    }
    Ok(shared)
}

fn hash(parts: &[&[u8]]) -> Scalar {
    let mut sha = Sha512::new();
    for part in parts {
        sha.update(part);
    }
    Scalar::from_bytes_mod_order_wide(&sha.finalize().into())
}

/// XEdDSA: an Ed25519 signature by the Montgomery key, the sign bit of its
/// Edwards form in the signature's own spare bit.
pub fn sign(private: &[u8], message: &[u8]) -> Result<[u8; 64]> {
    let private = clamp_integer(private_key(private)?);
    let a = Scalar::from_bytes_mod_order(private);
    let public = EdwardsPoint::mul_base(&a).compress().0;
    let mut diversifier = [0xff; 32];
    diversifier[0] = 0xfe;
    let r = hash(&[&diversifier, &private, message, &random::<64>()]);
    let big_r = EdwardsPoint::mul_base(&r).compress().0;
    let s = hash(&[&big_r, &public, message]) * a + r;
    let mut signature = [0; 64];
    signature[..32].copy_from_slice(&big_r);
    signature[32..].copy_from_slice(&s.to_bytes());
    signature[63] |= public[31] & 0x80;
    Ok(signature)
}

pub fn verify(public: &[u8], message: &[u8], signature: &[u8]) -> bool {
    let (Ok(mut key), Ok(signature)) = (point(public), <[u8; 64]>::try_from(signature)) else {
        return false;
    };
    key[31] &= 0x7f;
    let Some(a) = MontgomeryPoint(key).to_edwards(signature[63] >> 7) else {
        return false;
    };
    let big_r: [u8; 32] = signature[..32].try_into().unwrap();
    let mut s: [u8; 32] = signature[32..].try_into().unwrap();
    s[31] &= 0x7f;
    let Some(s) = Option::<Scalar>::from(Scalar::from_canonical_bytes(s)) else {
        return false;
    };
    let h = hash(&[&big_r, &a.compress().0, message]);
    EdwardsPoint::vartime_double_scalar_mul_basepoint(&h, &-a, &s)
        .compress()
        .0
        == big_r
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn both_sides_agree_and_a_signature_holds_only_for_its_message() {
        for _ in 0..32 {
            let (a, b) = (KeyPair::generate(), KeyPair::generate());
            assert_eq!(agree(&a.public, &b.private), agree(&b.public, &a.private));
            let mut signature = sign(&a.private, b"message").unwrap();
            assert!(verify(&a.public, b"message", &signature));
            assert!(!verify(&a.public, b"massage", &signature));
            assert!(!verify(&b.public, b"message", &signature));
            signature[40] ^= 1;
            assert!(!verify(&a.public, b"message", &signature));
        }
        let mut zero = [0; 33];
        zero[0] = TYPE;
        assert!(agree(&zero, &KeyPair::generate().private).is_err());
    }
}
