//! Runs one wake for test/services/rust_wake_test.dart, which plays the phone
//! and the server: a line of JSON out for each thing asked, one back for its
//! answer. The first line in is the account.

use std::io::{stdin, stdout, BufRead, Write};

use base64::{prelude::BASE64_STANDARD, Engine};
use serde_json::{json, Value};
use vartalap_core::wake::{run, to_json, Answer, End, Host};
use vartalap_store::{Store, Unread};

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

impl Host for Pipe {
    fn now(&self) -> i64 {
        self.now
    }

    fn get(&mut self, path: &str) -> Option<Answer> {
        self.fetch(json!({ "get": path }))
    }

    fn post_ops(&mut self, body: &str) -> Option<Answer> {
        self.fetch(json!({ "ops": body }))
    }

    fn show(&mut self, unread: &Unread, unexplained: bool) {
        self.ask(json!({ "show": to_json(unread), "unexplained": unexplained }));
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
    let end = match Store::open(
        path.as_ref(),
        &text("user"),
        &text("device"),
        key.try_into().unwrap(),
    ) {
        Ok(mut store) => {
            store.read_receipts = job["read_receipts"].as_bool().unwrap();
            run(
                &mut store,
                &mut host,
                &text("shown"),
                text("assets").as_ref(),
            )
        }
        Err(why) => End::App(why.to_string()),
    };
    match end {
        End::Done { media } => println!("{}", json!({ "done": media })),
        End::App(why) => println!("{}", json!({ "app": why })),
    }
}
