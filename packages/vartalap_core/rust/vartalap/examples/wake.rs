//! Runs one wake, or a notification's button, for test/services/rust_wake_test.dart
//! and rust_act_test.dart, which play the phone and the server: a line of JSON out for each thing asked, one back for its
//! answer. The first line in is the account.

use std::io::{stdin, stdout, BufRead, Write};

use base64::{prelude::BASE64_STANDARD, Engine};
use courier::wake::{run, Answer, End, Host};
use serde_json::{json, Value};
use vartalap_core::{act, Act, Shown, Store, Vartalap};

struct Pipe {
    now: i64,
}

impl Pipe {
    fn ask(&mut self, what: Value) -> Value {
        println!("{what}");
        stdout().flush().unwrap();
        let mut line = String::new();
        stdin().lock().read_line(&mut line).unwrap();
        let answer: Value = serde_json::from_str(&line).unwrap();
        self.now = answer["now"].as_i64().unwrap();
        answer
    }

    fn fetch(&mut self, what: Value) -> Option<Answer> {
        let answer = self.ask(what);
        Some(Answer {
            status: answer["status"].as_u64()? as u16,
            body: BASE64_STANDARD
                .decode(answer["body"].as_str().unwrap())
                .unwrap(),
        })
    }
}

impl Host<Shown> for Pipe {
    fn now(&self) -> i64 {
        self.now
    }

    fn get(&mut self, path: &str) -> Option<Answer> {
        self.fetch(json!({ "get": path }))
    }

    fn post_ops(&mut self, body: &str) -> Option<Answer> {
        self.fetch(json!({ "ops": body }))
    }

    fn show(&mut self, shown: &Shown) {
        self.ask(json!({ "show": shown.to_json() }));
    }

    fn log(&mut self, line: &str) {
        self.ask(json!({ "log": line }));
    }

    fn wait(&mut self, ms: i64) {
        self.ask(json!({ "wait": ms }));
    }
}

fn main() {
    let mut line = String::new();
    stdin().lock().read_line(&mut line).unwrap();
    let job: Value = serde_json::from_str(&line).unwrap();
    let text = |name: &str| job[name].as_str().unwrap().to_string();
    let key = BASE64_STANDARD.decode(text("key")).unwrap();
    let mut host = Pipe {
        now: job["now"].as_i64().unwrap(),
    };
    let path = text("db");
    let app = Vartalap {
        read_receipts: job["read_receipts"].as_bool().unwrap(),
        shown: text("shown"),
        assets: text("assets").into(),
        ..Default::default()
    };
    let key = key.try_into().unwrap();
    let end = match Store::open(path.as_ref(), &text("user"), &text("device"), key, app) {
        Ok(mut store) => {
            let end = match job["channel"].as_str() {
                Some(channel) => {
                    let what = job["reply"].as_str().map_or(Act::Read, Act::Reply);
                    act(&mut store, &mut host, channel, what)
                }
                None => run(&mut store, &mut host),
            };
            match end {
                End::Done => json!({ "done": store.app.media }),
                End::Later(why) => json!({ "later": why }),
                End::App(why) => json!({ "app": why }),
            }
        }
        Err(why) => json!({ "app": why.to_string() }),
    };
    println!("{end}");
}
