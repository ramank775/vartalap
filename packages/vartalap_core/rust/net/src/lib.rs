//! HTTPS to one server, for a phone that was just woken. Each connection leaves
//! tickets and the address behind ([`Left`]). With them the next one, in another
//! process too, asks with its first packet (TLS 1.3's early data): without, the
//! question waits for the name to be looked up and for a round trip of greetings.
//!
//! Early data can be sent again by whoever recorded it, so only a question that
//! changes nothing may go like that.

use std::fmt::Display;
use std::io::{self, BufRead, BufReader, ErrorKind, Read, Write};
use std::net::{IpAddr, SocketAddr, TcpStream, ToSocketAddrs};
use std::path::Path;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant, SystemTime};

use boring::ssl::{
    Ssl, SslContext, SslMethod, SslSession, SslSessionCacheMode, SslStream, SslVerifyMode,
    SslVersion,
};

/// What a connection leaves for the next one.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Left {
    /// Where the server was: no need to look it up.
    pub address: Option<IpAddr>,
    /// Each is used once, or someone watching could tell that two connections
    /// are the same phone's.
    pub tickets: Vec<Vec<u8>>,
}

pub struct Answer {
    pub status: u16,
    pub body: Vec<u8>,
}

pub struct Https {
    host: String,
    port: u16,
    headers: String,
    tls: SslContext,
    left: Left,
    arrived: Arc<Mutex<Vec<Vec<u8>>>>,
    /// And when it was last used, by a clock that goes on while the phone sleeps.
    line: Option<(SslStream<TcpStream>, SystemTime)>,
    /// How each connection went, for the tester log.
    log: Vec<String>,
}

const CONNECT: Duration = Duration::from_secs(4);
/// To where the server was: it answers at once, or is not there any more.
const CONNECT_AGAIN: Duration = Duration::from_secs(1);
const ANSWER: Duration = Duration::from_secs(5);
/// What fails later than this is not worth another try: a wake has 10 s in all.
const AGAIN: Duration = Duration::from_secs(3);
/// A connection that was quiet for longer is not used again.
const IDLE: Duration = Duration::from_secs(60);
/// One that was quiet for this long may be dead without a word: another network,
/// or a sleep. It gets less time to answer.
const QUIET: Duration = Duration::from_secs(5);
const ANSWER_AGAIN: Duration = Duration::from_millis(1500);
/// The server gives two each time, and one is used.
const TICKETS: usize = 4;
/// How long to wait for them, in parts: nobody waits for this but the next push.
const TICKET_WAIT: Duration = Duration::from_millis(30);
const TICKET_TRIES: usize = 10;
/// No answer of ours is larger.
const MOST: u64 = 64 << 20;

fn bad(why: impl Display) -> io::Error {
    io::Error::other(why.to_string())
}

impl Https {
    /// To the server at [url], `https://host[:port]`; None for any other. [roots]:
    /// the phone's folder of certificates it trusts, or a file of them.
    pub fn new(
        url: &str,
        headers: &[(String, String)],
        roots: &Path,
        left: Left,
    ) -> io::Result<Option<Https>> {
        let Some(name) = url.strip_prefix("https://") else {
            return Ok(None);
        };
        let (host, port) = match name.split_once(':') {
            Some((host, port)) => (host, port.parse().map_err(bad)?),
            None => (name, 443),
        };
        let arrived = Arc::new(Mutex::new(vec![]));
        let tickets = arrived.clone();
        let mut tls = SslContext::builder(SslMethod::tls())?;
        tls.set_verify(SslVerifyMode::PEER);
        if roots.is_dir() {
            tls.load_verify_locations(None, Some(roots))?;
        } else {
            tls.set_ca_file(roots)?;
        }
        tls.set_min_proto_version(Some(SslVersion::TLS1_2))?;
        tls.set_alpn_protos(b"\x08http/1.1")?;
        tls.set_early_data_enabled(true);
        tls.set_session_cache_mode(SslSessionCacheMode::CLIENT);
        tls.set_new_session_callback(move |_, ticket| {
            let mut tickets = tickets.lock().unwrap_or_else(PoisonError::into_inner);
            tickets.extend(ticket.to_der().ok());
        });
        // a line break would end the header, and start one of its maker's choice
        let plain = |text: &str| !text.contains(['\r', '\n']);
        let mut lines = String::new();
        for (name, value) in headers {
            if !plain(name) || !plain(value) {
                return Err(bad("not a header"));
            }
            lines += &format!("{name}: {value}\r\n");
        }
        Ok(Some(Https {
            host: host.into(),
            port,
            headers: lines,
            tls: tls.build(),
            left,
            arrived,
            line: None,
            log: vec![],
        }))
    }

