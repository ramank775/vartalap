//! Photos, videos and files, encrypted before they leave the phone (decisions 188
//! and 190), byte for byte as the Dart `attachment.dart`: the server tells two of
//! the same by that. The key is a hash of the file and the nonce a hash of the
//! key. A sealed one is a version byte, the nonce, ChaCha20-Poly1305's ciphertext
//! and its tag. By BoringSSL, which has all of it in assembly.
//!
//! ponytail: a file is whole in memory meanwhile; the server takes none above
//! 25 MB. In pieces if that grows.

use std::fs::{self, File};
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};

use boring::aead::{AeadCtx, Algorithm};
use boring::hash::{hash, MessageDigest};
use boring::sha::{sha256, Sha256};

/// 1 had a key by chance, and opens the same way.
const VERSION: u8 = 2;
const HEAD: usize = 1 + 12;
const TAG: usize = 16;

fn bad(why: &str) -> io::Error {
    io::Error::other(why)
}

/// The key the file [plain] is sealed with: the same for the same bytes.
pub fn key_of(plain: &Path) -> io::Result<[u8; 32]> {
    let mut file = File::open(plain)?;
    let (mut sha, mut piece) = (tagged(), vec![0; 1 << 16]);
    loop {
        match file.read(&mut piece)? {
            0 => return Ok(sha.finish()),
            n => sha.update(&piece[..n]),
        }
    }
}

fn tagged() -> Sha256 {
    let mut sha = Sha256::new();
    sha.update(b"vartalap media key v2");
    sha
}

/// Seals the file [plain] into [out]. Its key, and the MD5 of what is in [out].
pub fn seal(plain: &Path, out: &Path) -> io::Result<([u8; 32], Vec<u8>)> {
    let bytes = fs::read(plain)?;
    let mut sha = tagged();
    sha.update(&bytes);
    let key = sha.finish();
    let nonce = sha256(&[b"vartalap media nonce v2", &key[..]].concat());
    let mut sealed = Vec::with_capacity(HEAD + bytes.len() + TAG);
    sealed.push(VERSION);
    sealed.extend(&nonce[..12]);
    sealed.extend(&bytes);
    drop(bytes);
    let mut tag = [0; TAG];
    let mut cipher = AeadCtx::new_default_tag(&Algorithm::chacha20_poly1305(), &key)?;
    cipher.seal_in_place_mut(&nonce[..12], &mut sealed[HEAD..], &mut tag, b"")?;
    sealed.extend(tag);
    write(out, &sealed)?;
    Ok((key, hash(MessageDigest::md5(), &sealed)?.to_vec()))
}

/// Opens the file [sealed] into [out], which is there only if all of it was made
/// with [key].
pub fn open(key: &[u8], sealed: &Path, out: &Path) -> io::Result<()> {
    let mut bytes = fs::read(sealed)?;
    if bytes.len() < HEAD + TAG || !(1..=VERSION).contains(&bytes[0]) || key.len() != 32 {
        return Err(bad("not an encrypted attachment"));
    }
    let tag = bytes.split_off(bytes.len() - TAG);
    let (head, body) = bytes.split_at_mut(HEAD);
    let mut cipher = AeadCtx::new_default_tag(&Algorithm::chacha20_poly1305(), key)?;
    cipher
        .open_in_place_mut(&head[1..], body, &tag, b"")
        .map_err(|_| bad("another key, or changed"))?;
    write(out, body)
}

/// Whole, or not there at all.
fn write(out: &Path, bytes: &[u8]) -> io::Result<()> {
    let mut part = out.as_os_str().to_owned();
    part.push(".part");
    let part = PathBuf::from(part);
    let written = File::create(&part)
        .and_then(|mut file| file.write_all(bytes).and_then(|()| file.sync_all()))
        .and_then(|()| fs::rename(&part, out));
    if written.is_err() {
        let _ = fs::remove_file(&part);
    }
    written
}
