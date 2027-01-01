//! A live location's rows (SYNC_PROTOCOL §21), as far as they need no app: the
//! Dart `LiveLocation.apply` for a share of someone else's.

use courier::rusqlite::{params, Connection, OptionalExtension};
use prost::Message;
use serde_json::Value;
use uuid::Uuid;

use crate::proto::{ChatPayload, ChatPayloadType as Type};
use crate::receive::Effect;
use courier::{Envelope, Result};

/// Does what [effect] asks if it takes no app. Not so: turning this phone's own
/// location on or off, who may do that, and lost messages (§28), where the one
/// who asked must remember what for.
pub fn without_app(
    db: &Connection,
    me: &str,
    env: &Envelope,
    effect: &Effect,
    now: i64,
) -> Result<bool> {
    let payload = match effect {
        Effect::LiveLocation { payload } => payload,
        Effect::AskOwn { .. } | Effect::SendBack { .. } => return Ok(false),
        _ => return Ok(true),
    };
    let Ok(chat) = ChatPayload::decode(&payload[..]) else {
        return Ok(true);
    };
    match chat.r#type() {
        Type::TypeLiveLocationUpdate | Type::TypeLiveLocationStop => {
            if env.sender_user != me {
                move_share(db, env, &chat, now)?;
            }
            Ok(true)
        }
        _ => Ok(false),
    }
}

/// Only its sharer moves or stops a share, in its own chat (§6a.3), and one
/// that ended stays so.
fn move_share(db: &Connection, env: &Envelope, chat: &ChatPayload, now: i64) -> Result<()> {
    let Ok(id) = Uuid::from_slice(&chat.message_id) else {
        return Ok(());
    };
    let body: Option<Option<String>> = db
        .prepare_cached(
            "SELECT body FROM messages
              WHERE message_id = ? AND channel_id = ? AND author_user_id = ?
                AND content_type = 'application/x-vartalap-live-location'",
        )?
        .query_row(
            params![id.to_string(), env.channel_id, env.sender_user],
            |row| row.get(0),
        )
        .optional()?;
    let Some(mut share) = body.flatten().and_then(|body| Share::parse(&body)) else {
        return Ok(());
    };
    if share.end.is_some() {
        return Ok(());
    }
    if chat.r#type() == Type::TypeLiveLocationStop {
        share.end = Some(if env.server_ms > 0 {
            env.server_ms
        } else {
            now
        });
    } else {
        let point = chat.live_location_point.unwrap_or_default();
        let at = point.at_ms as i64;
        // positions can come out of order
        if !on_earth(point.lat, point.lng) || at <= share.at.unwrap_or(0) {
            return Ok(());
        }
        let accuracy = (point.accuracy_m > 0).then_some(f64::from(point.accuracy_m));
        share.point = Some((point.lat, point.lng, accuracy));
        share.at = Some(at);
    }
    db.prepare_cached("UPDATE messages SET body = ? WHERE message_id = ?")?
        .execute([share.body(), id.to_string()])?;
    Ok(())
}

fn on_earth(lat: f64, lng: f64) -> bool {
    lat.abs() <= 90.0 && lng.abs() <= 180.0
}

/// A share as its message's body has it: the Dart `LiveShare`.
struct Share {
    until: i64,
    /// Latitude, longitude, and to how many metres.
    point: Option<(f64, f64, Option<f64>)>,
    at: Option<i64>,
    by: Option<String>,
    end: Option<i64>,
}

impl Share {
    fn parse(body: &str) -> Option<Share> {
        let json: Value = serde_json::from_str(body).ok()?;
        let whole = |name: &str| {
            json[name]
                .as_i64()
                .or(json[name].as_f64().map(|n| n as i64))
        };
        let point = match (json["lat"].as_f64(), json["lng"].as_f64()) {
            (Some(lat), Some(lng)) if on_earth(lat, lng) => Some((lat, lng, json["acc"].as_f64())),
            _ => None,
        };
        Some(Share {
            until: whole("until")?,
            point,
            at: whole("at"),
            by: json["by"].as_str().map(Into::into),
            end: whole("end"),
        })
    }

    fn body(&self) -> String {
        let mut parts = vec![format!("\"until\":{}", self.until)];
        if let Some((lat, lng, accuracy)) = self.point {
            parts.push(format!("\"lat\":{}", Value::from(lat)));
            parts.push(format!("\"lng\":{}", Value::from(lng)));
            if let Some(metres) = accuracy {
                parts.push(format!("\"acc\":{}", metres.round() as i64));
            }
        }
        if let Some(at) = self.at {
            parts.push(format!("\"at\":{at}"));
        }
        if let Some(by) = &self.by {
            parts.push(format!("\"by\":{}", Value::from(&by[..])));
        }
        if let Some(end) = self.end {
            parts.push(format!("\"end\":{end}"));
        }
        format!("{{{}}}", parts.join(","))
    }
}
