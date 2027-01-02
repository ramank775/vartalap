//! The server, asked from here: the fetch goes out with the first packet
//! ([`vartalap_net`]), which neither Android's own client nor Dart's can.

use std::io::ErrorKind;
use std::path::{Path, PathBuf};
use std::sync::mpsc::{channel, Receiver};
use std::sync::{Mutex, MutexGuard, PoisonError};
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
    /// It reached nobody: no better now than the phone's own way, and as good
    /// as before for the next time.
    unused: Option<Https>,
    who: Who,
}

/// Whom the requests are to, and the headers that say whose they are.
type Who = (String, Vec<(String, String)>);

/// The connection of the last time, for the next if that is soon.
static LAST: Mutex<Option<(Who, Https)>> = Mutex::new(None);

/// The fetch for an app that is still starting: whose, what it asks, and the page
/// once it is there.
type First = (Who, String, Receiver<Vec<u8>>);
static FIRST: Mutex<Option<First>> = Mutex::new(None);

/// The one question that goes as early data: it changes nothing at the server.
const FETCH: &str = "/v3.0/sync/pending";

/// A failure after this long leaves no time for another way.
const SOON: Duration = Duration::from_secs(1);

/// For one that is under way already: longer than to ask anew.
const UNDER_WAY: Duration = Duration::from_secs(3);

/// Where [`Left`] is kept, by the server's url: among the encryption's records,
/// sealed like them.
const KEPT: &str = "https";

fn lock<T>(one: &Mutex<T>) -> MutexGuard<'_, T> {
    one.lock().unwrap_or_else(PoisonError::into_inner)
}

/// The app's first fetch, sent while the app still starts: [`fetch`] takes the
/// answer.
pub fn first(account: &Value, store: &Store, host: &mut impl Host<Shown>) -> Option<()> {
    let path = path(store.pointer().ok()?);
    let (tell, told) = channel();
    *lock(&FIRST) = Some((who(account)?, path.clone(), told));
    let answer = host.get(&path).filter(|answer| answer.status == 200)?;
    tell.send(answer.body).ok()
}

/// The running app's fetch (§10.6): [of] has the server's `url`, the `headers` of a
/// request to it, and `since`. Back comes the `page` (base64), or null: the app has
/// to ask its own way. With `again` it was asked for before the app was there, and
/// more may have come. And the `log`.
pub fn fetch(store: &Mutex<Store>, of: &Value) -> Result<Value, String> {
    let who = who(of).ok_or("no server")?;
    let path = path(of["since"].as_i64().ok_or("no since")?);
    let first = lock(&FIRST).take();
    let first = first.filter(|(whose, what, _)| *whose == who && *what == path);
    let first = first.and_then(|(_, _, page)| page.recv_timeout(UNDER_WAY).ok());
    let again = first.is_some();
    let mut app = App(vec![]);
    let page = match first {
        Some(page) => Some(page),
        None => {
            let online = Online::new(of, &mut lock(store), &mut app);
            let mut online = online.ok_or("not over https")?;
            let answer = online.get(&path);
            online.over(&mut lock(store), false);
            answer.filter(|a| a.status == 200).map(|a| a.body)
        }
    };
    let page = page.map(|page| BASE64_STANDARD.encode(page));
    Ok(json!({ "page": page, "again": again, "log": app.0 }))
}

fn path(since: i64) -> String {
    format!("{FETCH}?since={since}")
}

fn who(account: &Value) -> Option<Who> {
    let headers = account["headers"].as_object()?.iter();
    let headers = headers.filter_map(|(name, v)| Some((name.clone(), v.as_str()?.into())));
    Some((account["url"].as_str()?.into(), headers.collect()))
}

/// The app that runs: it has its own way once this says that it has none. And its
/// log.
struct App(Vec<String>);

impl Host<Shown> for App {
    fn now(&self) -> i64 {
        0
    }
    fn get(&mut self, _: &str) -> Option<Answer> {
        None
    }
    fn post(&mut self, _: &str, _: &str) -> Option<Answer> {
        None
    }
    fn show(&mut self, _: &Shown) {}
    fn log(&mut self, line: &str) {
        self.0.push(line.into());
    }
    fn wait(&mut self, _: i64) {}
}

impl<'h, H: Host<Shown>> Online<'h, H> {
    /// None without a `url`, and for one that is not https.
    pub fn new(account: &Value, store: &mut Store, phone: &'h mut H) -> Option<Self> {
        let who = who(account)?;
        let url = &who.0;
        let last = lock(&LAST).take().filter(|(before, _)| *before == who);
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
            unused: None,
            who,
        })
    }

    /// Nothing more to ask: keeps what the next time can use. [patient]: see
    /// [`Https::leave`].
    pub fn over(self, store: &mut Store, patient: bool) {
        let url = self.who.0.clone();
        // without it the next connection starts as the first did
        let Some(mut https) = self.https.or(self.unused) else {
            // it may be what was kept that does not work
            let _ = store.with_keys(|keys| Ok(keys.remove(KEPT, &url)?));
            return;
        };
        let left = write(&https.leave(patient));
        // at once: who comes next need not wait for the database
        *lock(&LAST) = Some((self.who, https));
        let _ = store.with_keys(|keys| Ok(keys.write(KEPT, &url, &left)?));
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
                let https = self.https.take();
                self.unused = https.filter(|_| why.kind() == ErrorKind::NotConnected);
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
