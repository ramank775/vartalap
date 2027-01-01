//! What Dart calls in the app ([`vartalap_core::dart`]), for its tests: a line of
//! JSON in, one out. On a desktop the SQLite the Dart code brings lacks functions
//! this needs, and two of them in one process break each other's locks, so here
//! it has a process of its own.

use std::ffi::CStr;
use std::io::{stdin, stdout, Write};

use vartalap_core::dart::{vartalap_core_ask, vartalap_core_free};

fn main() {
    for line in stdin().lines() {
        let line = line.unwrap();
        // SAFETY: the line outlives the call, and the answer is freed once
        unsafe {
            let said = vartalap_core_ask(line.as_ptr(), line.len());
            println!("{}", CStr::from_ptr(said).to_str().unwrap());
            vartalap_core_free(said);
        }
        stdout().flush().unwrap();
    }
}
