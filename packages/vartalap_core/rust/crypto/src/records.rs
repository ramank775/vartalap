//! How a crypto record is encrypted on the phone's disk, as the Dart
//! `E2eeRecordStore`: a version byte, a 12-byte nonce, the ciphertext and its
//! 16-byte tag, bound to the account and the record's own name.

use aes_gcm::Aes256Gcm;
use chacha20poly1305::{
    aead::{Aead, KeyInit, Payload},
    ChaCha20Poly1305,
};

use crate::{curve, Error, Result};

pub struct RecordCipher {
    account: String,
    key: [u8; 32],
}

impl RecordCipher {
    /// [key]: the account's wrapping key from the phone's secure storage.
    pub fn new(account: &str, key: [u8; 32]) -> RecordCipher {
        RecordCipher {
            account: account.into(),
            key,
        }
    }

    fn bound_to(&self, namespace: &str, key: &str) -> Vec<u8> {
        serde_json::json!([1, self.account, namespace, key])
            .to_string()
            .into_bytes()
    }

    pub fn seal(&self, namespace: &str, key: &str, record: &[u8]) -> Vec<u8> {
        let nonce: [u8; 12] = curve::random();
        let aad = self.bound_to(namespace, key);
        let sealed = ChaCha20Poly1305::new(&self.key.into())
            .encrypt(
                &nonce.into(),
                Payload {
                    msg: record,
                    aad: &aad,
                },
            )
            .expect("a record fits");
        [&[2], &nonce[..], &sealed].concat()
    }

    /// Version 1, AES-GCM, is what builds before October 2026 wrote.
    pub fn open(&self, namespace: &str, key: &str, sealed: &[u8]) -> Result<Vec<u8>> {
        let damaged = || Error::Storage(format!("damaged record in {namespace}"));
        if sealed.len() < 29 {
            return Err(damaged());
        }
        let nonce: [u8; 12] = sealed[1..13].try_into().unwrap();
        let aad = self.bound_to(namespace, key);
        let payload = Payload {
            msg: &sealed[13..],
            aad: &aad,
        };
        match sealed[0] {
            1 => Aes256Gcm::new(&self.key.into()).decrypt(&nonce.into(), payload),
            2 => ChaCha20Poly1305::new(&self.key.into()).decrypt(&nonce.into(), payload),
            _ => return Err(damaged()),
        }
        .map_err(|_| damaged())
    }
}
