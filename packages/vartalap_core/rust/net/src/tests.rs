//! Against a TLS server of our own, in this process.

use std::collections::VecDeque;
use std::fs;
use std::net::TcpListener;
use std::path::PathBuf;
use std::sync::mpsc::{channel, Receiver, Sender};
use std::thread;

use boring::asn1::Asn1Time;
use boring::hash::MessageDigest;
use boring::pkey::{PKey, Private};
use boring::rsa::Rsa;
use boring::x509::extension::{BasicConstraints, SubjectAlternativeName};
use boring::x509::{X509NameBuilder, X509};

use super::*;

/// What the server saw of a question: its text, and whether it came as early data.
type Seen = (String, bool);

struct Server {
    url: String,
    roots: PathBuf,
    seen: Receiver<Seen>,
    /// To change its keys, so that it knows no ticket any more.
    forget: Sender<()>,
}

fn certificate(name: &str) -> (X509, PKey<Private>) {
    let key = PKey::from_rsa(Rsa::generate(2048).unwrap()).unwrap();
    let mut subject = X509NameBuilder::new().unwrap();
    subject.append_entry_by_text("CN", name).unwrap();
    let subject = subject.build();
    let mut made = X509::builder().unwrap();
    made.set_version(2).unwrap();
    made.set_subject_name(&subject).unwrap();
    made.set_issuer_name(&subject).unwrap();
    made.set_pubkey(&key).unwrap();
    let day = |n| Asn1Time::days_from_now(n).unwrap();
    made.set_not_before(&day(0)).unwrap();
    made.set_not_after(&day(2)).unwrap();
    let ca = BasicConstraints::new().critical().ca().build().unwrap();
    made.append_extension(&ca).unwrap();
    let names = SubjectAlternativeName::new()
        .dns(name)
        .build(&made.x509v3_context(None, None))
        .unwrap();
    made.append_extension(&names).unwrap();
    made.sign(&key, MessageDigest::sha256()).unwrap();
    (made.build(), key)
}

fn tls(certificate: &(X509, PKey<Private>)) -> SslContext {
    let mut tls = SslContext::builder(SslMethod::tls()).unwrap();
    tls.set_certificate(&certificate.0).unwrap();
    tls.set_private_key(&certificate.1).unwrap();
    tls.set_early_data_enabled(true);
    tls.set_alpn_select_callback(|_, _| Ok(b"http/1.1"));
    tls.build()
}

/// A server for [name] that gives [answers], one for each question, and closes
/// after one that says so.
fn server(test: &str, name: &str, answers: &[&str]) -> Server {
    let made = certificate(name);
    let roots = std::env::temp_dir().join(format!("net-{test}-{}.pem", std::process::id()));
    fs::write(&roots, made.0.to_pem().unwrap()).unwrap();
    let listening = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!(
        "https://localhost:{}",
        listening.local_addr().unwrap().port()
    );
    let (tell, seen) = channel();
    let (forget, forgets) = channel();
    let answers: VecDeque<String> = answers.iter().map(|a| a.to_string()).collect();
    let answers = Arc::new(Mutex::new(answers));
    thread::spawn(move || {
        let mut keys = tls(&made);
        for line in listening.incoming() {
            if forgets.try_recv().is_ok() {
                keys = tls(&made);
            }
            let (keys, tell, answers) = (keys.clone(), tell.clone(), answers.clone());
            thread::spawn(move || {
                let Ok(line) = Ssl::new(&keys).unwrap().accept(line.unwrap()) else {
                    return;
                };
                serve(line, &tell, &answers);
            });
        }
    });
    Server {
        url,
        roots,
        seen,
        forget,
    }
}

fn serve(
    mut line: SslStream<TcpStream>,
    tell: &Sender<Seen>,
    answers: &Mutex<VecDeque<String>>,
) -> Option<()> {
    loop {
        let mut question = vec![0; 8192];
        let n = line.read(&mut question).ok().filter(|n| *n > 0)?;
        let early = line.ssl().in_early_data();
        let question = String::from_utf8_lossy(&question[..n]).into_owned();
        tell.send((question, early)).ok()?;
        let answer = answers.lock().unwrap().pop_front()?;
        line.write_all(answer.as_bytes()).ok()?;
        if answer.contains("close") {
            let _ = line.shutdown();
            return None;
        }
    }
}

