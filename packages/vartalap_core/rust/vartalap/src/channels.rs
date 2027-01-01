//! Chats, their members, the people in them and their invites: the inbound
//! writers of the Dart `ChatStore`, and the lines a group's history shows.

use courier::rusqlite::{params, Connection, OptionalExtension};
use serde_json::Value;

use crate::messages::{refresh_last, GROUP_EVENT};
use courier::Result;

/// A group as the server describes it (`GET /v3.0/channels/{id}`).
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Roster {
    pub name: Option<String>,
    pub avatar_url: Option<String>,
    /// Every member, and `owner`, `admin` or `member`.
    pub roles: Vec<(String, String)>,
    pub created_ms: i64,
}

impl Roster {
    /// The Dart `groupRosterFromJson`.
    pub fn from_json(json: &Value) -> Option<Roster> {
        let text = |name: &str| json[name].as_str().map(String::from);
        let mut roles = std::collections::BTreeMap::new();
        for member in json["members"].as_array().into_iter().flatten() {
            roles.insert(member.as_str()?.to_string(), "member".to_string());
        }
        for (member, role) in json["roles"].as_object().into_iter().flatten() {
            roles.insert(member.clone(), role.as_str()?.to_string());
        }
        Some(Roster {
            name: text("name"),
            avatar_url: text("avatar_url"),
            roles: roles.into_iter().collect(),
            created_ms: json["created_at"].as_f64().unwrap_or(0.0) as i64,
        })
    }
}

/// What the server says of a group, once it was asked.
#[derive(Clone, Debug)]
pub enum Group {
    Gone,
    Is(Roster),
}

pub fn exists(db: &Connection, channel: &str) -> Result<bool> {
    Ok(db
        .prepare_cached("SELECT 1 FROM channels WHERE channel_id = ?")?
        .exists([channel])?)
}

pub fn insert(
    db: &Connection,
    channel: &str,
    kind: &str,
    owner: &str,
    created_ms: i64,
    name: Option<&str>,
    avatar_url: Option<&str>,
) -> Result<()> {
    db.prepare_cached(
        "INSERT INTO channels
           (channel_id, kind, name, avatar_url, owner_user_id, created_at, last_activity_ms)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?6)",
    )?
    .execute(params![channel, kind, name, avatar_url, owner, created_ms])?;
    Ok(())
}

pub fn add_member(
    db: &Connection,
    channel: &str,
    user: &str,
    role: &str,
    at_ms: i64,
) -> Result<()> {
    db.prepare_cached(
        "INSERT OR IGNORE INTO channel_members (channel_id, user_id, role, joined_at)
         VALUES (?, ?, ?, ?)",
    )?
    .execute(params![channel, user, role, at_ms])?;
    Ok(())
}

/// A member added, back again, or given another role (decision 80): the server
/// says all three the same way. No [role]: a new one is a plain member, one we
/// have keeps theirs. A new `owner` takes over from the old.
pub fn put_member(
    db: &Connection,
    channel: &str,
    user: &str,
    role: &str,
    at_ms: i64,
) -> Result<()> {
    db.prepare_cached(
        "INSERT INTO channel_members (channel_id, user_id, role, joined_at)
         VALUES (?1, ?2, CASE WHEN ?3 = '' THEN 'member' ELSE ?3 END, ?4)
         ON CONFLICT (channel_id, user_id) DO UPDATE SET
           role = CASE WHEN ?3 = '' THEN role ELSE excluded.role END,
           joined_at = CASE WHEN removed_at IS NULL THEN joined_at ELSE excluded.joined_at END,
           removed_at = NULL",
    )?
    .execute(params![channel, user, role, at_ms])?;
    if role == "owner" {
        db.prepare_cached(
            "UPDATE channel_members SET role = 'member'
              WHERE channel_id = ? AND user_id != ? AND role = 'owner'",
        )?
        .execute([channel, user])?;
        db.prepare_cached("UPDATE channels SET owner_user_id = ? WHERE channel_id = ?")?
            .execute([user, channel])?;
    }
    Ok(())
}

