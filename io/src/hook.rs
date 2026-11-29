//! A hook event: the frame the shim hands over, and the event it is once a session owns it.

use anax_event::{ClaudeHookSource, EventSource, HarnessEvent};
use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// The harness a hook belongs to.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Provider {
    /// Claude Code.
    Claude,
    /// Codex.
    Codex,
    /// Pi.
    Pi,
    /// Oh My Pi.
    Omp,
}

impl Provider {
    /// Parses a provider name as harness settings spell it.
    #[must_use]
    pub fn parse(name: &str) -> Option<Self> {
        match name {
            "claude" => Some(Self::Claude),
            "codex" => Some(Self::Codex),
            "pi" => Some(Self::Pi),
            "omp" => Some(Self::Omp),
            _ => None,
        }
    }

    /// The name harness settings and Emacs use.
    #[must_use]
    pub fn name(self) -> &'static str {
        match self {
            Self::Claude => "claude",
            Self::Codex => "codex",
            Self::Pi => "pi",
            Self::Omp => "omp",
        }
    }
}

/// The identity a hook's agent session is known by.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum SessionKey {
    /// A session Limen launched, named by `LIMEN_SESSION`.
    Session(String),
    /// An agent in a Herdr pane, named by its server socket and pane.
    Pane {
        /// The Herdr server's socket path.
        server: String,
        /// The pane's id on that server.
        pane: String,
    },
}

impl SessionKey {
    /// The key for a hook run with these environment values, or none outside any session.
    #[must_use]
    pub fn derive(session: Option<&str>, server: Option<&str>, pane: Option<&str>) -> Option<Self> {
        let present = |value: Option<&str>| value.filter(|v| !v.is_empty()).map(str::to_owned);
        if let Some(id) = present(session) {
            return Some(Self::Session(id));
        }
        Some(Self::Pane {
            server: present(server)?,
            pane: present(pane)?,
        })
    }

    /// The key's storage encoding, distinct for every key and free of NUL inside a part.
    #[must_use]
    pub fn to_bytes(&self) -> Vec<u8> {
        match self {
            Self::Session(id) => [b"s\0", id.as_bytes()].concat(),
            Self::Pane { server, pane } => {
                [b"h\0", server.as_bytes(), b"\0", pane.as_bytes()].concat()
            }
        }
    }
}

/// One hook invocation as it crosses the socket and the spool: the harness, the
/// environment it ran in, and its payload.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HookFrame {
    /// The harness that ran the hook.
    pub provider: Provider,
    /// `LIMEN_SESSION`, for a session Limen launched.
    pub session: Option<String>,
    /// `HERDR_SOCKET_PATH`, for an agent in a Herdr pane.
    pub server: Option<String>,
    /// `HERDR_PANE_ID`, for an agent in a Herdr pane.
    pub pane: Option<String>,
    /// The hook's working directory.
    pub cwd: String,
    /// The JSON the harness wrote to the hook's standard input.
    #[serde(with = "base64_bytes")]
    pub payload: Vec<u8>,
}

/// The hook events the transport tells apart.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum EventName {
    /// A prompt, whose hook waits for Emacs's context.
    UserPromptSubmit,
    /// A session's start, whose hook waits for the skill.
    SessionStart,
    /// A status line's report, answered with a receipt.
    StatusLine,
    /// Any other event, answered without waiting.
    Other(String),
}

impl EventName {
    /// The name as harnesses spell it.
    #[must_use]
    pub fn parse(name: &str) -> Self {
        match name {
            "UserPromptSubmit" => Self::UserPromptSubmit,
            "SessionStart" => Self::SessionStart,
            "StatusLine" => Self::StatusLine,
            other => Self::Other(other.to_owned()),
        }
    }

    /// The name as harnesses spell it.
    #[must_use]
    pub fn as_str(&self) -> &str {
        match self {
            Self::UserPromptSubmit => "UserPromptSubmit",
            Self::SessionStart => "SessionStart",
            Self::StatusLine => "StatusLine",
            Self::Other(name) => name,
        }
    }

    /// Whether this event's hook waits for Emacs, up to the deadline.
    #[must_use]
    pub fn awaits_emacs(&self) -> bool {
        matches!(self, Self::UserPromptSubmit | Self::SessionStart)
    }
}

/// A hook event from a known session.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HookEvent {
    frame: HookFrame,
    key: SessionKey,
    name: Option<EventName>,
}

impl HookEvent {
    /// The event `frame` carries, or none when no session sent it.
    #[must_use]
    pub fn parse(frame: HookFrame) -> Option<Self> {
        let key = SessionKey::derive(
            frame.session.as_deref(),
            frame.server.as_deref(),
            frame.pane.as_deref(),
        )?;
        let name = serde_json::from_slice::<Value>(&frame.payload)
            .ok()
            .and_then(|payload| {
                payload
                    .get("hook_event_name")
                    .and_then(Value::as_str)
                    .map(EventName::parse)
            });
        Some(Self { frame, key, name })
    }

