//! One phone's crypto on stdin and stdout, for the Dart tests that make a Rust
//! phone and a Dart phone talk (test/services/rust_crypto_test.dart). A line
//! in: a command and its arguments, bytes in hex, `-` for none. A line out:
//! `ok` and the answer, or `err` and why.

use std::collections::BTreeMap;
use std::io::{BufRead, Write};

use vartalap_crypto::*;

/// The e2ee_records table in memory, encrypted as on a phone.
#[derive(Clone)]
struct Table<'a> {
    cipher: &'a RecordCipher,
    rows: BTreeMap<(String, String), Vec<u8>>,
}

impl Records for Table<'_> {
    fn read(&self, namespace: &str, key: &str) -> Result<Option<Vec<u8>>> {
        let row = self.rows.get(&(namespace.into(), key.into()));
        row.map(|sealed| self.cipher.open(namespace, key, sealed))
            .transpose()
    }
    fn write(&mut self, namespace: &str, key: &str, value: &[u8]) -> Result<()> {
        self.rows.insert(
            (namespace.into(), key.into()),
            self.cipher.seal(namespace, key, value),
        );
        Ok(())
    }
    fn remove(&mut self, namespace: &str, key: &str) -> Result<()> {
        self.rows.remove(&(namespace.into(), key.into()));
        Ok(())
    }
}

fn hex(bytes: &[u8]) -> String {
    if bytes.is_empty() {
        return "-".into();
    }
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn bytes(hex: &str) -> Vec<u8> {
    if hex == "-" {
        return vec![];
    }
    (0..hex.len())
        .step_by(2)
        .map(|at| u8::from_str_radix(&hex[at..at + 2], 16).unwrap())
        .collect()
}

fn text(arg: &str) -> String {
    if arg == "-" {
        String::new()
    } else {
        arg.into()
    }
}

/// op channel user device peer ephemeral ttl
fn context(a: &[&str]) -> Context {
    Context {
        op_id: a[0].into(),
        channel_id: a[1].into(),
        sender_user: a[2].into(),
        sender_device: a[3].into(),
        peer: text(a[4]),
        ephemeral: a[5] == "1",
        ttl_sec: a[6].parse().unwrap(),
    }
}

fn run(table: &mut Table, me: &str, command: &str, a: &[&str]) -> Result<String> {
    match command {
        "put" => {
            table.rows.insert((a[0].into(), a[1].into()), bytes(a[2]));
            Ok(String::new())
        }
        "rows" => Ok(table
            .rows
            .iter()
            .map(|((n, k), v)| format!("{n} {k} {}", hex(v)))
            .collect::<Vec<_>>()
            .join(" ")),
        "open" => {
            let opened = open(table, me, &context(a), &bytes(a[7]))?;
            let retry_of = if opened.retry_of.is_empty() {
                "-"
            } else {
                &opened.retry_of
            };
            Ok(format!(
                "{} {retry_of} {}",
                hex(&opened.payload),
                opened.identity_changed
            ))
        }
        // publishes a key for the new encryption
        "quantum" => quantum_key(table, std::time::SystemTime::now()).map(|_| String::new()),
        "applied" => applied(table, &context(a)).map(|()| String::new()),
        "device" => Ok(session_device(table, a[0])?.unwrap_or("-".into())),
        // … payload retry_of [device registration identity signed_id signed signature one_time_id one_time]
        "seal" => {
            let bundle = a.get(9).map(|_| Bundle {
                registration_id: a[10].parse().unwrap(),
                identity: bytes(a[11]),
                signed_pre_key_id: a[12].parse().unwrap(),
                signed_pre_key: bytes(a[13]),
                signature: bytes(a[14]),
                pre_key: (a[15] != "-").then(|| (a[15].parse().unwrap(), bytes(a[16]))),
                quantum: None,
            });
            let claimed = bundle.as_ref().map(|b| (a[9], b));
            Ok(hex(&seal_dm(
                table,
                &context(a),
                &bytes(a[7]),
                &text(a[8]),
                claimed,
            )?
            .0))
        }
        "seal_group" => Ok(hex(&seal_group(
            table,
            &context(a),
            &bytes(a[7]),
            &text(a[8]),
            Version::Old,
        )?)),
        "group_key" => Ok(hex(&group_key(table, a[0], a[1], a[2], Version::Old)?)),
        _ => panic!("no command {command}"),
    }
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let cipher = RecordCipher::new(&args[1], bytes(&args[2]).try_into().unwrap());
    let mut table = Table {
        cipher: &cipher,
        rows: BTreeMap::new(),
    };
    for line in std::io::stdin().lock().lines() {
        let line = line.unwrap();
        let words: Vec<&str> = line.split(' ').collect();
        // a call that fails is rolled back, as the app does with its database
        let before = table.clone();
        let answer = match run(&mut table, &args[3], words[0], &words[1..]) {
            Ok(answer) => format!("ok {answer}"),
            Err(why) => {
                table = before;
                format!("err {why}")
            }
        };
        println!("{answer}");
        std::io::stdout().flush().unwrap();
    }
}
