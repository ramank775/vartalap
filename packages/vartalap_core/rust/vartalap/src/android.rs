//! What Kotlin calls: `com.one9x.vartalap.Core`.

use jni::objects::{JByteArray, JClass, JObject, JString};
use jni::{errors, jni_sig, jni_str, Env, EnvUnowned, JValue};
use serde_json::{json, Value};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use courier::wake::{self, Answer, End, Host};

use crate::{act, Act, Shown, Store, Vartalap};

/// `Core.wake(account, key, host)`: a push wake ([`wake::run`]). [account] is
/// JSON: `db`, `user`, `device`, `readReceipts`, `shown`, `assets`. Its answer
/// too: `done`, the photos and videos that came, or `app`, why the app has to go
/// on. A panic here is a RuntimeException there.
#[no_mangle]
pub extern "system" fn Java_com_one9x_vartalap_Core_wake<'a>(
    mut env: EnvUnowned<'a>,
    _class: JClass<'a>,
    account: JString<'a>,
    key: JByteArray<'a>,
    host: JObject<'a>,
) -> JString<'a> {
    env.with_env(|env| -> errors::Result<_> {
        let account = account.to_string();
        let key = env.convert_byte_array(&key)?;
        let end = match open(&account, &key) {
            Ok(mut store) => {
                let end = wake::run(&mut store, &mut Phone { env, host: &host });
                ended(end, json!(store.app.media))
            }
            Err(why) => json!({ "app": why }),
        };
        JString::from_str(env, end.to_string())
    })
    .resolve::<errors::ThrowRuntimeExAndDefault>()
}

/// `Core.act(account, key, host, channel, reply)`: a button of a chat's
/// notification ([`act`]); no [reply]: it was read. Its answer: `done`, `later`,
/// why something is still to be sent, or `app`, why nothing was done.
#[no_mangle]
pub extern "system" fn Java_com_one9x_vartalap_Core_act<'a>(
    mut env: EnvUnowned<'a>,
    _class: JClass<'a>,
    account: JString<'a>,
    key: JByteArray<'a>,
    host: JObject<'a>,
    channel: JString<'a>,
    reply: JString<'a>,
) -> JString<'a> {
    env.with_env(|env| -> errors::Result<_> {
        let account = account.to_string();
        let key = env.convert_byte_array(&key)?;
        let channel = channel.to_string();
        let reply = (!reply.is_null()).then(|| reply.to_string());
        let end = match open(&account, &key) {
            Ok(mut store) => {
                let what = reply.as_deref().map_or(Act::Read, Act::Reply);
                let mut host = Phone { env, host: &host };
                ended(act(&mut store, &mut host, &channel, what), json!(true))
            }
            Err(why) => json!({ "app": why }),
        };
        JString::from_str(env, end.to_string())
    })
    .resolve::<errors::ThrowRuntimeExAndDefault>()
}

fn ended(end: End, done: Value) -> Value {
    match end {
        End::Done => json!({ "done": done }),
        End::Later(why) => json!({ "later": why }),
        End::App(why) => json!({ "app": why }),
    }
}

fn open(account: &str, key: &[u8]) -> Result<Store, String> {
    let account: Value = serde_json::from_str(account).map_err(|why| why.to_string())?;
    let text = |name: &str| account[name].as_str().ok_or(format!("no {name}"));
    let key = key.try_into().map_err(|_| "not a key")?;
    let app = Vartalap {
        read_receipts: account["readReceipts"] != false,
        shown: text("shown")?.into(),
        assets: text("assets")?.into(),
        ..Default::default()
    };
    let store = Store::open(
        text("db")?.as_ref(),
        text("user")?,
        text("device")?,
        key,
        app,
    );
    store.map_err(|why| why.to_string())
}

/// Kotlin's `Core.Host`.
struct Phone<'e, 'a> {
    env: &'e mut Env<'a>,
    host: &'e JObject<'a>,
}

impl Phone<'_, '_> {
    /// None too for an exception over there: it is the phone's fault, and the
    /// app can try again.
    fn call<T>(&mut self, what: impl FnOnce(&mut Env, &JObject) -> errors::Result<T>) -> Option<T> {
        let host = self.host;
        // its references go when it is over: a wake makes many
        let done = self
            .env
            .with_local_frame(16, |env| -> errors::Result<_> { what(env, host) });
        if done.is_err() {
            self.env.exception_clear();
        }
        done.ok()
    }

    /// The status in two bytes, then the body; null for no answer.
    fn fetch(
        &mut self,
        answer: impl FnOnce(&mut Env, &JObject) -> errors::Result<Vec<u8>>,
    ) -> Option<Answer> {
        let answer = self.call(answer)?;
        let (status, body) = answer.split_first_chunk()?;
        Some(Answer {
            status: u16::from_be_bytes(*status),
            body: body.to_vec(),
        })
    }
}

fn bytes(env: &mut Env, array: JObject) -> errors::Result<Vec<u8>> {
    if array.is_null() {
        return Ok(vec![]);
    }
    let array = env.cast_local::<JByteArray>(array)?;
    env.convert_byte_array(&array)
}

impl Host<Shown> for Phone<'_, '_> {
    fn now(&self) -> i64 {
        let since = SystemTime::now().duration_since(UNIX_EPOCH);
        since.unwrap_or_default().as_millis() as i64
    }

    fn get(&mut self, path: &str) -> Option<Answer> {
        self.fetch(|env, host| {
            let path = JString::from_str(env, path)?;
            let (name, sig) = (jni_str!("get"), jni_sig!("(Ljava/lang/String;)[B"));
            let answer = env.call_method(host, name, sig, &[JValue::Object(&path)])?;
            bytes(env, answer.l()?)
        })
    }

    fn post_ops(&mut self, body: &str) -> Option<Answer> {
        self.fetch(|env, host| {
            let body = JString::from_str(env, body)?;
            let (name, sig) = (jni_str!("postOps"), jni_sig!("(Ljava/lang/String;)[B"));
            let answer = env.call_method(host, name, sig, &[JValue::Object(&body)])?;
            bytes(env, answer.l()?)
        })
    }

    fn show(&mut self, shown: &Shown) {
        self.call(|env, host| {
            let shown = JString::from_str(env, shown.to_json().to_string())?;
            let (name, sig) = (jni_str!("show"), jni_sig!("(Ljava/lang/String;)V"));
            env.call_method(host, name, sig, &[JValue::Object(&shown)])?;
            Ok(())
        });
    }

    fn log(&mut self, line: &str) {
        self.call(|env, host| {
            let line = JString::from_str(env, line)?;
            let (name, sig) = (jni_str!("log"), jni_sig!("(Ljava/lang/String;)V"));
            env.call_method(host, name, sig, &[JValue::Object(&line)])?;
            Ok(())
        });
    }

    fn wait(&mut self, ms: i64) {
        std::thread::sleep(Duration::from_millis(ms.max(0) as u64));
    }
}
