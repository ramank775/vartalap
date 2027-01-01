//! What a phone shows for its unread messages: the Dart `MessageNotifications`,
//! up to the drawing of it, which is the platform's.

use std::collections::{BTreeMap, HashMap};
use std::path::Path;

use courier::rusqlite::{Connection, OptionalExtension};
use serde_json::{json, Value};

use courier::Result;

/// One chat's notification, in place of the one it has.
#[derive(Clone, Debug, PartialEq)]
pub struct Chat {
    pub channel: String,
    pub title: String,
    pub group: bool,
    /// Oldest first.
    pub lines: Vec<Line>,
    /// Files this phone has already.
    pub photo: Option<String>,
    /// Decision 222: when the first of its timed lines goes, and this with it.
    pub until_ms: Option<i64>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Line {
    pub text: String,
    pub at_ms: i64,
    pub author: String,
    pub name: String,
    pub photo: Option<String>,
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Unread {
    /// Those to post: with lines not shown before.
    pub chats: Vec<Chat>,
    /// How many chats have something unread, shown before or not, and how many
    /// messages. Muted ones are in neither.
    pub in_chats: usize,
    pub messages: i64,
    /// The title and the text of the one for invites (decision 219).
    pub invites: Option<(String, String)>,
    /// What was shown, to be handed back the next time.
    pub shown: String,
}

const INVITES: &str = "invites";

/// What the Dart `ContactRow` says of someone.
#[derive(Default)]
struct Contact {
    username: String,
    name: String,
    saved: String,
    photo: String,
}

impl Contact {
    fn own_label(&self) -> String {
        let own = self.name.split_whitespace().collect::<Vec<_>>().join(" ");
        if !own.is_empty() && !own.starts_with('@') {
            own
        } else if !self.username.is_empty() {
            format!("@{}", self.username)
        } else {
            "Unknown".into()
        }
    }

    fn short_label(&self) -> String {
        match &self.saved[..] {
            "" => self.own_label(),
            saved => saved.into(),
        }
    }

    /// AUTH_CONTRACT §2.4: the name saved here, else theirs with the handle.
    fn label(&self) -> String {
        let label = self.short_label();
        if !self.saved.is_empty() || self.username.is_empty() || label.starts_with('@') {
            label
        } else {
            format!("{label} (@{})", self.username)
        }
    }
}

fn contacts(db: &Connection) -> Result<HashMap<String, Contact>> {
    let mut query = db.prepare_cached(
        "SELECT user_id, COALESCE(username, ''), COALESCE(display_name, ''),
                COALESCE(contact_book_name, ''), COALESCE(avatar_url, '')
           FROM contacts",
    )?;
    let rows = query.query_map([], |row| {
        let contact = Contact {
            username: row.get(1)?,
            name: row.get(2)?,
            saved: row.get(3)?,
            photo: row.get(4)?,
        };
        Ok((row.get(0)?, contact))
    })?;
    Ok(rows.collect::<courier::rusqlite::Result<_>>()?)
}

/// The photo at [url] if this phone has it: nothing here waits for a download.
fn photo(assets: &Path, url: &str) -> Option<String> {
    if url.is_empty() || url.starts_with("http") {
        return None;
    }
    let path = if url.starts_with('/') {
        url.into()
    } else {
        assets.join(url.split('#').next()?)
    };
    path.is_file().then(|| path.to_string_lossy().into_owned())
}

struct Row {
    id: String,
    author: String,
    body: String,
    content_type: String,
    attachment: bool,
    at_ms: i64,
    server_ms: i64,
    until_ms: Option<i64>,
}

const GROUP_EVENT: &str = "application/x-vartalap-group-event";

/// The unread lines from others in [channel], oldest first: its newest
/// [unread] messages, a deleted one counted but left out, with the group's
/// event lines among or right before them.
fn unread_lines(db: &Connection, me: &str, channel: &str, mut unread: i64) -> Result<Vec<Row>> {
    let mut query = db.prepare_cached(concat!(
        "SELECT message_id, author_user_id, COALESCE(body, ''), COALESCE(content_type, ''),
                attachments IS NOT NULL, COALESCE(server_timestamp_ms, client_timestamp_ms),
                COALESCE(server_timestamp_ms, 0), server_timestamp_ms + timer_sec * 1000,
                tombstoned, message_state = 'imported'
           FROM messages WHERE channel_id = ? ORDER BY ",
        newest_first!(),
        " LIMIT 50"
    ))?;
    let mut rows = query.query([channel])?;
    let mut lines = vec![];
    while let Some(row) = rows.next()? {
        let line = Row {
            id: row.get(0)?,
            author: row.get(1)?,
            body: row.get(2)?,
            content_type: row.get(3)?,
            attachment: row.get(4)?,
            at_ms: row.get(5)?,
            server_ms: row.get(6)?,
            until_ms: row.get(7)?,
        };
        let event = line.content_type == GROUP_EVENT;
        if unread == 0 && !event {
            break;
        }
        let (deleted, imported): (bool, bool) = (row.get(8)?, row.get(9)?);
        if line.author == me || imported {
            continue;
        }
        if !event {
            unread -= 1;
        }
        if !deleted {
            lines.push(line);
        }
    }
    lines.reverse();
    Ok(lines)
}

/// The chats as the app lists them, and a DM's other person. ?1: us.
macro_rules! chats {
    () => {
        "SELECT c.channel_id, c.kind, c.name, COALESCE(c.avatar_url, ''), c.unread_count,
                COALESCE(c.muted_until_ms, 0),
                (SELECT pm.user_id FROM channel_members pm
                  WHERE pm.channel_id = c.channel_id AND pm.removed_at IS NULL
                  ORDER BY pm.user_id = ?1 LIMIT 1)
           FROM channels c"
    };
}

struct Listed {
    channel: String,
    group: bool,
    name: Option<String>,
    photo: String,
    unread: i64,
    muted_until: i64,
    peer: Option<String>,
}

impl Listed {
    fn from(row: &courier::rusqlite::Row) -> courier::rusqlite::Result<Listed> {
        Ok(Listed {
            channel: row.get(0)?,
            group: row.get::<_, String>(1)? == "group",
            name: row.get(2)?,
            photo: row.get(3)?,
            unread: row.get(4)?,
            muted_until: row.get(5)?,
            peer: row.get(6)?,
        })
    }

    fn with(
        self,
        lines: &[Row],
        me: &str,
        people: &HashMap<String, Contact>,
        assets: &Path,
    ) -> Chat {
        let name = |user: &str| {
            let known = people.get(user).map(Contact::label);
            known.unwrap_or_else(|| "Unknown".into())
        };
        let peer = self.peer.as_ref().filter(|_| !self.group);
        let peer = peer.and_then(|peer| people.get(peer));
        let title = if self.group {
            self.name.unwrap_or_else(|| "Unnamed group".into())
        } else {
            let label = peer.map(Contact::label).filter(|label| label != "Unknown");
            label.or(self.name).unwrap_or_else(|| "Unknown".into())
        };
        let url = match peer {
            _ if self.group => self.photo,
            peer => peer.map(|p| p.photo.clone()).unwrap_or_default(),
        };
        let chat_photo = photo(assets, &url);
        let line = |row: &Row| Line {
            text: text(row, me, &name),
            at_ms: row.at_ms,
            author: row.author.clone(),
            name: if self.group {
                name(&row.author)
            } else {
                title.clone()
            },
            photo: if self.group {
                people
                    .get(&row.author)
                    .and_then(|person| photo(assets, &person.photo))
            } else {
                chat_photo.clone()
            },
        };
        Chat {
            channel: self.channel,
            group: self.group,
            lines: lines.iter().map(line).collect(),
            until_ms: lines.iter().filter_map(|line| line.until_ms).min(),
            title,
            photo: chat_photo,
        }
    }
}

/// [channel] with what is unread in it, for an answer to its notification.
pub fn chat(db: &Connection, me: &str, channel: &str, assets: &Path) -> Result<Option<Chat>> {
    let listed = db
        .prepare_cached(concat!(chats!(), " WHERE c.channel_id = ?2"))?
        .query_row([me, channel], Listed::from)
        .optional()?;
    let Some(listed) = listed else {
        return Ok(None);
    };
    let lines = unread_lines(db, me, channel, listed.unread)?;
    Ok(Some(listed.with(&lines, me, &contacts(db)?, assets)))
}

/// What to show for what is unread. [shown]: [`Unread::shown`] of the last
/// time, here or in the app; [assets]: where the app keeps its files.
pub fn unread(db: &Connection, me: &str, shown: &str, assets: &Path, now: i64) -> Result<Unread> {
    let before: BTreeMap<String, String> = serde_json::from_str(shown).unwrap_or_default();
    let is_new = |key: &str, mark: &String| before.get(key).is_none_or(|old| old < mark);
    let people = contacts(db)?;
    let mut unread = Unread::default();
    let mut marks = BTreeMap::new();
    let mut query = db.prepare_cached(concat!(
        chats!(),
        " WHERE c.last_message_id IS NOT NULL AND c.unread_count != 0
            AND c.tombstoned = 0 AND c.deleted_locally = 0
          ORDER BY c.pinned DESC, c.last_activity_ms DESC LIMIT 100"
    ))?;
    let mut rows = query.query([me])?;
    while let Some(row) = rows.next()? {
        let chat = Listed::from(row)?;
        let lines = unread_lines(db, me, &chat.channel, chat.unread)?;
        let Some(newest) = lines.iter().rfind(|l| l.content_type != GROUP_EVENT) else {
            continue;
        };
        // sorts as the chat does
        let mark = format!("{:015} {}", newest.server_ms, newest.id);
        let new = is_new(&chat.channel, &mark);
        marks.insert(chat.channel.clone(), mark);
        // a muted chat's lines count as shown: unmuting never alerts for them
        if chat.muted_until > now {
            continue;
        }
        unread.in_chats += 1;
        unread.messages += chat.unread;
        if new {
            unread.chats.push(chat.with(&lines, me, &people, assets));
        }
    }
    if let Some((text, mark)) = invites(db, me, &people)? {
        if is_new(INVITES, &mark) {
            unread.invites = Some(text);
        }
        marks.insert(INVITES.into(), mark);
    }
    unread.shown = serde_json::to_string(&marks).expect("texts");
    Ok(unread)
}

/// The invites to us, and the newest one's time.
fn invites(
    db: &Connection,
    me: &str,
    people: &HashMap<String, Contact>,
) -> Result<Option<((String, String), String)>> {
    let newest = db
        .prepare_cached(
            "SELECT channel_id, from_user, name, created_at, COUNT(*) OVER ()
                   FROM invites WHERE to_user = ? ORDER BY created_at DESC, rowid DESC LIMIT 1",
        )?
        .query_row([me], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, Option<String>>(2)?,
                row.get::<_, i64>(3)?,
                row.get::<_, i64>(4)?,
            ))
        })
        .optional()?;
    let Some((channel, from, group_name, at, count)) = newest else {
        return Ok(None);
    };
    let from = people.get(&from).map(Contact::label);
    let from = from.unwrap_or_else(|| "Someone".into());
    let text = if count > 1 {
        let waiting = format!("{count} invites are waiting for your answer");
        ("Invites".into(), waiting)
    } else if courier::is_dm(&channel) {
        (from, "Wants to chat with you".into())
    } else {
        let group = group_name.unwrap_or_else(|| "Group invite".into());
        (group, format!("{from} invited you to this group"))
    };
    Ok(Some((text, format!("{at:015}"))))
}