pub fn remove_member(db: &Connection, channel: &str, user: &str, at_ms: i64) -> Result<()> {
    db.prepare_cached(
        "UPDATE channel_members SET removed_at = ? WHERE channel_id = ? AND user_id = ?",
    )?
    .execute(params![at_ms, channel, user])?;
    Ok(())
}

/// Who is in [channel] now.
pub fn members(db: &Connection, channel: &str) -> Result<Vec<String>> {
    let mut query = db.prepare_cached(
        "SELECT user_id FROM channel_members WHERE channel_id = ? AND removed_at IS NULL",
    )?;
    let users = query.query_map([channel], |row| row.get(0))?;
    Ok(users.collect::<courier::rusqlite::Result<_>>()?)
}

/// Shown in the chat list, or not: a deleted group, or one we are back in.
/// A DM's other person; none for a chat this phone does not know.
pub fn dm_peer(db: &Connection, me: &str, channel: &str) -> Result<Option<String>> {
    Ok(members(db, channel)?.into_iter().find(|user| user != me))
}

pub fn set_gone(db: &Connection, channel: &str, gone: bool) -> Result<()> {
    db.prepare_cached("UPDATE channels SET tombstoned = ? WHERE channel_id = ?")?
        .execute(params![gone, channel])?;
    Ok(())
}

/// Sets the columns of [table]'s [row] that are given. An empty text clears
/// one: that is how the server says so.
pub fn set(
    db: &Connection,
    table: &str,
    key: &str,
    row: &str,
    values: &[(&str, &Option<String>)],
) -> Result<()> {
    for (column, value) in values {
        if let Some(value) = value {
            db.prepare_cached(&format!("UPDATE {table} SET {column} = ? WHERE {key} = ?"))?
                .execute(params![some(value), row])?;
        }
    }
    Ok(())
}

pub fn some(text: &str) -> Option<&str> {
    (!text.is_empty()).then_some(text)
}

/// Sets what is given of a person, whose row may not be here yet.
pub fn put_contact(
    db: &Connection,
    user: &str,
    values: &[(&str, &Option<String>)],
    now: i64,
) -> Result<()> {
    db.prepare_cached(
        "INSERT INTO contacts (user_id, last_refreshed_ms) VALUES (?, ?)
         ON CONFLICT (user_id) DO UPDATE SET last_refreshed_ms = excluded.last_refreshed_ms",
    )?
    .execute(params![user, now])?;
    set(db, "contacts", "user_id", user, values)
}

/// Whether [user] can be shown by a name of their own.
pub fn is_known(db: &Connection, user: &str) -> Result<bool> {
    Ok(db
        .prepare_cached("SELECT 1 FROM contacts WHERE user_id = ? AND username != ''")?
        .exists([user])?)
}

/// A line in a group's history that no one sent, stored as a message so that it
/// orders and clears like one, but never unread. Each phone writes its own.
/// The body is the Dart `GroupEvent.encode`.
pub fn note(
    db: &Connection,
    id: &str,
    channel: &str,
    actor: &str,
    event: (&str, &[String], Option<&str>),
    at_ms: i64,
) -> Result<()> {
    let (kind, users, text) = event;
    let mut body = format!("{{\"k\":\"{kind}\"");
    if !users.is_empty() {
        body += &format!(",\"u\":{}", Value::from(users));
    }
    if let Some(text) = text {
        body += &format!(",\"t\":{}", Value::from(text));
    }
    body.push('}');
    let inserted = db
        .prepare_cached(
            "INSERT OR IGNORE INTO messages
               (message_id, channel_id, author_user_id, body, content_type,
                client_timestamp_ms, server_timestamp_ms, message_state, state_updated_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?6, 'sent', ?6)",
        )?
        .execute(params![id, channel, actor, body, GROUP_EVENT, at_ms])?;
    if inserted == 0 {
        return Ok(());
    }
    db.prepare_cached(
        "UPDATE channels SET last_activity_ms = MAX(last_activity_ms, ?), deleted_locally = 0
          WHERE channel_id = ?",
    )?
    .execute(params![at_ms, channel])?;
    refresh_last(db, id)
}