    /// A GET, or a POST of [body], JSON. [harmless]: it does nothing the second
    /// time that it did not the first, so it need not wait for the greetings.
    /// [`ErrorKind::NotConnected`]: nobody was reached, and this is as good as new.
    pub fn ask(&mut self, path: &str, body: Option<&str>, harmless: bool) -> io::Result<Answer> {
        if path.contains(['\r', '\n', ' ']) {
            return Err(bad("not a path"));
        }
        let (host, headers) = (&self.host, &self.headers);
        let question = match body {
            None => format!("GET {path} HTTP/1.1\r\nHost: {host}\r\n{headers}\r\n"),
            Some(body) => format!(
                "POST {path} HTTP/1.1\r\nHost: {host}\r\n{headers}\
                 Content-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}",
                body.len()
            ),
        };
        let began = Instant::now();
        if let Some((line, used)) = self.line.take() {
            // none for a clock that was set back
            let quiet = used.elapsed().unwrap_or(IDLE);
            if quiet < IDLE {
                let time = if quiet < QUIET { ANSWER } else { ANSWER_AGAIN };
                line.get_ref().set_read_timeout(Some(time))?;
                match self.exchange(line, &question) {
                    // closed meanwhile: a new one
                    Err(_) if began.elapsed() < AGAIN => {}
                    done => return done,
                }
            }
        }
        for with_ticket in [true, false] {
            let line = self.dial().map_err(|why| {
                // nothing that was kept is at fault
                io::Error::new(ErrorKind::NotConnected, why)
            })?;
            let mut line = self.greet(line, with_ticket)?;
            let connected = began.elapsed();
            if !harmless {
                while line.ssl().in_early_data() {
                    line.do_handshake().map_err(bad)?;
                }
            }
            let early = line.ssl().in_early_data();
            let address = line.get_ref().peer_addr()?.ip();
            let done = self.exchange(line, &question);
            let what = match (early, &done) {
                (true, Ok(_)) => "early",
                (true, Err(_)) => "early data not taken",
                _ => "in full",
            };
            self.log.push(format!(
                "HTTPS: connected after {} ms, answered after {} ms, {what}",
                connected.as_millis(),
                began.elapsed().as_millis()
            ));
            // the server has other keys by now, or wants none of it: once more,
            // as if we had never met
            let refused = done.as_ref().map_or(true, |answer| answer.status == 425);
            if early && refused && began.elapsed() < AGAIN {
                self.left.address = None;
                continue;
            }
            // a server that fails may not be ours any more
            let fine = done.as_ref().is_ok_and(|answer| answer.status < 500);
            self.left.address = fine.then_some(address);
            return done;
        }
        Err(bad("no answer"))
    }

    fn exchange(&mut self, mut line: SslStream<TcpStream>, question: &str) -> io::Result<Answer> {
        line.write_all(question.as_bytes())?;
        let (answer, stays) = read_answer(&mut line)?;
        if stays {
            self.line = Some((line, SystemTime::now()));
        }
        Ok(answer)
    }

    fn greet(&mut self, line: TcpStream, with_ticket: bool) -> io::Result<SslStream<TcpStream>> {
        line.set_nodelay(true)?;
        line.set_read_timeout(Some(ANSWER))?;
        line.set_write_timeout(Some(ANSWER))?;
        let mut tls = Ssl::new(&self.tls)?;
        tls.set_hostname(&self.host)?;
        tls.param_mut().set_host(&self.host)?;
        if with_ticket {
            let ticket = self.left.tickets.pop();
            if let Some(ticket) = ticket.and_then(|der| SslSession::from_der(&der).ok()) {
                // SAFETY: it is from a context like this one, to the same server
                unsafe { tls.set_session(&ticket)? };
            }
        }
        tls.connect(line).map_err(bad)
    }

