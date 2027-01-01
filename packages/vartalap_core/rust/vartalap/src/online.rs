//! The server, asked from here: on a phone that was just woken the fetch goes out
//! with the first packet ([`vartalap_net`]), which Android's own client cannot.

use std::path::{Path, PathBuf};
use std::sync::{Mutex, PoisonError};
use std::time::{Duration, Instant};

use base64::{prelude::BASE64_STANDARD, Engine};
use courier::crypto::Records;
use courier::wake::{Answer, Host};
use serde_json::{json, Value};
use vartalap_net::{Https, Left};

use crate::{Shown, Store};

/// The phone, but for what it asks the server.
pub struct Online<'h, H> {
    phone: &'h mut H,
    /// None once it failed: the phone's own way is as good then.
    https: Option<Https>,
    who: Who,
}

/// Whom the requests are to, and the headers that say whose they are.
type Who = (String, Vec<(String, String)>);

/// The connection of the last time, for the next if that is soon.
static LAST: Mutex<Option<(Who, Https)>> = Mutex::new(None);

/// The one question that goes as early data: it changes nothing at the server.
const FETCH: &str = "/v3.0/sync/pending";

/// A failure after this long leaves no time for another way.
const SOON: Duration = Duration::from_secs(1);

/// Where [`Left`] is kept, by the server's url: among the encryption's records,
/// sealed like them.
const KEPT: &str = "https";

impl<'h, H: Host<Shown>> Online<'h, H> {
    /// None without a `url`, and for one that is not https.
    pub fn new(account: &Value, store: &mut Store, phone: &'h mut H) -> Option<Self> {
        let url = account["url"].as_str()?;
        let headers = account["headers"].as_object()?.iter();
        let headers = headers.filter_map(|(name, v)| Some((name.clone(), v.as_str()?.into())));
        let who: Who = (url.into(), headers.collect());
        let last = LAST
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take()
            .filter(|(before, _)| *before == who);
        let https = match last {
            Some((_, https)) => https,
            None => {
                let roots = account["roots"].as_str().map_or_else(roots, PathBuf::from);
                let left = store.with_keys(|keys| Ok(keys.read(KEPT, url)?));
                let left = left.ok().flatten().and_then(|kept| read(&kept));
                match Https::new(url, &who.1, &roots, left.unwrap_or_default()) {
                    Ok(https) => https?,
                    Err(why) => {
                        phone.log(&format!("HTTPS: {why}"));
                        return None;
                    }
                }
            }
        };
        Some(Online {
            phone,
            https: Some(https),
            who,
        })
    }

    /// Nothing more to ask: keeps what the next time can use.
    pub fn over(self, store: &mut Store) {
        // without it the next connection starts as the first did
        let Some(mut https) = self.https else {
            // it may be what was kept that does not work
            let _ = store.with_keys(|keys| Ok(keys.remove(KEPT, &self.who.0)?));
            return;
        };
        let left = write(&https.leave());
        let _ = store.with_keys(|keys| Ok(keys.write(KEPT, &self.who.0, &left)?));
        *LAST.lock().unwrap_or_else(PoisonError::into_inner) = Some((self.who, https));
    }

    /// [otherwise]: the phone's own way.
    fn ask(
        &mut self,
        path: &str,
        body: Option<&str>,
        otherwise: impl FnOnce(&mut H) -> Option<Answer>,
    ) -> Option<Answer> {
        let Some(https) = &mut self.https else {
            return otherwise(self.phone);
        };
        let began = Instant::now();
        let harmless = body.is_none() && path.starts_with(FETCH);
        let answer = https.ask(path, body, harmless);
        for line in https.take_log() {
            self.phone.log(&line);
        }
        match answer {
            Ok(answer) => Some(Answer {
                status: answer.status,
                body: answer.body,
            }),
            Err(why) => {
                self.phone.log(&format!("HTTPS: {why}"));
                self.https = None;
                (began.elapsed() < SOON)
                    .then(|| otherwise(self.phone))
                    .flatten()
            }
        }
    }
}

impl<H: Host<Shown>> Host<Shown> for Online<'_, H> {
    fn now(&self) -> i64 {
        self.phone.now()
    }

    fn get(&mut self, path: &str) -> Option<Answer> {
        self.ask(path, None, |phone| phone.get(path))
    }

    fn post(&mut self, path: &str, body: &str) -> Option<Answer> {
        self.ask(path, Some(body), |phone| phone.post(path, body))
    }

    fn show(&mut self, shown: &Shown) {
        self.phone.show(shown);
    }

    fn log(&mut self, line: &str) {
        self.phone.log(line);
    }

    fn wait(&mut self, ms: i64) {
        self.phone.wait(ms);
    }
}

/// The certificates Android trusts: since Android 14 they come with an update of
/// their own.
fn roots() -> PathBuf {
    let updated = Path::new("/apex/com.android.conscrypt/cacerts");
    if updated.is_dir() {
        return updated.into();
    }
    "/system/etc/security/cacerts".into()
}

fn write(left: &Left) -> Vec<u8> {
    let tickets = left.tickets.iter().map(|t| BASE64_STANDARD.encode(t));
    let tickets: Vec<_> = tickets.collect();
    json!({ "address": left.address, "tickets": tickets })
        .to_string()
        .into()
}

fn read(kept: &[u8]) -> Option<Left> {
    let kept: Value = serde_json::from_slice(kept).ok()?;
    let tickets = kept["tickets"].as_array()?.iter();
    Some(Left {
        address: kept["address"].as_str().and_then(|a| a.parse().ok()),
        tickets: tickets
            .filter_map(|t| BASE64_STANDARD.decode(t.as_str()?).ok())
            .collect(),
    })
}

#[test]
fn what_is_left_is_kept_whole() {
    let left = Left {
        address: Some("2606:4700::1".parse().unwrap()),
        tickets: vec![vec![1, 2, 3], vec![0; 200]],
    };
    assert_eq!(read(&write(&left)), Some(left));
    assert_eq!(read(b"{}"), None);
}
