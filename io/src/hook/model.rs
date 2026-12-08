//! A hook invocation, and the event it is once a session owns it.

use pabal::{AnyHarness, AnyPayload, AnyView, Fields, Response};
use serde::{Deserialize, Serialize};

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

    /// The harness whose payloads and answers this provider's hooks speak; Limen's pi and
    /// omp extensions speak Claude Code's.
    #[must_use]
    pub fn harness(self) -> AnyHarness {
        match self {
            Self::Claude | Self::Pi | Self::Omp => AnyHarness::ClaudeCode,
            Self::Codex => AnyHarness::Codex,
        }
    }
}

/// The identity a hook's agent session is known by.
#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SessionKey {
    /// A session Limen launched, named by `LIMEN_SESSION`.
    Session(String),
    /// An agent in an hc terminal, named by its core socket and terminal id.
    Terminal {
        /// The hc core's socket path.
        server: String,
        /// The terminal's id on that core.
        terminal: String,
    },
}

impl SessionKey {
    /// The key for a hook run with these environment values, or none outside any session.
    #[must_use]
    pub fn derive(
        session: Option<&str>,
        server: Option<&str>,
        terminal: Option<&str>,
    ) -> Option<Self> {
        let present = |value: Option<&str>| value.filter(|v| !v.is_empty()).map(str::to_owned);
        if let Some(id) = present(session) {
            return Some(Self::Session(id));
        }
        Some(Self::Terminal {
            server: present(server)?,
            terminal: present(terminal)?,
        })
    }