impl Server {
    /// As in a process of its own: all it knows is what the one before [left].
    fn phone(&self, left: Left) -> Https {
        let headers = [("Authorization".into(), "Bearer a".into())];
        Https::new(&self.url, &headers, &self.roots, left)
            .unwrap()
            .unwrap()
    }
}

const OK: &str = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nhi";

#[test]
fn the_second_process_asks_with_its_first_packet() {
    let server = server("early", "localhost", &[OK; 4]);
    let mut left = Left::default();
    for (n, want_early) in [false, true, true].into_iter().enumerate() {
        let mut phone = server.phone(left);
        let answer = phone.ask("/v3.0/sync/pending?since=5", None, true).unwrap();
        assert_eq!((answer.status, &answer.body[..]), (200, &b"hi"[..]));
        let (question, early) = server.seen.recv().unwrap();
        assert!(question.starts_with("GET /v3.0/sync/pending?since=5 HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer a\r\n\r\n"));
        assert_eq!(early, want_early, "process {n}");
        let log = phone.take_log();
        assert!(
            log[0].ends_with(if want_early { "early" } else { "in full" }),
            "{log:?}"
        );
        left = phone.leave(true);
        assert!(!left.tickets.is_empty() && left.tickets.len() <= TICKETS);
        assert!(left.address.is_some_and(|address| address.is_loopback()));
    }
}

#[test]
fn what_does_something_waits_for_the_greetings() {
    let server = server("post", "localhost", &[OK; 3]);
    let mut phone = server.phone(Left::default());
    phone.ask("/", None, true).unwrap();
    server.seen.recv().unwrap();
    let mut phone = server.phone(phone.leave(true));
    phone.ask("/wss/ops", Some("{\"a\":1}"), false).unwrap();
    let (question, early) = server.seen.recv().unwrap();
    assert!(
        question.ends_with("Content-Length: 7\r\n\r\n{\"a\":1}"),
        "{question}"
    );
    assert!(!early);
    // and the next on the same connection
    phone.ask("/v3.0/keys/1", None, false).unwrap();
    assert!(!server.seen.recv().unwrap().1);
    assert_eq!(phone.take_log().len(), 1, "one connection");
}

#[test]
fn a_server_that_does_not_know_the_ticket_is_asked_again() {
    let server = server("forgot", "localhost", &[OK; 4]);
    let mut phone = server.phone(Left::default());
    phone.ask("/", None, true).unwrap();
    server.seen.recv().unwrap();
    let left = phone.leave(true);
    drop(phone);
    server.forget.send(()).unwrap();
    let mut phone = server.phone(left);
    assert_eq!(phone.ask("/again", None, true).unwrap().body, b"hi");
    let (question, early) = server.seen.recv().unwrap();
    assert!(question.starts_with("GET /again ") && !early);
    assert!(server.seen.try_recv().is_err(), "it read it once");
}

#[test]
fn too_early_says_the_server_and_gets_it_once_more() {
    let late = "HTTP/1.1 425 Too Early\r\nContent-Length: 0\r\n\r\n";
    let server = server("425", "localhost", &[OK, late, OK]);
    let mut phone = server.phone(Left::default());
    phone.ask("/", None, true).unwrap();
    let mut phone = server.phone(phone.leave(true));
    assert_eq!(phone.ask("/", None, true).unwrap().status, 200);
    let early: Vec<_> = server.seen.iter().take(3).map(|seen| seen.1).collect();
    assert_eq!(early, [false, true, false]);
}

#[test]
fn a_connection_the_server_closed_is_made_anew() {
    let closes = "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nall of it";
    let server = server("closed", "localhost", &[closes, OK, OK]);
    let mut phone = server.phone(Left::default());
    assert_eq!(phone.ask("/", None, true).unwrap().body, b"all of it");
    for _ in 0..2 {
        assert_eq!(phone.ask("/", None, true).unwrap().body, b"hi");
    }
    assert_eq!(phone.take_log().len(), 2);
}

/// [line] was last used so long ago.
fn aged(phone: &mut Https, ago: Duration) {
    let (line, _) = phone.line.take().unwrap();
    phone.line = Some((line, SystemTime::now() - ago));
}

