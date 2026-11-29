//! The holder's durable state over a [`Storage`]: hook events, Emacs's acknowledgements,
//! and the answers held for a session's next hook.

use anax_event::wire;
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::hook::{HookEvent, SessionKey};
use crate::store::{Storage, StoreError, StoreTx, prefix_end};

const NEXT: &[u8] = b"meta/next";
const EVENTS: &[u8] = b"e/";
const UNACKED: &[u8] = b"u/";
const HELD: &[u8] = b"h/";

/// The number a journaled hook event goes by, rising in arrival order.
pub type EventId = u64;

/// A hook event as the journal keeps it.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Record {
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
    /// The payload in anax's wire form, for harnesses anax parses.
    pub normalized: Option<Value>,
}

/// A failure to read or write the journal.
#[derive(Debug, thiserror::Error)]
pub enum JournalError {
    /// The store failed.
    #[error(transparent)]
    Store(#[from] StoreError),
    /// A stored record does not parse.
    #[error("corrupt record: {0}")]
    Corrupt(#[from] serde_json::Error),
}

/// The holder's journal.
#[derive(Debug)]
pub struct Journal<S> {
    storage: S,
    keep: u64,
}

fn event_key(id: EventId) -> Vec<u8> {
    [EVENTS, &id.to_be_bytes()].concat()
}

fn unacked_key(id: EventId) -> Vec<u8> {
    [UNACKED, &id.to_be_bytes()].concat()
}

fn held_prefix(key: &SessionKey) -> Vec<u8> {
    let key = key.to_bytes();
    let length = u32::try_from(key.len()).unwrap_or(u32::MAX).to_be_bytes();
    [HELD, &length, &key].concat()
}

fn id_suffix(key: &[u8]) -> Option<EventId> {
    let bytes = key.get(key.len().checked_sub(8)?..)?;
    Some(EventId::from_be_bytes(bytes.try_into().ok()?))
}

impl<S: Storage> Journal<S> {
    /// A journal over `storage` that keeps the latest `keep` events.
    pub fn new(storage: S, keep: u64) -> Self {
        Self { storage, keep }
    }

    /// Journals `event` arriving at `at_ms`; a replayed one is never forwarded to Emacs.
    ///
    /// # Errors
    ///
    /// Fails when the store cannot write.
    pub fn record(
        &mut self,
        event: &HookEvent,
        at_ms: i64,
        replay: bool,
    ) -> Result<EventId, JournalError> {
        let record = Record {
            provider: event.provider().name().to_owned(),
            name: event.name().map(|name| name.as_str().to_owned()),
            at_ms,
            replay,
            request: event.dispatch_request(),
            normalized: event
                .normalized()
                .map(|normalized| serde_json::to_value(wire::Event::from(&normalized)))
                .transpose()?,
        };
        let mut tx = self.storage.transact(true)?;
        let id = match tx.get(NEXT)? {
            Some(bytes) => id_suffix(&bytes).unwrap_or(0),
            None => 0,
        };
        tx.put(NEXT, &(id + 1).to_be_bytes())?;
        tx.put(&event_key(id), &serde_json::to_vec(&record)?)?;
        if !replay {
            tx.put(&unacked_key(id), b"")?;
        }
        if let Some(dropped) = id.checked_sub(self.keep) {
            tx.del(&event_key(dropped))?;
        }
        tx.commit()?;
        Ok(id)
    }

    /// The journaled event `id`.
    ///
    /// # Errors
    ///
    /// Fails when the store cannot read or the record does not parse.
    pub fn event(&mut self, id: EventId) -> Result<Option<Record>, JournalError> {
        let tx = self.storage.transact(false)?;
        Ok(match tx.get(&event_key(id))? {
            Some(bytes) => Some(serde_json::from_slice(&bytes)?),
            None => None,
        })
    }

    /// Notes that Emacs took event `id`.
    ///
    /// # Errors
    ///
    /// Fails when the store cannot write.
    pub fn acknowledge(&mut self, id: EventId) -> Result<(), JournalError> {
        let mut tx = self.storage.transact(true)?;
        tx.del(&unacked_key(id))?;
        tx.commit()?;
        Ok(())
    }

    /// The live events Emacs has not taken yet, oldest first, with their dispatch requests.
    ///
    /// # Errors
    ///
    /// Fails when the store cannot read or a record does not parse.
    pub fn unacknowledged(&mut self) -> Result<Vec<(EventId, String)>, JournalError> {
        let tx = self.storage.transact(false)?;
        let mut pending = Vec::new();
        for (key, _) in tx.range_scan(UNACKED, &prefix_end(UNACKED))? {
            let Some(id) = id_suffix(&key) else { continue };
            if let Some(bytes) = tx.get(&event_key(id))? {
                let record: Record = serde_json::from_slice(&bytes)?;
                pending.push((id, record.request));
            }
        }
        Ok(pending)
    }

    /// Holds `text` for `key`'s next hook that can carry context.
    ///
    /// # Errors
    ///
    /// Fails when the store cannot write.
    pub fn hold(&mut self, key: &SessionKey, id: EventId, text: &str) -> Result<(), JournalError> {
        let mut tx = self.storage.transact(true)?;
        tx.put(
            &[held_prefix(key), id.to_be_bytes().to_vec()].concat(),
            text.as_bytes(),
        )?;
        tx.commit()?;
        Ok(())
    }

    /// The texts held for `key`, oldest first.
    ///
    /// # Errors
    ///
    /// Fails when the store cannot read.
    pub fn held(&mut self, key: &SessionKey) -> Result<Vec<(EventId, String)>, JournalError> {
        let prefix = held_prefix(key);
        let tx = self.storage.transact(false)?;
        Ok(tx
            .range_scan(&prefix, &prefix_end(&prefix))?
            .into_iter()
            .filter_map(|(stored, text)| {
                Some((
                    id_suffix(&stored)?,
                    String::from_utf8_lossy(&text).into_owned(),
                ))
            })
            .collect())
    }

    /// Drops the held texts `ids` of `key`, once a hook delivered them.
    ///
    /// # Errors
    ///
    /// Fails when the store cannot write.
    pub fn release(&mut self, key: &SessionKey, ids: &[EventId]) -> Result<(), JournalError> {
        let prefix = held_prefix(key);
        let mut tx = self.storage.transact(true)?;
        for id in ids {
            tx.del(&[prefix.as_slice(), &id.to_be_bytes()].concat())?;
        }
        tx.commit()?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::Journal;
    use crate::hook::{HookEvent, HookFrame, Provider, SessionKey};
    use crate::store::MemStorage;

    fn event(name: &str) -> HookEvent {
        HookEvent::parse(HookFrame {
            provider: Provider::Claude,
            session: Some("s".into()),
            server: None,
            pane: None,
            cwd: "/work".into(),
            payload: format!(r#"{{"hook_event_name":"{name}"}}"#).into_bytes(),
        })
        .unwrap()
    }

    #[test]
    fn numbers_events_in_arrival_order_and_keeps_their_anax_form() {
        let mut journal = Journal::new(MemStorage::default(), 100);
        let first = journal
            .record(&event("UserPromptSubmit"), 1, false)
            .unwrap();
        let second = journal.record(&event("Stop"), 2, false).unwrap();
        assert!(first < second);
        let record = journal.event(second).unwrap().unwrap();
        assert_eq!(record.name.as_deref(), Some("Stop"));
        assert!(record.normalized.is_some());
    }

    #[test]
    fn forwards_live_events_until_emacs_takes_them() {
        let mut journal = Journal::new(MemStorage::default(), 100);
        let live = journal.record(&event("Stop"), 1, false).unwrap();
        journal.record(&event("Stop"), 2, true).unwrap();
        let pending: Vec<_> = journal
            .unacknowledged()
            .unwrap()
            .into_iter()
            .map(|(id, _)| id)
            .collect();
        assert_eq!(pending, vec![live]);
        journal.acknowledge(live).unwrap();
        assert!(journal.unacknowledged().unwrap().is_empty());
    }

    #[test]
    fn keeps_only_the_latest_events() {
        let mut journal = Journal::new(MemStorage::default(), 2);
        let first = journal.record(&event("Stop"), 1, true).unwrap();
        journal.record(&event("Stop"), 2, true).unwrap();
        let third = journal.record(&event("Stop"), 3, true).unwrap();
        assert!(journal.event(first).unwrap().is_none());
        assert!(journal.event(third).unwrap().is_some());
    }

    #[test]
    fn holds_texts_per_session_until_released() {
        let mut journal = Journal::new(MemStorage::default(), 100);
        let mine = SessionKey::Session("s".into());
        let other = SessionKey::Session("t".into());
        journal.hold(&mine, 4, "first").unwrap();
        journal.hold(&mine, 7, "second").unwrap();
        journal.hold(&other, 5, "theirs").unwrap();
        let held = journal.held(&mine).unwrap();
        assert_eq!(held, vec![(4, "first".into()), (7, "second".into())]);
        journal.release(&mine, &[4]).unwrap();
        assert_eq!(journal.held(&mine).unwrap(), vec![(7, "second".into())]);
        assert_eq!(journal.held(&other).unwrap().len(), 1);
    }
}
