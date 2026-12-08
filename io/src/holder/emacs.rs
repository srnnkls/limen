//! The line-delimited JSON spoken with Emacs, parsed into the holder's values at this edge.

use std::collections::HashMap;
use std::time::Duration;

use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::delivery::model::{Context, Settings};
use crate::hook::model::HookFrame;
use crate::journal::model::EventId;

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

/// A frame Emacs sends the holder, as it arrives.
#[derive(Debug, Deserialize, PartialEq, Eq)]
#[serde(tag = "type", rename_all = "lowercase")]
enum RawFromEmacs {
    Hello {
        #[serde(rename = "version")]
        _version: u32,
        deadline_ms: u64,
        context_events: HashMap<String, Vec<String>>,
    },
    Reply {
        id: EventId,
        response: String,
    },
}

/// A frame Emacs sends the holder.
#[derive(Debug)]
pub enum FromEmacs {
    /// Emacs's settings, sent first on every start.
    Hello(Settings),
    /// Emacs's answer to request `id`: the context it rendered, if any.
    Reply {
        /// The event the request belongs to.
        id: EventId,
        /// The context Emacs rendered.
        context: Option<Context>,
    },
}

impl FromEmacs {
    /// Parses one line from Emacs.
    ///
    /// # Errors
    ///
    /// Fails when the line is no frame Emacs sends.
    pub fn parse(line: &str) -> Result<Self, serde_json::Error> {
        Ok(match serde_json::from_str(line)? {
            RawFromEmacs::Hello {
                deadline_ms,
                context_events,
                ..
            } => Self::Hello(Settings::new(
                Duration::from_millis(deadline_ms),
                context_events,
            )),
            RawFromEmacs::Reply { id, response } => Self::Reply {
                id,
                context: decode_response(&response).as_deref().and_then(context_of),
            },
        })
    }
}

/// The hook output inside Emacs's `STATUS:BASE64` response, or none for a failure.
fn decode_response(response: &str) -> Option<String> {
    let (status, payload) = response.split_once(':')?;
    if status != "0" {
        return None;
    }
    String::from_utf8(STANDARD.decode(payload).ok()?).ok()
}

/// The context a hook output injects, if any.
fn context_of(output: &str) -> Option<Context> {
    let value: Value = serde_json::from_str(output).ok()?;
    let text = value
        .get("hookSpecificOutput")?
        .get("additionalContext")?
        .as_str()?;
    Context::new(text.to_owned())
}

/// The request Emacs's `limen-server-dispatch` takes for `frame`, Base64-encoded.
#[must_use]
pub fn dispatch_request(frame: &HookFrame) -> String {
    let encode = |text: &[u8]| STANDARD.encode(text);
    let field = |value: &Option<String>| encode(value.as_deref().unwrap_or("").as_bytes());
    let request = serde_json::json!({
        "version": 1,
        "method": "hook",
        "provider": frame.provider.name(),
        "session_base64": field(&frame.session),
        "server_base64": field(&frame.server),
        "pane_base64": field(&frame.pane),
        "payload_base64": encode(&frame.payload),
        "cwd_base64": encode(frame.cwd.as_bytes()),
    });
    encode(request.to_string().as_bytes())
}

#[cfg(test)]
mod tests {
    use super::{FromEmacs, dispatch_request};
    use crate::delivery::model::Context;
    use crate::hook::model::{HookFrame, Provider};
    use crate::journal::model::EventId;
    use base64::Engine;
    use base64::engine::general_purpose::STANDARD;

    fn reply_line(id: u64, status: &str, output: &str) -> String {
        format!(
            r#"{{"type":"reply","id":{id},"response":"{status}:{}"}}"#,
            STANDARD.encode(output)
        )
    }

    fn output(text: &str) -> String {
        serde_json::json!({
            "hookSpecificOutput": {"hookEventName": "UserPromptSubmit", "additionalContext": text}
        })
        .to_string()
    }

    fn frame() -> HookFrame {
        HookFrame {
            provider: Provider::Claude,
            session: Some("s".into()),
            server: None,
            pane: None,
            cwd: "/work".into(),
            payload: br#"{"hook_event_name":"Stop"}"#.to_vec(),
        }
    }

    #[test]
    fn reads_emacs_hello() {
        let FromEmacs::Hello(settings) = FromEmacs::parse(
            r#"{"type":"hello","version":1,"deadline_ms":50,"context_events":{"claude":["PostToolUse"]}}"#,
        )
        .unwrap() else {
            panic!("not a hello")
        };
        assert_eq!(settings.deadline.as_millis(), 50);
        assert!(settings.carries_context(Provider::Claude, "PostToolUse"));
    }

    #[test]
    fn takes_context_only_from_successful_replies() {
        let FromEmacs::Reply { id, context } =
            FromEmacs::parse(&reply_line(3, "0", &output("ctx"))).unwrap()
        else {
            panic!("not a reply")
        };
        assert_eq!(id, EventId(3));
        assert_eq!(context, Context::new("ctx".into()));
        for line in [
            reply_line(4, "5", &output("ctx")),
            reply_line(5, "0", ""),
            r#"{"type":"reply","id":6,"response":"garbage"}"#.to_owned(),
        ] {
            let FromEmacs::Reply { context, .. } = FromEmacs::parse(&line).unwrap() else {
                panic!("not a reply")
            };
            assert_eq!(context, None);
        }
        assert!(FromEmacs::parse(r#"{"type":"bye"}"#).is_err());
    }

    #[test]
    fn builds_the_request_emacs_dispatches() {
        let request = STANDARD.decode(dispatch_request(&frame())).unwrap();
        let request: serde_json::Value = serde_json::from_slice(&request).unwrap();
        assert_eq!(request["method"], "hook");
        assert_eq!(request["provider"], "claude");
        assert_eq!(request["session_base64"], STANDARD.encode("s"));
        assert_eq!(request["cwd_base64"], STANDARD.encode("/work"));
    }
}
