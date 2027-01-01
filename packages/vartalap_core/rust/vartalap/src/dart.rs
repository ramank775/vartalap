//! What Dart calls (packages/vartalap_core/lib/vartalap_core.dart).

use std::collections::BTreeMap;
use std::ffi::{c_char, CString};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use base64::{prelude::BASE64_STANDARD, Engine};
use serde_json::{json, Value};

use crate::{files, job, online, running, Store};

/// The accounts that are open, by number: the app's, and that of a Flutter that
/// runs in the background beside it.
static OPEN: Mutex<BTreeMap<u64, Arc<Mutex<Store>>>> = Mutex::new(BTreeMap::new());
/// No number is given twice: one may be closed again.
static NEXT: AtomicU64 = AtomicU64::new(1);

/// One that broke off left no half change: its transaction went with it.
fn open_ones() -> MutexGuard<'static, BTreeMap<u64, Arc<Mutex<Store>>>> {
    OPEN.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Does what the JSON at [ask], [len] bytes, says, and waits for the database:
/// not for the thread that draws. `open`, an account, answers with its `phone`;
/// `close` ends that; `fetch` is [`online::fetch`]'s, which waits for the network
/// beside the others; the rest, with a `phone`, is [`running::ask`]'s. What is done
/// to [`files`] needs none: `seal` and `unseal`, `from` one `to` another, and
/// `keyOf`, its path. The answer is JSON too, `{"error": why}` if it went wrong, and goes to
/// [`vartalap_core_free`].
///
/// # Safety
/// [ask] points to [len] bytes that stay as they are meanwhile.
#[no_mangle]
pub unsafe extern "C" fn vartalap_core_ask(ask: *const u8, len: usize) -> *mut c_char {
    let ask = std::slice::from_raw_parts(ask, len);
    let answer = catch_unwind(AssertUnwindSafe(|| answer(ask)))
        .unwrap_or(Err("the core broke off".into()))
        .unwrap_or_else(|why| json!({ "error": why }));
    // JSON writes a 0 in a text as \u0000, so there is none in it
    CString::new(answer.to_string())
        .unwrap_or_default()
        .into_raw()
}

/// # Safety
/// [answer] is from [`vartalap_core_ask`], and not freed before.
#[no_mangle]
pub unsafe extern "C" fn vartalap_core_free(answer: *mut c_char) {
    drop(CString::from_raw(answer));
}

fn answer(ask: &[u8]) -> Result<Value, String> {
    let ask: Value = serde_json::from_slice(ask).map_err(|why| why.to_string())?;
    if let Some(account) = ask.get("open") {
        let key = account["key"].as_str().ok_or("no key")?;
        let key = BASE64_STANDARD.decode(key).map_err(|_| "not a key")?;
        let store = job::open(account, &key)?;
        let store = Arc::new(Mutex::new(store));
        let phone = NEXT.fetch_add(1, Ordering::Relaxed);
        open_ones().insert(phone, store);
        return Ok(json!({ "phone": phone }));
    }
    let (path, base64) = (
        |of: &Value| of.as_str().map(PathBuf::from).ok_or("no path"),
        |bytes: &[u8]| BASE64_STANDARD.encode(bytes),
    );
    let why = |why: std::io::Error| why.to_string();
    if let Some(of) = ask.get("seal") {
        let (key, md5) = files::seal(&path(&of["from"])?, &path(&of["to"])?).map_err(why)?;
        return Ok(json!({ "key": base64(&key), "md5": base64(&md5) }));
    }
    if let Some(of) = ask.get("unseal") {
        let key = BASE64_STANDARD.decode(of["key"].as_str().unwrap_or_default());
        let key = key.map_err(|_| "not a key")?;
        files::open(&key, &path(&of["from"])?, &path(&of["to"])?).map_err(why)?;
        return Ok(json!({}));
    }
    if let Some(of) = ask.get("keyOf") {
        let key = files::key_of(&path(of)?).map_err(why)?;
        return Ok(json!({ "key": base64(&key) }));
    }
    let phone = ask["phone"].as_u64().ok_or("no phone")?;
    if ask["close"] == true {
        open_ones().remove(&phone);
        return Ok(json!({}));
    }
    let store = open_ones().get(&phone).cloned().ok_or("not open")?;
    if let Some(of) = ask.get("fetch") {
        return online::fetch(&store, of);
    }
    let mut store = store.lock().unwrap_or_else(PoisonError::into_inner);
    running::ask(&mut store, &ask)
}

#[test]
fn what_makes_no_sense_is_an_error_and_not_the_end() {
    for ask in [
        &b"?"[..],
        b"{}",
        b"{\"phone\": 7, \"turn\": {}}",
        b"{\"open\": {\"key\": \"AAAA\", \"db\": \"/nowhere\"}}",
    ] {
        let said = unsafe { vartalap_core_ask(ask.as_ptr(), ask.len()) };
        let text = unsafe { std::ffi::CStr::from_ptr(said) }.to_str().unwrap();
        assert!(text.starts_with("{\"error\":"), "{text}");
        unsafe { vartalap_core_free(said) };
    }
}
