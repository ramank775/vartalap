//! What Dart calls in the app ([`vartalap_core::dart`]), for its tests: a line of
//! JSON in, one out. On a desktop the SQLite the Dart code brings lacks functions
//! this needs, and two of them in one process break each other's locks, so here
//! it has a process of its own. A line with a `job` is one from Kotlin, in the
//! same process as on a phone, on which nothing answers but the server itself.

use std::ffi::CStr;
use std::io::{stdin, stdout, Write};

use base64::{prelude::BASE64_STANDARD, Engine};
use courier::wake::{Answer, Host};
use serde_json::Value;
use vartalap_core::dart::{vartalap_core_ask, vartalap_core_free};
use vartalap_core::{job, Shown};

struct Nothing;

impl Host<Shown> for Nothing {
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
    fn log(&mut self, _: &str) {}
    fn wait(&mut self, _: i64) {}
}

fn main() {
    for line in stdin().lines() {
        let line = line.unwrap();
        let what: Value = serde_json::from_str(&line).unwrap();
        if what["job"].is_string() {
            let key = BASE64_STANDARD.decode(what["key"].as_str().unwrap());
            println!("{}", job::run(&what, &key.unwrap(), &mut Nothing));
            stdout().flush().unwrap();
            continue;
        }
        // SAFETY: the line outlives the call, and the answer is freed once
        unsafe {
            let said = vartalap_core_ask(line.as_ptr(), line.len());
            println!("{}", CStr::from_ptr(said).to_str().unwrap());
            vartalap_core_free(said);
        }
        stdout().flush().unwrap();
    }
}