#[test]
fn a_connection_that_died_in_a_sleep_costs_little() {
    // the second question of a connection is never answered
    let server = server("slept", "localhost", &[OK, "", OK, OK]);
    let mut phone = server.phone(Left::default());
    phone.ask("/", None, true).unwrap();
    aged(&mut phone, Duration::from_secs(20));
    let began = Instant::now();
    assert_eq!(phone.ask("/", None, true).unwrap().body, b"hi");
    assert!(began.elapsed() < ANSWER_AGAIN + Duration::from_secs(1));
    // and longer ago than that it is not even tried
    aged(&mut phone, Duration::from_secs(600));
    let began = Instant::now();
    assert_eq!(phone.ask("/", None, true).unwrap().body, b"hi");
    assert!(began.elapsed() < Duration::from_secs(1));
    assert_eq!(server.seen.iter().take(4).count(), 4);
}

#[test]
fn a_server_that_moved_is_looked_up() {
    let server = server("moved", "localhost", &[OK; 2]);
    let left = Left {
        // nobody listens there
        address: Some("127.0.0.2".parse().unwrap()),
        tickets: vec![b"not a ticket".to_vec()],
    };
    let mut phone = server.phone(left);
    // the server listens on 127.0.0.1 only
    assert_eq!(phone.ask("/", None, true).unwrap().status, 200);
    assert_eq!(
        phone.leave(true).address,
        Some("127.0.0.1".parse().unwrap())
    );
}

#[test]
fn with_no_network_the_tickets_stay() {
    let server = server("offline", "localhost", &[OK; 2]);
    let mut phone = server.phone(Left::default());
    phone.ask("/", None, true).unwrap();
    let left = phone.leave(true);
    let mut gone = Https::new("https://localhost:1", &[], &server.roots, left.clone())
        .unwrap()
        .unwrap();
    let why = gone.ask("/", None, true).err().unwrap();
    assert_eq!(why.kind(), ErrorKind::NotConnected);
    assert_eq!(gone.leave(false), left);
}

#[test]
fn another_server_is_not_talked_to() {
    // one whose certificate is for another name, and one nobody vouches for
    let other = server("name", "elsewhere.example", &[OK]);
    assert!(other.phone(Left::default()).ask("/", None, true).is_err());
    let unknown = server("unknown", "localhost", &[OK]);
    let roots = &other.roots;
    let mut phone = Https::new(&unknown.url, &[], roots, Left::default())
        .unwrap()
        .unwrap();
    assert!(phone.ask("/", None, true).is_err());
    assert!(other.seen.try_recv().is_err() && unknown.seen.try_recv().is_err());
    // not ours at all: another way has to do it
    let none = Https::new("http://localhost", &[], roots, Left::default());
    assert!(none.unwrap().is_none());
}

#[test]
fn answers_of_every_form_are_read_to_their_end() {
    let read =
        |text: &str| read_answer(&mut text.as_bytes()).map(|(a, stays)| (a.status, a.body, stays));
    let chunked = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n\
                   3\r\nabc\r\n0a;x=1\r\n0123456789\r\n0\r\nMore: x\r\n\r\n";
    assert_eq!(
        read(chunked).unwrap(),
        (200, b"abc0123456789".to_vec(), true)
    );
    let hints = "HTTP/1.1 103 Early Hints\r\nLink: x\r\n\r\nHTTP/1.1 204 No Content\r\n\r\n";
    assert_eq!(read(hints).unwrap(), (204, vec![], true));
    for cut in [
        "",
        "HTTP/1.1 200 OK\r\nContent-Le",
        "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nabc",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nabc",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n",
        "SSH-2.0-x\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: -1\r\n\r\n",
    ] {
        assert!(read(cut).is_err(), "{cut}");
    }
}

#[test]
fn nothing_slips_into_the_headers() {
    let roots = std::env::temp_dir();
    let evil = [("A".to_string(), "b\r\nC: d".to_string())];
    assert!(Https::new("https://localhost", &evil, &roots, Left::default()).is_err());
    let mut phone = Https::new("https://localhost:1", &[], &roots, Left::default());
    let phone = phone.as_mut().unwrap().as_mut().unwrap();
    assert!(phone.ask("/ HTTP/1.1\r\nA: b", None, true).is_err());
}
