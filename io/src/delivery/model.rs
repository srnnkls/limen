//! What a hook is answered with: Emacs's fresh context, the texts held for its session,
//! and where an answer Emacs gives too late goes.

use std::collections::{HashMap, HashSet};
use std::time::Duration;

use serde::{Deserialize, Serialize};
use serde_json::json;

use crate::hook::model::{Answering, Hook, Provider, SessionKey};
use crate::journal::model::EventId;

/// Context text for an agent; never empty.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Context(String);

impl Context {
    /// The context `text` is, or none for empty text.
    #[must_use]
    pub fn new(text: String) -> Option<Self> {
        (!text.is_empty()).then_some(Self(text))
    }

    /// The text.
    #[must_use]
    pub fn as_str(&self) -> &str {
        &self.0
    }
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
    pub fn new(deadline: Duration, context_events: HashMap<String, Vec<String>>) -> Self {
        Self {
            deadline,
            context_events: context_events
                .into_iter()
                .map(|(provider, events)| (provider, events.into_iter().collect()))
                .collect(),
        }
    }

    /// Whether `provider`'s `event` hook can carry context into the agent.
    #[must_use]
    pub fn carries_context(&self, provider: Provider, event: &str) -> bool {
        self.context_events
            .get(provider.name())
            .is_some_and(|events| events.contains(event))
    }
}

/// Where Emacs's answer to a forwarded event goes when no hook waits for it.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Route {
    /// Held for the session's next hook that can carry context.
    Hold(SessionKey),
    /// Dropped.
    Drop,
}

impl Route {
    /// The route of Emacs's answer to `hook`.
    #[must_use]
    pub fn of(hook: &Hook) -> Self {
        match hook.answering() {
            Answering::Receipt => Self::Drop,
            Answering::AwaitEmacs | Answering::AtOnce | Answering::Silent => {
                Self::Hold(hook.key().clone())
            }
        }
    }

    /// The session mailbox `late` goes to, if any.
    #[must_use]
    pub fn deliver(&self, late: Option<Context>) -> Option<(&SessionKey, Context)> {
        match self {
            Self::Hold(key) => Some((key, late?)),
            Self::Drop => None,
        }
    }
}

/// A forwarded event Emacs has not answered yet: its dispatch request and its answer's route.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Outgoing {
    /// The request `limen-server-dispatch` takes, Base64-encoded.
    pub request: String,
    /// Where a late answer goes.
    pub route: Route,
}

/// How the holder treats one hook, decided before it forwards it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Plan {
    /// How long the hook waits for Emacs's fresh context, if at all.
    pub wait: Option<Duration>,
    /// Whether texts held for the session ride this hook's answer.
    pub carries_held: bool,
}

impl Plan {
    /// The plan for `hook` under `settings`, which are none before Emacs's hello.
    #[must_use]
    pub fn of(settings: Option<&Settings>, hook: &Hook) -> Self {
        let Some(settings) = settings else {
            return Self {
                wait: None,
                carries_held: false,
            };
        };
        Self {
            wait: (hook.answering() == Answering::AwaitEmacs).then_some(settings.deadline),
            carries_held: hook
                .name()
                .is_some_and(|name| settings.carries_context(hook.provider(), &name)),
        }
    }
}

/// A text held for a session, under the event whose late answer it was.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Held {
    /// The event whose late answer it was.
    pub id: EventId,
    /// The text.
    pub context: Context,
}

/// The held texts of one session an answer carries; never empty.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Delivery {
    /// The session the texts were held for.
    pub key: SessionKey,
    /// The events the texts were held under.
    pub ids: Vec<EventId>,
}

/// A hook's answer: what it prints, and the held texts that are delivered once it has.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Answer {
    /// What the hook prints.
    pub output: String,
    /// The held texts the output carries.
    pub delivery: Option<Delivery>,
}

impl Answer {
    /// An answer that prints nothing.
    #[must_use]
    pub fn silent() -> Self {
        Self {
            output: String::new(),
            delivery: None,
        }
    }