/// A line's words: the Dart `messagePreview` and `groupEventText`.
fn text(row: &Row, me: &str, name: &impl Fn(&str) -> String) -> String {
    let body = &row.body;
    if row.content_type == GROUP_EVENT {
        // one of a newer version's shows as it is, as in the app
        return event_text(row, me, name).unwrap_or_else(|| body.clone());
    }
    if row.attachment {
        let kind = row.content_type.split('/').next();
        let (glyph, kind) = match kind {
            _ if row.content_type == "audio/x-vartalap-voice" => ("🎤", "Voice message"),
            Some("image") => ("📷", "Photo"),
            Some("video") => ("🎥", "Video"),
            Some("audio") => ("🎵", "Audio"),
            _ => ("📄", "Document"),
        };
        return format!("{glyph} {}", if body.is_empty() { kind } else { body });
    }
    match &row.content_type[..] {
        "text/vcard" => format!("👤 {}", contact_name(body)),
        "text/x-geo" => "📍 Location".into(),
        "application/x-vartalap-live-location" => "📍 Live location".into(),
        "application/x-vartalap-location-request" => "📍 Asked for location".into(),
        "application/x-vartalap-live-location-request" => "📍 Asked for live location".into(),
        "application/x-vartalap-album" => format!("🖼️ Album: {}", album_title(body)),
        "text/calendar" => format!("📅 {}", event_title(body)),
        "application/x-vartalap-undecrypted" => "Waiting for this message".into(),
        "application/x-vartalap-secure" if body.is_empty() => "🔒 Secure message".into(),
        "application/x-vartalap-secure" => format!("🔒 {body}"),
        _ => body.clone(),
    }
}