    /// The key's storage encoding, distinct for every key.
    #[must_use]
    pub fn to_bytes(&self) -> Vec<u8> {
        match self {
            Self::Session(id) => [b"s\0", id.as_bytes()].concat(),
            Self::Terminal { server, terminal } => {
                [b"h\0", server.as_bytes(), b"\0", terminal.as_bytes()].concat()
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
    /// `HC_TERMINAL_SOCKET`, for an agent in an hc terminal.
    pub server: Option<String>,
    /// `HC_TERMINAL_ID`, for an agent in an hc terminal.
    pub pane: Option<String>,
    /// The hook's working directory.
    pub cwd: String,
    /// The JSON the harness wrote to the hook's standard input.
    #[serde(with = "crate::hook::wire::base64_bytes")]
    pub payload: Vec<u8>,
}

/// How the transport answers a hook.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Answering {
    /// A prompt or a session's start: waits for Emacs, up to the deadline.
    AwaitEmacs,
    /// A status line's report: a receipt, and nothing Emacs answers is held for it.
    Receipt,
    /// Any other named event: answered at once.
    AtOnce,
    /// A payload naming no event: answered with nothing.
    Silent,
}

/// A hook event from a known session.
#[derive(Clone, Debug)]
pub struct Hook {
    frame: HookFrame,
    key: SessionKey,
    payload: Option<AnyPayload>,
}

impl Hook {
    /// The event `frame` carries, or none when no session sent it.
    #[must_use]
    pub fn parse(frame: HookFrame) -> Option<Self> {
        let key = SessionKey::derive(
            frame.session.as_deref(),
            frame.server.as_deref(),
            frame.pane.as_deref(),
        )?;
        let payload = std::str::from_utf8(&frame.payload)
            .ok()
            .and_then(|text| AnyPayload::parse(frame.provider.harness(), text).ok());
        Some(Self {
            frame,
            key,
            payload,
        })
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

    /// The payload's event name as sent, when it names one.
    #[must_use]
    pub fn name(&self) -> Option<String> {
        self.payload
            .as_ref()
            .map(Fields::event_name)
            .filter(|name| !name.is_empty())
    }

    /// How the transport answers this hook.
    #[must_use]
    pub fn answering(&self) -> Answering {
        match self.name().as_deref() {
            None => Answering::Silent,
            Some("UserPromptSubmit" | "SessionStart") => Answering::AwaitEmacs,
            Some("StatusLine") => Answering::Receipt,
            Some(_) => Answering::AtOnce,
        }
    }

    /// The answer that gives the agent `text` as context, when this event's harness takes one.
    #[must_use]
    pub fn add_context(&self, text: &str) -> Option<Response> {
        match self.payload.as_ref()?.view() {
            AnyView::SessionStart(view) => view.add_context(text),
            AnyView::UserPromptSubmit(view) => view.add_context(text),
            AnyView::PreToolUse(view) => view.add_context(text),
            AnyView::PostToolUse(view) => view.add_context(text),
            AnyView::SubagentStart(view) => view.add_context(text),
            AnyView::Stop(view) => view.add_context(text),
            AnyView::SubagentStop(view) => view.add_context(text),
            _ => None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{Answering, Hook, HookFrame, Provider, SessionKey};

    fn frame(session: Option<&str>, payload: &str) -> HookFrame {
        HookFrame {
            provider: Provider::Claude,
            session: session.map(str::to_owned),
            server: Some("/run/hc.sock".into()),
            pane: Some("t2".into()),
            cwd: "/work".into(),
            payload: payload.as_bytes().to_vec(),
        }
    }

    fn prompt(session: Option<&str>) -> Hook {
        Hook::parse(frame(
            session,
            r#"{"hook_event_name":"UserPromptSubmit","prompt":"hi"}"#,
        ))
        .unwrap()
    }

    fn named(name: &str) -> Hook {
        Hook::parse(frame(
            Some("s"),
            &format!(r#"{{"hook_event_name":"{name}"}}"#),
        ))
        .unwrap()
    }

    #[test]
    fn a_limen_session_wins_over_the_terminal() {
        assert_eq!(
            prompt(Some("limen-1")).key(),
            &SessionKey::Session("limen-1".into())
        );
        assert_eq!(
            prompt(None).key(),
            &SessionKey::Terminal {
                server: "/run/hc.sock".into(),
                terminal: "t2".into()
            }
        );
    }

    #[test]
    fn a_frame_from_no_session_is_no_event() {
        let mut orphan = frame(None, "{}");
        orphan.pane = Some(String::new());
        assert!(Hook::parse(orphan).is_none());
    }

    #[test]
    fn keys_encode_apart() {
        let session = SessionKey::Session("a\0b".into()).to_bytes();
        let terminal = SessionKey::Terminal {
            server: "a".into(),
            terminal: "b".into(),
        }
        .to_bytes();
        assert_ne!(session, terminal);
    }

    #[test]
    fn reads_the_event_name() {
        let hook = prompt(None);
        assert_eq!(hook.name().as_deref(), Some("UserPromptSubmit"));
        assert_eq!(hook.answering(), Answering::AwaitEmacs);
    }

    #[test]
    fn tells_apart_how_each_event_is_answered() {
        assert_eq!(named("SessionStart").answering(), Answering::AwaitEmacs);
        assert_eq!(named("StatusLine").answering(), Answering::Receipt);
        assert_eq!(named("PostToolUse").answering(), Answering::AtOnce);
        let unnamed = Hook::parse(frame(Some("s"), "{}")).unwrap();
        assert_eq!(unnamed.answering(), Answering::Silent);
        let garbage = Hook::parse(frame(Some("s"), "not json")).unwrap();
        assert_eq!(garbage.name(), None);
    }

    #[test]
    fn adds_context_only_where_the_harness_takes_it() {
        let answer = named("PostToolUse").add_context("ctx").unwrap();
        assert_eq!(
            answer.json().unwrap()["hookSpecificOutput"]["additionalContext"],
            "ctx"
        );
        assert!(named("Notification").add_context("ctx").is_none());
        let mut codex = frame(Some("s"), r#"{"hook_event_name":"Stop","turn_id":"t"}"#);
        codex.provider = Provider::Codex;
        assert!(Hook::parse(codex).unwrap().add_context("ctx").is_none());
    }

    #[test]
    fn pi_speaks_claude_codes_answers() {
        let mut pi = frame(Some("s"), r#"{"hook_event_name":"UserPromptSubmit"}"#);
        pi.provider = Provider::Pi;
        let answer = Hook::parse(pi).unwrap().add_context("ctx").unwrap();
        assert_eq!(
            answer.json().unwrap()["hookSpecificOutput"]["hookEventName"],
            "UserPromptSubmit"
        );
    }
}