    /// The answer to `hook`: the fresh context Emacs rendered, then the held texts.
    #[must_use]
    pub fn compose(hook: &Hook, fresh: Option<&Context>, held: Vec<Held>) -> Self {
        match hook.answering() {
            Answering::Silent => return Self::silent(),
            Answering::Receipt => {
                return Self {
                    output: json!({ "received": true }).to_string(),
                    delivery: None,
                };
            }
            Answering::AwaitEmacs | Answering::AtOnce => {}
        }
        let texts: Vec<&str> = fresh
            .into_iter()
            .chain(held.iter().map(|held| &held.context))
            .map(Context::as_str)
            .collect();
        if texts.is_empty() {
            return Self::silent();
        }
        let Some(response) = hook.add_context(&texts.join("\n\n")) else {
            return Self::silent();
        };
        Self {
            output: response.to_string(),
            delivery: (!held.is_empty()).then(|| Delivery {
                key: hook.key().clone(),
                ids: held.into_iter().map(|held| held.id).collect(),
            }),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{Answer, Context, Held, Plan, Route, Settings};
    use crate::hook::model::{Hook, HookFrame, Provider, SessionKey};
    use crate::journal::model::EventId;
    use std::collections::HashMap;
    use std::time::Duration;

    fn hook(name: &str) -> Hook {
        Hook::parse(HookFrame {
            provider: Provider::Claude,
            session: Some("s".into()),
            server: None,
            pane: None,
            cwd: "/work".into(),
            payload: format!(r#"{{"hook_event_name":"{name}"}}"#).into_bytes(),
        })
        .unwrap()
    }

    fn context(text: &str) -> Context {
        Context::new(text.into()).unwrap()
    }

    fn held(id: u64, text: &str) -> Held {
        Held {
            id: EventId(id),
            context: context(text),
        }
    }

    fn text_of(answer: &Answer) -> Option<String> {
        let value: serde_json::Value = serde_json::from_str(&answer.output).ok()?;
        Some(
            value["hookSpecificOutput"]["additionalContext"]
                .as_str()?
                .to_owned(),
        )
    }

    fn settings() -> Settings {
        Settings::new(
            Duration::from_millis(50),
            HashMap::from([("claude".into(), vec!["PostToolUse".into()])]),
        )
    }

    #[test]
    fn context_is_never_empty() {
        assert_eq!(Context::new(String::new()), None);
    }

    #[test]
    fn only_prompts_and_starts_wait_and_only_context_events_carry_held_texts() {
        let settings = settings();
        let prompt = Plan::of(Some(&settings), &hook("UserPromptSubmit"));
        assert_eq!(prompt.wait, Some(Duration::from_millis(50)));
        assert!(!prompt.carries_held);
        let post = Plan::of(Some(&settings), &hook("PostToolUse"));
        assert_eq!(post.wait, None);
        assert!(post.carries_held);
        let before_hello = Plan::of(None, &hook("UserPromptSubmit"));
        assert_eq!(before_hello.wait, None);
        assert!(!before_hello.carries_held);
        assert!(!settings.carries_context(Provider::Codex, "PostToolUse"));
    }

    #[test]
    fn joins_fresh_and_held_context_under_the_asking_event() {
        let joined = Answer::compose(
            &hook("UserPromptSubmit"),
            Some(&context("block")),
            vec![held(3, "notice")],
        );
        assert_eq!(text_of(&joined).as_deref(), Some("block\n\nnotice"));
        assert_eq!(joined.delivery.unwrap().ids, vec![EventId(3)]);
        let held_only = Answer::compose(&hook("PostToolUse"), None, vec![held(4, "late")]);
        let value: serde_json::Value = serde_json::from_str(&held_only.output).unwrap();
        assert_eq!(value["hookSpecificOutput"]["hookEventName"], "PostToolUse");
        assert_eq!(
            Answer::compose(&hook("Stop"), None, vec![]),
            Answer::silent()
        );
    }

    #[test]
    fn keeps_held_texts_an_event_cannot_carry() {
        let answer = Answer::compose(&hook("Notification"), None, vec![held(1, "kept")]);
        assert_eq!(answer, Answer::silent());
    }

    #[test]
    fn a_status_line_gets_a_receipt_and_its_late_answer_is_dropped() {
        let status = hook("StatusLine");
        assert_eq!(
            Answer::compose(&status, None, vec![]).output,
            r#"{"received":true}"#
        );
        assert_eq!(Route::of(&status), Route::Drop);
        assert_eq!(Route::Drop.deliver(Some(context("x"))), None);
    }

    #[test]
    fn a_late_answer_goes_to_its_sessions_mailbox() {
        let route = Route::of(&hook("Stop"));
        let (key, text) = route.deliver(Some(context("late"))).unwrap();
        assert_eq!(key, &SessionKey::Session("s".into()));
        assert_eq!(text, context("late"));
        assert_eq!(route.deliver(None), None);
    }
}
