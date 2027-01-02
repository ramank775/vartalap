//! What the phone has the core do with no app on screen, as JSON in and out.

use courier::wake::{self, End, Host};
use serde_json::{json, Value};

use crate::online::{self, Online};
use crate::{act, Act, Shown, Store, Vartalap};

/// [account]: `db`, `user`, `device`, `readReceipts`, `shown`, `assets`, and the
/// `job`:
/// - `wake`: a push came ([`wake::run`]);
/// - `check`: the same, now and then, in case a push did not;
/// - `send`: what is still to be sent;
/// - `fetch`: the app is being opened, and will ask for this ([`online::first`]);
/// - `act`: a button of `channel`'s notification, Mark as read or its `reply`.
///
/// With a `url` and the `headers` of a request to it, the core asks the server
/// itself ([`Online`]), and [host] only where that fails.
///
/// The answer: `done`, with the photos and videos that came, and `later`, why
/// something is still to be sent, if so; or `app`, why the app has to do it.
pub fn run(account: &Value, key: &[u8], host: &mut impl Host<Shown>) -> Value {
    let mut store = match open(account, key) {
        Ok(store) => store,
        Err(why) => return json!({ "app": why }),
    };
    let store = &mut store;
    let end = match Online::new(account, store, host) {
        Some(mut online) => {
            let end = work(account, store, &mut online);
            // the app goes on from there at once
            online.over(store, account["job"] != "fetch");
            end
        }
        None => work(account, store, host),
    };
    match end {
        End::Done => json!({ "done": store.app.media }),
        End::Later(why) => json!({ "later": why, "done": store.app.media }),
        End::App(why) => json!({ "app": why }),
    }
}

fn work(account: &Value, store: &mut Store, host: &mut impl Host<Shown>) -> End {
    match account["job"].as_str() {
        Some("send") => match wake::send(store, host) {
            Ok(None) => End::Done,
            Ok(Some(why)) => End::Later(why),
            Err(why) => End::App(why.0),
        },
        Some("fetch") => {
            online::first(account, store, host);
            End::Done
        }
        Some("act") => {
            let what = account["reply"].as_str().map_or(Act::Read, Act::Reply);
            act(store, host, account["channel"].as_str().unwrap_or(""), what)
        }
        _ => wake::run(store, host),
    }
}

/// [account]'s database, with what this phone is set to.
pub(crate) fn open(account: &Value, key: &[u8]) -> Result<Store, String> {
    let text = |name: &str| account[name].as_str().ok_or(format!("no {name}"));
    let key = key.try_into().map_err(|_| "not a key")?;
    let app = Vartalap {
        read_receipts: account["readReceipts"] != false,
        pushed: account["job"] == "wake",
        shown: account["shown"].as_str().unwrap_or("{}").into(),
        assets: account["assets"].as_str().unwrap_or_default().into(),
        ..Default::default()
    };
    let (db, user, device) = (text("db")?, text("user")?, text("device")?);
    Store::open(db.as_ref(), user, device, key, app).map_err(|why| why.to_string())
}