fn event_text(row: &Row, me: &str, name: &impl Fn(&str) -> String) -> Option<String> {
    let event: Value = serde_json::from_str(&row.body).ok()?;
    let who = |user: &str, first: bool| match (user == me, first) {
        (true, true) => "You".into(),
        (true, false) => "you".into(),
        _ => name(user),
    };
    let users: Vec<&str> = match &event["u"] {
        Value::Null => vec![],
        users => users
            .as_array()?
            .iter()
            .map(Value::as_str)
            .collect::<Option<_>>()?,
    };
    let what = event["t"].as_str().unwrap_or_default();
    let actor = who(&row.author, true);
    let names: Vec<_> = users.iter().map(|user| who(user, false)).collect();
    let list = match &names[..] {
        [] => String::new(),
        [one] => one.clone(),
        [most @ .., last] => format!("{} and {last}", most.join(", ")),
    };
    let first = who(users.first().unwrap_or(&&row.author[..]), true);
    Some(match event["k"].as_str()? {
        "created" => format!("{actor} created group \"{what}\""),
        "added" if users == [&row.author[..]] => format!("{actor} joined"),
        "added" => format!("{actor} added {list}"),
        "removed" => format!("{actor} removed {list}"),
        "left" => format!("{first} left"),
        "renamed" => format!("{actor} changed the group name to \"{what}\""),
        "photo" if what.is_empty() => format!("{actor} deleted this group's icon"),
        "photo" => format!("{actor} changed this group's icon"),
        "securityCode" => format!("{first}'s security code changed"),
        "invited" => format!("{actor} invited {list}"),
        "accepted" if row.author == me => "You accepted the invite. You can chat now.".into(),
        "accepted" => format!("{actor} accepted your invite. You can chat now."),
        _ => return None,
    })
}

