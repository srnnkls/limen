//! The line-delimited JSON spoken with Emacs, and the hook output built from its answers.

use std::collections::{HashMap, HashSet};
use std::time::Duration;

use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::hook::{EventName, Provider};
use crate::journal::EventId;

/// A frame the holder sends Emacs: one hook request to dispatch.
#[derive(Debug, Serialize)]
pub struct Forward<'r> {
    /// The journaled event the request belongs to.
    pub id: EventId,
    /// The request `limen-server-dispatch` takes, Base64-encoded.
    pub request: &'r str,
    /// Whether a hook waits for the reply.
    pub wait: bool,
}

/// A frame Emacs sends the holder.
#[derive(Debug, Deserialize, PartialEq, Eq)]
#[serde(tag = "type", rename_all = "lowercase")]
pub enum FromEmacs {
    /// Emacs's settings, sent first on every start.
    Hello {
        /// The protocol version Emacs speaks.
        version: u32,
        /// How long a waiting hook waits for a reply, in milliseconds.
        deadline_ms: u64,
        /// Per harness, the events whose hook output can carry context.
        context_events: HashMap<String, Vec<String>>,
    },
    /// The `STATUS:BASE64` answer `limen-server-dispatch` gave for request `id`.
    Reply {
        /// The event the request belongs to.
        id: EventId,
        /// The `STATUS:BASE64` answer.
        response: String,
    },
}

/// What Emacs told the holder in its hello.
#[derive(Clone, Debug, Default)]
pub struct Settings {
    /// How long a waiting hook waits for Emacs's reply.
    pub deadline: Duration,
    context_events: HashMap<String, HashSet<String>>,
}

impl Settings {
    /// Settings from a hello's fields.
    #[must_use]
    pub fn new(deadline_ms: u64, context_events: HashMap<String, Vec<String>>) -> Self {
        Self {
            deadline: Duration::from_millis(deadline_ms),
            context_events: context_events
                .into_iter()
                .map(|(provider, events)| (provider, events.into_iter().collect()))
                .collect(),
        }
    }

    /// Whether `provider`'s `event` hook can carry context into the agent.
    #[must_use]
    pub fn carries_context(&self, provider: Provider, event: &EventName) -> bool {
        self.context_events
            .get(provider.name())
            .is_some_and(|events| events.contains(event.as_str()))
    }
}

/// The hook output inside Emacs's `STATUS:BASE64` response, or none for a failure.
#[must_use]
pub fn decode_response(response: &str) -> Option<String> {
    let (status, payload) = response.split_once(':')?;
    if status != "0" {
        return None;
    }
    String::from_utf8(STANDARD.decode(payload).ok()?).ok()
}

/// The context text a hook output injects, if any.
#[must_use]
pub fn context_of(output: &str) -> Option<String> {
    let value: Value = serde_json::from_str(output).ok()?;
    let text = value
        .get("hookSpecificOutput")?
        .get("additionalContext")?
        .as_str()?;
    (!text.is_empty()).then(|| text.to_owned())
}

/// The output for an `event` hook: the fresh context Emacs rendered, then the held texts.
#[must_use]
pub fn compose(event: Option<&EventName>, fresh: Option<&str>, held: &[String]) -> String {
    let Some(event) = event else {
        return String::new();
    };
    if *event == EventName::StatusLine {
        return json!({ "received": true }).to_string();
    }
    let texts: Vec<String> = fresh
        .and_then(context_of)
        .into_iter()
        .chain(held.iter().cloned())
        .collect();
    if texts.is_empty() {
        return String::new();
    }
    json!({
        "hookSpecificOutput": {
            "hookEventName": event.as_str(),
            "additionalContext": texts.join("\n\n"),
        }
    })
    .to_string()
}

#[cfg(test)]
mod tests {
    use super::{FromEmacs, Settings, compose, context_of, decode_response};
    use crate::hook::{EventName, Provider};
    use base64::Engine;
    use base64::engine::general_purpose::STANDARD;

    fn output(event: &str, text: &str) -> String {
        serde_json::json!({
            "hookSpecificOutput": {"hookEventName": event, "additionalContext": text}
        })
        .to_string()
    }

    #[test]
    fn reads_emacs_frames() {
        let hello: FromEmacs = serde_json::from_str(
            r#"{"type":"hello","version":1,"deadline_ms":50,"context_events":{"claude":["PostToolUse"]}}"#,
        )
        .unwrap();
        let FromEmacs::Hello {
            deadline_ms,
            context_events,
            ..
        } = hello
        else {
            panic!("not a hello")
        };
        let settings = Settings::new(deadline_ms, context_events);
        let post = EventName::parse("PostToolUse");
        assert!(settings.carries_context(Provider::Claude, &post));
        assert!(!settings.carries_context(Provider::Claude, &EventName::parse("Stop")));
        assert!(!settings.carries_context(Provider::Codex, &post));
        let reply: FromEmacs =
            serde_json::from_str(r#"{"type":"reply","id":3,"response":"0:"}"#).unwrap();
        assert_eq!(
            reply,
            FromEmacs::Reply {
                id: 3,
                response: "0:".into()
            }
        );
    }

    #[test]
    fn decodes_only_successful_responses() {
        let text = output("UserPromptSubmit", "ctx");
        let response = format!("0:{}", STANDARD.encode(&text));
        assert_eq!(decode_response(&response), Some(text));
        assert_eq!(decode_response("5:eA=="), None);
        assert_eq!(decode_response("garbage"), None);
        assert_eq!(context_of(""), None);
    }

    #[test]
    fn joins_fresh_and_held_context_under_the_asking_event() {
        let fresh = output("UserPromptSubmit", "block");
        let prompt = EventName::UserPromptSubmit;
        let joined = compose(Some(&prompt), Some(&fresh), &["notice".into()]);
        assert_eq!(context_of(&joined).as_deref(), Some("block\n\nnotice"));
        let post = EventName::parse("PostToolUse");
        let held_only = compose(Some(&post), None, &["late block".into()]);
        let value: serde_json::Value = serde_json::from_str(&held_only).unwrap();
        assert_eq!(value["hookSpecificOutput"]["hookEventName"], "PostToolUse");
        assert_eq!(compose(Some(&EventName::parse("Stop")), None, &[]), "");
        assert_eq!(compose(None, None, &["held".into()]), "");
        assert_eq!(
            compose(Some(&EventName::StatusLine), None, &[]),
            r#"{"received":true}"#
        );
    }
}
