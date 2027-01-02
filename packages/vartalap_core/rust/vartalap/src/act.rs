//! Mark as read or Reply on a chat's notification, with no app running: the
//! Dart `MessageNotifications.act`.

use std::path::Path;

use courier::rusqlite::{params, Connection, OptionalExtension, TransactionBehavior};
use courier::wake::{self, End, Host, Why};
use courier::Result;
use prost::Message;
use serde_json::{json, Value};

use crate::notify::{self, chat_json, Chat};
use crate::proto::{ChatPayload, ChatPayloadType};
use crate::{channels, queue_receipts, sending, Shown, Store};

pub enum Act<'a> {
    Read,
    Reply(&'a str),
}

/// What becomes of the chat's notification.
pub enum Acted {
    /// It goes.
    Read { channel: String },
    /// It shows the reply for a moment, then goes.
    Replied { chat: Chat, text: String },
    /// It says why there is no reply, as the chat would.
    Refused {
        channel: String,
        title: String,
        why: String,
    },
}

/// Does [act] to [channel] and sends what comes of it. [`End::App`] if nothing
/// was done; once something is, what could not be sent is for [`End::Later`].
pub fn run(store: &mut Store, host: &mut impl Host<Shown>, channel: &str, act: Act) -> End {
    let act = match act {
        Act::Reply(text) if text.trim().is_empty() => return End::Done,
        Act::Reply(text) => Act::Reply(text.trim()),
        Act::Read => act,
    };
    let now = host.now();
    let acted = store.with(|app, db, me| {
        let acted = one(db, me, channel, &act, &app.assets, now)?;
        // a refused reply reads nothing
        if !matches!(acted, None | Some(Acted::Refused { .. })) {
            mark_read(db, channel)?;
            let (ops, marker) = queue_receipts(db, me, app.read_receipts, channel, true, now)?;
            return Ok((acted, ops, marker));
        }
        Ok((acted, vec![], 0))
    });
    let (acted, ops, marker) = match acted {
        Ok(done) => done,
        Err(why) => return End::App(why.to_string()),
    };
    let Some(acted) = acted else {
        return End::Done; // no such chat any more
    };
    host.show(&Shown::Acted(acted));
    for op in ops {
        host.log(&format!("ChatService: read receipt op={op} up to {marker}"));
    }
    // never [`End::App`] from here on: it would do it all again
    match wake::send(store, host) {
        Ok(None) => End::Done,
        Ok(Some(why)) | Err(Why(why)) => End::Later(why),
    }
}

fn one(
    db: &mut Connection,
    me: &str,
    channel: &str,
    act: &Act,
    assets: &Path,
    now: i64,
) -> Result<Option<Acted>> {
    let Act::Reply(text) = act else {
        let channel = channel.into();
        return Ok(Some(Acted::Read { channel }));
    };
    let Some(chat) = notify::chat(db, me, channel, assets)? else {
        return Ok(None);
    };
    if let Some(why) = refusal(db, me, &chat)? {
        return Ok(Some(Acted::Refused {
            channel: chat.channel,
            title: chat.title,
            why,
        }));
    }
    write(db, me, channel, text, now)?;
    let text = text.to_string();
    Ok(Some(Acted::Replied { chat, text }))
}

/// What the chat would show in place of its composer (decision 219: invite
/// only, blocks): the Dart `_replyRefusal`.
fn refusal(db: &Connection, me: &str, chat: &Chat) -> Result<Option<String>> {
    if chat.group {
        let member = channels::members(db, &chat.channel)?
            .iter()
            .any(|m| m == me);
        return Ok((!member).then(|| "Not sent. You're no longer a member of this group.".into()));
    }
    let Some(peer) = channels::dm_peer(db, me, &chat.channel)? else {
        return Ok(None); // the server decides
    };
    // '': the server's list has come, so who is not on it is not connected
    let heard = db
        .prepare_cached("SELECT 1 FROM connections WHERE user_id = ''")?
        .exists([])?;
    let (connected, blocked) = db
        .prepare_cached("SELECT connected = 1, blocked = 1 FROM connections WHERE user_id = ?")?
        .query_row([&peer], |row| Ok((row.get(0)?, row.get(1)?)))
        .optional()?
        .unwrap_or((false, false));
    // a group's invite between the two says nothing of their 1:1
    let invited = |from: &str, to: &str| -> Result<bool> {
        Ok(db
            .prepare_cached(
                "SELECT 1 FROM invites
                  WHERE from_user = ? AND to_user = ? AND instr(channel_id, '-') = 0",
            )?
            .exists([from, to])?)
    };
    let name = &chat.title;
    Ok(if blocked {
        Some(format!("Not sent. You blocked {name}."))
    } else if connected || !heard {
        None
    } else if invited(&peer, me)? {
        Some(format!(
            "Not sent. {name} wants to chat with you: open the chat to accept."
        ))
    } else if invited(me, &peer)? {
        Some(format!("Not sent. You can chat once {name} accepts."))
    } else {
        Some(format!(
            "Not sent. Vartalap is invite only: open the chat to send {name} an invite."
        ))
    })
}

/// A text of ours, stored and queued at once: the Dart `sendMessage`.
fn write(db: &mut Connection, me: &str, channel: &str, text: &str, now: i64) -> Result<()> {
    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let message = courier::new_id(me, now);
    let payload = ChatPayload {
        version: 1,
        r#type: ChatPayloadType::TypeMessageCreate.into(),
        message_id: sending::id_bytes(&message),
        body: text.into(),
        ..Default::default()
    };
    tx.prepare_cached(
        "INSERT INTO messages
           (message_id, channel_id, author_user_id, body, content_type, client_timestamp_ms,
            message_state, state_updated_at)
         VALUES (?1, ?2, ?3, ?4, 'text/plain', ?5, 'pending', ?5)",
    )?
    .execute(params![message, channel, me, text, now])?;
    let op = courier::queue(
        &tx,
        me,
        courier::Op {
            channel,
            peer: None,
            payload: payload.encode_to_vec(),
            kind: "chat_payload",
            retry_of: None,
        },
        now,
    )?;
    tx.prepare_cached("UPDATE outbound_ops SET target_message_id = ? WHERE op_id = ?")?
        .execute([&message, &op])?;
    // writing into a chat that was deleted brings it back
    tx.prepare_cached(
        "UPDATE channels SET last_activity_ms = ?, last_message_id = ?, deleted_locally = 0
          WHERE channel_id = ?",
    )?
    .execute(params![now, message, channel])?;
    Ok(tx.commit()?)
}

/// The Dart `markChannelRead`.
fn mark_read(db: &Connection, channel: &str) -> Result<()> {
    db.prepare_cached(concat!(
        "UPDATE channels
            SET unread_count = 0,
                last_read_message_id = COALESCE(
                  (SELECT message_id FROM messages WHERE channel_id = ?1 AND tombstoned = 0
                    ORDER BY ",
        newest_first!(),
        " LIMIT 1), last_read_message_id)
          WHERE channel_id = ?1"
    ))?
    .execute([channel])?;
    Ok(())
}

pub fn to_json(acted: &Acted) -> Value {
    match acted {
        Acted::Read { channel } => json!({ "read": channel }),
        Acted::Replied { chat, text } => json!({ "chat": chat_json(chat), "reply": text }),
        Acted::Refused {
            channel,
            title,
            why,
        } => json!({ "refused": channel, "title": title, "why": why }),
    }
}