/// The value of [property] in a vCard or an iCalendar, its first; both fold
/// long lines and escape alike.
fn property(card: &str, property: &str) -> Option<String> {
    let card = card.replace("\r\n", "\n");
    let card = card.replace("\n ", "").replace("\n\t", "");
    let value = card.lines().find_map(|line| {
        let (name, value) = line.split_once(':')?;
        let name = name.split(';').next()?.rsplit('.').next()?;
        name.eq_ignore_ascii_case(property)
            .then(|| value.to_string())
    })?;
    let mut text = String::new();
    let mut chars = value.chars();
    while let Some(c) = chars.next() {
        match c {
            '\\' => match chars.next() {
                Some('n' | 'N') => text.push('\n'),
                Some(c @ ('\\' | ';' | ',')) => text.push(c),
                Some(c) => text.extend(['\\', c]),
                None => text.push('\\'),
            },
            c => text.push(c),
        }
    }
    Some(text)
}

fn contact_name(vcard: &str) -> String {
    match property(vcard, "FN").unwrap_or_default() {
        name if name.trim().is_empty() => "Contact".into(),
        name => name,
    }
}

fn event_title(ics: &str) -> String {
    let event = ics.split_once("BEGIN:VEVENT").map(|(_, event)| event);
    let event = event.and_then(|event| event.split("END:VEVENT").next());
    // 20270101, 20270101T093000 or 20270101T093000Z
    let is_time = |text: String| {
        let (day, time) = text
            .trim()
            .split_once('T')
            .unwrap_or((text.trim(), "000000"));
        let time = time.strip_suffix('Z').unwrap_or(time);
        let digits =
            |part: &str, many| part.len() == many && part.bytes().all(|b| b.is_ascii_digit());
        digits(day, 8) && digits(time, 6)
    };
    let title = event.and_then(|event| {
        property(event, "DTSTART").filter(|at| is_time(at.clone()))?;
        Some(property(event, "SUMMARY").unwrap_or_default())
    });
    title.unwrap_or_else(|| "Event".into())
}

fn album_title(body: &str) -> String {
    let album: Value = serde_json::from_str(body).unwrap_or_default();
    match (&album["albumId"], &album["channelId"], &album["title"]) {
        (Value::String(_), Value::String(_), Value::String(title)) => title.clone(),
        _ => String::new(),
    }
}

/// For the platform to draw.
pub fn chat_json(chat: &Chat) -> Value {
    let line = |line: &Line| json!([line.text, line.at_ms, line.author, line.name, line.photo]);
    json!({
        "channel": chat.channel, "title": chat.title, "group": chat.group,
        "photo": chat.photo, "until": chat.until_ms,
        "lines": chat.lines.iter().map(line).collect::<Vec<_>>(),
    })
}

pub fn to_json(unread: &Unread) -> Value {
    let chats = unread.chats.iter().map(chat_json);
    json!({
        "chats": chats.collect::<Vec<_>>(), "in_chats": unread.in_chats,
        "messages": unread.messages, "invites": unread.invites, "shown": unread.shown,
    })
}
