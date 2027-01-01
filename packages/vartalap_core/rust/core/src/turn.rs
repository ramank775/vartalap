//! Sending for an app that is running. It has the connection to the server, and
//! this has the queue: nothing here waits, and what the server has to say comes
//! with the next [`Store::turn`].

use base64::{prelude::BASE64_STANDARD, Engine};
use serde_json::{json, Value};

use crate::crypto::Bundle;
use crate::outbox::{Asked, Batch};
use crate::{wire, App, Result, Store};

/// A request to our server's API: a GET, or a POST of its JSON [body].
#[derive(Clone, Debug, PartialEq)]
pub struct Question {
    pub path: String,
    pub body: Option<String>,
}

pub struct Answer {
    pub status: u16,
    pub body: Vec<u8>,
}

/// What the app has to say.
#[derive(Default)]
pub struct Given {
    /// What the server said to ops (§8).
    pub acks: Vec<wire::Ack>,
    /// And to [`Turn::questions`]. None: no answer came.
    pub answers: Vec<(Question, Option<Answer>)>,
    /// It is connected, and the server takes us for signed in.
    pub online: bool,
}

/// What the app has to do.
#[derive(Debug, Default)]
pub struct Turn {
    /// Goes out now. Then there may be more: it takes another turn.
    pub batch: Option<Batch>,
    pub questions: Vec<Question>,
    /// The server wants us to sign in again. Until then it is not online.
    pub signed_out: bool,
    /// When to take a turn for an op that has to wait, if nothing comes up
    /// before.
    pub next: Option<i64>,
    /// The database is another than before.
    pub changed: bool,
    pub log: Vec<String>,
}

impl<A: App> Store<A> {
    /// Takes in what the server said, and has what goes out next.
    pub fn turn(&mut self, given: Given, now: i64) -> Result<Turn> {
        let before = self.db.total_changes();
        let mut turn = Turn::default();
        if given.online {
            self.for_app.clear();
        } else {
            self.sending.cut_off();
        }
        let refused = self.for_app.len();
        self.settle(&given.acks, now)?;
        turn.signed_out = self.for_app.len() > refused;
        for (question, answer) in given.answers {
            match self.keys_answered(&question, answer, now)? {
                Said::Ask(next) => turn.questions.push(next),
                Said::Known => {}
                Said::SignedOut(_) => turn.signed_out = true,
            }
        }
        if given.online && !turn.signed_out {
            turn.batch = self.next_batch(now)?;
        } else {
            self.keep_notes(now)?;
        }
        for user in self.wanted() {
            if self.asking.insert(user.clone()) {
                turn.questions.push(ask_keys(&user));
            }
        }
        // ponytail: while anyone's keys are still to come, one whose keys were
        // not to be had is not asked for again, and its ops lose some tries
        if turn.batch.is_none() && self.asking.is_empty() {
            self.sending.rest();
        }
        turn.next = self.next_due(now)?;
        turn.changed = self.db.total_changes() != before;
        turn.log = self.take_log();
        Ok(turn)
    }

    /// The server's answer to a question for someone's keys (AUTH_CONTRACT §17):
    /// first which phone they have, then a key of it for us alone.
    pub(crate) fn keys_answered(
        &mut self,
        question: &Question,
        answer: Option<Answer>,
        now: i64,
    ) -> Result<Said> {
        let path = &question.path;
        let user = path.strip_prefix(KEYS).unwrap_or_default();
        let user = user.strip_suffix(CLAIM).unwrap_or(user);
        let json = match answer {
            Some(Answer { status: 200, body }) => serde_json::from_slice::<Value>(&body).ok(),
            Some(Answer {
                status: status @ (401 | 426),
                ..
            }) => {
                self.asking.remove(user);
                self.no_keys(user, Asked::NoAnswer);
                return Ok(Said::SignedOut(status));
            }
            _ => None,
        };
        let why = match (&question.body, json) {
            (_, None) => Asked::NoAnswer,
            (None, Some(theirs)) => {
                // ponytail: one phone per account, so its first device is the one
                match theirs["devices"].as_array().and_then(|all| all.first()) {
                    Some(device) => {
                        let which = json!({
                            "deviceId": device["deviceId"],
                            "generation": device["generation"],
                        });
                        return Ok(Said::Ask(Question {
                            path: format!("{path}{CLAIM}"),
                            body: Some(which.to_string()),
                        }));
                    }
                    None => Asked::HasNone,
                }
            }
            (Some(which), Some(claim)) => {
                let which: Value = serde_json::from_str(which).unwrap_or_default();
                match (claim["deviceId"].as_str(), bundle(&claim)) {
                    (Some(device), Some(keys)) if which["deviceId"] == device => {
                        self.asking.remove(user);
                        self.start_session(user, device, &keys, now)?;
                        return Ok(Said::Known);
                    }
                    _ => Asked::NoAnswer,
                }
            }
        };
        self.asking.remove(user);
        self.no_keys(user, why);
        Ok(Said::Known)
    }
}

/// What came of asking for someone's keys.
pub(crate) enum Said {
    /// More to ask.
    Ask(Question),
    /// There is a session with them, or why not.
    Known,
    /// We have to sign in again, or update the app.
    SignedOut(u16),
}

const KEYS: &str = "/v3.0/keys/";
const CLAIM: &str = "/claim";

/// The first question for [user]'s keys.
pub(crate) fn ask_keys(user: &str) -> Question {
    Question {
        path: format!("{KEYS}{user}"),
        body: None,
    }
}

fn bundle(claim: &Value) -> Option<Bundle> {
    let key = |of: &Value, name: &str| BASE64_STANDARD.decode(of[name].as_str()?).ok();
    let id = |of: &Value, name: &str| of[name].as_u64()?.try_into().ok();
    let (signed, one_time) = (&claim["signedPreKey"], &claim["preKey"]);
    Some(Bundle {
        registration_id: id(claim, "registrationId")?,
        identity: key(claim, "identityKey")?,
        signed_pre_key_id: id(signed, "id")?,
        signed_pre_key: key(signed, "publicKey")?,
        signature: key(signed, "signature")?,
        pre_key: match one_time {
            Value::Null => None,
            one => Some((id(one, "id")?, key(one, "publicKey")?)),
        },
        quantum: None,
    })
}