/// Decision 184: [user]'s phone has new keys, and every chat with them says so.
pub fn note_new_identity(db: &Connection, user: &str, now: i64) -> Result<()> {
    let mut query = db.prepare_cached(
        "SELECT c.channel_id FROM channels c JOIN channel_members cm
             ON cm.channel_id = c.channel_id AND cm.user_id = ? AND cm.removed_at IS NULL
          WHERE c.tombstoned = 0",
    )?;
    let chats = query.query_map([user], |row| row.get::<_, String>(0))?;
    for channel in chats.collect::<courier::rusqlite::Result<Vec<_>>>()? {
        // a message's id is its own in all chats, so the chat is in it
        let id = format!("sc-{user}-{channel}-{now}");
        let event = ("securityCode", &[user.to_string()][..], None);
        note(db, &id, &channel, user, event, now)?;
    }
    Ok(())
}

pub fn put_invite(
    db: &Connection,
    channel: &str,
    to: &str,
    from: &str,
    name: Option<&str>,
    at_ms: i64,
) -> Result<()> {
    db.prepare_cached(
        "INSERT OR REPLACE INTO invites (channel_id, to_user, from_user, name, created_at)
         VALUES (?, ?, ?, ?, ?)",
    )?
    .execute(params![channel, to, from, name, at_ms])?;
    Ok(())
}

/// The invite of [to] in [channel]; with none named, every one in it.
pub fn remove_invites(db: &Connection, channel: &str, to: Option<&str>) -> Result<()> {
    db.prepare_cached(
        "DELETE FROM invites WHERE channel_id = ?1 AND (?2 IS NULL OR to_user = ?2)",
    )?
    .execute(params![channel, to])?;
    Ok(())
}

pub fn connect(db: &Connection, user: &str) -> Result<()> {
    db.prepare_cached(
        "INSERT INTO connections (user_id, connected) VALUES (?, 1)
         ON CONFLICT (user_id) DO UPDATE SET connected = 1",
    )?
    .execute([user])?;
    Ok(())
}

/// Makes the group [roster] describes, or brings back one we left or were
/// removed from and the server lists us in again (an invite we accepted): its
/// members, name and photo are the server's now. One we are in is left alone.
/// Says whether anything changed.
pub fn adopt(db: &Connection, me: &str, channel: &str, roster: &Roster, now: i64) -> Result<bool> {
    let Roster {
        name,
        avatar_url,
        roles,
        created_ms,
    } = roster;
    if !exists(db, channel)? {
        let owner = roles.iter().find(|(_, role)| role == "owner");
        let owner = owner.map_or("", |(user, _)| user);
        insert(
            db,
            channel,
            "group",
            owner,
            *created_ms,
            name.as_deref(),
            avatar_url.as_deref(),
        )?;
        for (user, role) in roles {
            add_member(db, channel, user, role, *created_ms)?;
        }
        return Ok(true);
    }
    let listed = |user: &str| roles.iter().any(|(listed, _)| listed == user);
    let before = members(db, channel)?;
    if !listed(me) || before.iter().any(|user| user == me) {
        return Ok(false);
    }
    // our own leave is not sent yet: the listing is older than it
    let leaving = db
        .prepare_cached(
            "SELECT 1 FROM outbound_ops
              WHERE target_channel_id = ? AND kind = 'remove_member'
                AND rest_path LIKE '%/members/' || ?
                AND status IN ('pending', 'in_flight', 'retrying')",
        )?
        .query_row([channel, me], |_| Ok(()))
        .optional()?;
    if leaving.is_some() {
        return Ok(false);
    }
    for user in before.iter().filter(|user| !listed(user)) {
        remove_member(db, channel, user, now)?;
    }
    for (user, role) in roles {
        put_member(db, channel, user, role, now)?;
    }
    db.prepare_cached(
        "UPDATE channels SET name = ?, avatar_url = ?, tombstoned = 0 WHERE channel_id = ?",
    )?
    .execute(params![name, avatar_url, channel])?;
    Ok(true)
}