    /// The frame this event came in.
    #[must_use]
    pub fn frame(&self) -> &HookFrame {
        &self.frame
    }

    /// The harness that ran the hook.
    #[must_use]
    pub fn provider(&self) -> Provider {
        self.frame.provider
    }

    /// The session the hook came from.
    #[must_use]
    pub fn key(&self) -> &SessionKey {
        &self.key
    }

    /// The payload's `hook_event_name`, when it names one.
    #[must_use]
    pub fn name(&self) -> Option<&EventName> {
        self.name.as_ref()
    }

    /// The payload in anax's harness-neutral vocabulary, for harnesses anax parses.
    #[must_use]
    pub fn normalized(&self) -> Option<HarnessEvent> {
        match self.frame.provider {
            Provider::Claude => {
                let text = std::str::from_utf8(&self.frame.payload).ok()?;
                ClaudeHookSource::default().ingest(text).into_iter().next()
            }
            Provider::Codex | Provider::Pi | Provider::Omp => None,
        }
    }

    /// The request Emacs's `limen-server-dispatch` takes, Base64-encoded.
    #[must_use]
    pub fn dispatch_request(&self) -> String {
        let frame = &self.frame;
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
}

mod base64_bytes {
    use base64::Engine;
    use base64::engine::general_purpose::STANDARD;
    use serde::{Deserialize, Deserializer, Serializer};

    pub(super) fn serialize<S: Serializer>(bytes: &[u8], serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(&STANDARD.encode(bytes))
    }

    pub(super) fn deserialize<'de, D: Deserializer<'de>>(
        deserializer: D,
    ) -> Result<Vec<u8>, D::Error> {
        let text = String::deserialize(deserializer)?;
        STANDARD.decode(text).map_err(serde::de::Error::custom)
    }
}

#[cfg(test)]
mod tests {
    use super::{EventName, HookEvent, HookFrame, Provider, SessionKey};
    use anax_event::{HarnessEvent, SessionEvent};
    use base64::Engine;
    use base64::engine::general_purpose::STANDARD;

    fn frame(session: Option<&str>) -> HookFrame {
        HookFrame {
            provider: Provider::Claude,
            session: session.map(str::to_owned),
            server: Some("/run/h.sock".into()),
            pane: Some("w1:p2".into()),
            cwd: "/work".into(),
            payload: br#"{"hook_event_name":"UserPromptSubmit","prompt":"hi"}"#.to_vec(),
        }
    }

    fn prompt(session: Option<&str>) -> HookEvent {
        HookEvent::parse(frame(session)).unwrap()
    }

    #[test]
    fn a_limen_session_wins_over_the_pane() {
        assert_eq!(
            prompt(Some("limen-1")).key(),
            &SessionKey::Session("limen-1".into())
        );
        assert_eq!(
            prompt(None).key(),
            &SessionKey::Pane {
                server: "/run/h.sock".into(),
                pane: "w1:p2".into()
            }
        );
    }

    #[test]
    fn a_frame_from_no_session_is_no_event() {
        let mut orphan = frame(None);
        orphan.pane = Some(String::new());
        assert_eq!(HookEvent::parse(orphan), None);
    }

    #[test]
    fn keys_encode_apart() {
        let session = SessionKey::Session("a\0b".into()).to_bytes();
        let pane = SessionKey::Pane {
            server: "a".into(),
            pane: "b".into(),
        }
        .to_bytes();
        assert_ne!(session, pane);
    }

    #[test]
    fn reads_the_event_and_its_anax_form() {
        let event = prompt(None);
        assert_eq!(event.name(), Some(&EventName::UserPromptSubmit));
        assert!(event.name().is_some_and(EventName::awaits_emacs));
        assert_eq!(
            event.normalized(),
            Some(HarnessEvent::Persisted(SessionEvent::TurnStarted {
                prompt: Some("hi".into())
            }))
        );
    }

    #[test]
    fn spells_event_names_as_harnesses_do() {
        for name in [
            "UserPromptSubmit",
            "SessionStart",
            "StatusLine",
            "PostToolUse",
        ] {
            assert_eq!(EventName::parse(name).as_str(), name);
        }
        assert!(!EventName::parse("StatusLine").awaits_emacs());
    }

    #[test]
    fn builds_the_request_emacs_dispatches() {
        let request = STANDARD
            .decode(prompt(Some("s")).dispatch_request())
            .unwrap();
        let request: serde_json::Value = serde_json::from_slice(&request).unwrap();
        assert_eq!(request["method"], "hook");
        assert_eq!(request["provider"], "claude");
        assert_eq!(request["session_base64"], STANDARD.encode("s"));
        assert_eq!(request["cwd_base64"], STANDARD.encode("/work"));
    }

    #[test]
    fn crosses_the_socket_unchanged() {
        let sent = frame(Some("s"));
        let line = serde_json::to_string(&sent).unwrap();
        assert_eq!(serde_json::from_str::<HookFrame>(&line).unwrap(), sent);
    }
}
