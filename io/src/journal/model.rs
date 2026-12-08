//! A hook event as the journal keeps it, and the number it goes by.

use serde::{Deserialize, Serialize};

use crate::hook::model::Hook;

/// The number a journaled hook event goes by, rising in arrival order.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(transparent)]
pub struct EventId(pub u64);

impl EventId {
    /// The id after this one.
    #[must_use]
    pub fn next(self) -> Self {
        Self(self.0 + 1)
    }
}

/// A journaled hook event.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Entry {
    /// The harness's name.
    pub provider: String,
    /// The payload's `hook_event_name`, when it names one.
    pub name: Option<String>,
    /// When the holder received it, in milliseconds since the Unix epoch.
    pub at_ms: i64,
    /// Whether it came from the spool, which Emacs never receives.
    pub replay: bool,
    /// The request Emacs dispatches, Base64-encoded.
    pub request: String,
}

impl Entry {
    /// The entry for `hook` arriving at `at_ms` with dispatch request `request`; a replayed
    /// one came from the spool and is never forwarded to Emacs.
    #[must_use]
    pub fn of(hook: &Hook, request: String, at_ms: i64, replay: bool) -> Self {
        Self {
            provider: hook.provider().name().to_owned(),
            name: hook.name(),
            at_ms,
            replay,
            request,
        }
    }
}