    fn dial(&self) -> io::Result<TcpStream> {
        if let Some(address) = self.left.address {
            let address = SocketAddr::new(address, self.port);
            if let Ok(line) = TcpStream::connect_timeout(&address, CONNECT_AGAIN) {
                return Ok(line);
            }
        }
        let mut last = bad("no such server");
        for address in (&self.host[..], self.port).to_socket_addrs()? {
            match TcpStream::connect_timeout(&address, CONNECT) {
                Ok(line) => return Ok(line),
                Err(why) => last = why,
            }
        }
        Err(last)
    }

    /// All is asked: what to keep for the next time. The connection stays open
    /// for a while in case that is soon. [patient]: waits a little for tickets;
    /// else the next answer on this connection brings them.
    pub fn leave(&mut self, patient: bool) -> Left {
        let arrived = self.arrived.clone();
        let arrived = || arrived.lock().unwrap_or_else(PoisonError::into_inner);
        // the tickets come by themselves, a round trip after the greetings; a
        // read takes them in, and only says so for an answer
        for _ in 0..if patient { TICKET_TRIES } else { 0 } {
            if !arrived().is_empty() || self.left.tickets.len() >= 2 {
                break;
            }
            let Some((mut line, used)) = self.line.take() else {
                break;
            };
            let waits = |line: &SslStream<TcpStream>, time| line.get_ref().set_read_timeout(time);
            let more = waits(&line, Some(TICKET_WAIT)).and_then(|()| line.read(&mut [0]));
            let quiet = more.is_err_and(|why| {
                matches!(why.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut)
            });
            if quiet && waits(&line, Some(ANSWER)).is_ok() {
                self.line = Some((line, used));
            }
        }
        let tickets = &mut self.left.tickets;
        tickets.append(&mut arrived());
        tickets.drain(..tickets.len().saturating_sub(TICKETS));
        self.left.clone()
    }

    pub fn take_log(&mut self) -> Vec<String> {
        std::mem::take(&mut self.log)
    }
}

/// An HTTP/1.1 answer, and whether another may follow on the same connection.
fn read_answer(line: &mut impl Read) -> io::Result<(Answer, bool)> {
    let mut from = BufReader::new(line.take(MOST));
    let text = |from: &mut BufReader<_>| -> io::Result<String> {
        let mut text = String::new();
        from.read_line(&mut text)?;
        match text.strip_suffix("\r\n") {
            Some(text) => Ok(text.into()),
            None => Err(ErrorKind::UnexpectedEof.into()),
        }
    };
    let (mut status, mut length, mut chunked, mut stays);
    loop {
        let first = text(&mut from)?;
        let code = first.strip_prefix("HTTP/1.1 ").and_then(|f| f.get(..3));
        status = code
            .and_then(|code| code.parse::<u16>().ok())
            .ok_or(bad("not HTTP/1.1"))?;
        (length, chunked, stays) = (None, false, true);
        loop {
            let line = text(&mut from)?;
            if line.is_empty() {
                break;
            }
            let (name, value) = line.split_once(':').ok_or(bad("not a header"))?;
            let value = value.trim();
            match &name.to_ascii_lowercase()[..] {
                "content-length" => length = Some(value.parse::<u64>().map_err(bad)?),
                "transfer-encoding" => chunked = value.eq_ignore_ascii_case("chunked"),
                "connection" => stays = !value.eq_ignore_ascii_case("close"),
                _ => {}
            }
        }
        // 1xx: the answer is still to come
        if status >= 200 {
            break;
        }
    }
    let mut body = vec![];
    let mut take = |from: &mut BufReader<_>, length: u64| -> io::Result<()> {
        match from.by_ref().take(length).read_to_end(&mut body)? as u64 == length {
            true => Ok(()),
            false => Err(ErrorKind::UnexpectedEof.into()),
        }
    };
    if chunked {
        loop {
            let size = text(&mut from)?;
            let size = size.split(';').next().unwrap_or_default().trim();
            let size = u64::from_str_radix(size, 16).map_err(bad)?;
            take(&mut from, size)?;
            // after the last, maybe more headers, then an empty line
            while !text(&mut from)?.is_empty() {}
            if size == 0 {
                break;
            }
        }
    } else if let Some(length) = length {
        take(&mut from, length)?;
    } else if status != 204 && status != 304 {
        from.read_to_end(&mut body)?;
        stays = false;
    }
    Ok((Answer { status, body }, stays))
}

#[cfg(test)]
mod tests;
