//! The journal: every hook event the holder took, numbered in arrival order.

pub mod model;

use redb::{ReadTransaction, ReadableTable, TableDefinition, WriteTransaction};

use crate::store::StoreError;
use model::{Entry, EventId};

const JOURNAL: TableDefinition<'static, u64, &[u8]> = TableDefinition::new("journal");

/// How many events the journal keeps.
pub const KEEP: u64 = 10_000;

/// Creates the journal's table.
///
/// # Errors
///
/// Fails when the store cannot write.
pub fn create(tx: &WriteTransaction) -> Result<(), StoreError> {
    tx.open_table(JOURNAL)?;
    Ok(())
}

/// Journals `entry` under the next id, dropping the event that ages out of the latest `keep`.
///
/// # Errors
///
/// Fails when the store cannot write.
pub fn append(tx: &WriteTransaction, entry: &Entry, keep: u64) -> Result<EventId, StoreError> {
    let mut journal = tx.open_table(JOURNAL)?;
    let id = journal
        .last()?
        .map_or(EventId(0), |(last, _)| EventId(last.value()).next());
    journal.insert(id.0, serde_json::to_vec(entry)?.as_slice())?;
    if let Some(dropped) = id.0.checked_sub(keep) {
        journal.remove(dropped)?;
    }
    Ok(id)
}

/// The journaled event `id`.
///
/// # Errors
///
/// Fails when the store cannot read or the entry does not parse.
pub fn entry(tx: &ReadTransaction, id: EventId) -> Result<Option<Entry>, StoreError> {
    let journal = tx.open_table(JOURNAL)?;
    Ok(match journal.get(id.0)? {
        Some(bytes) => Some(serde_json::from_slice(bytes.value())?),
        None => None,
    })
}

#[cfg(test)]
mod tests {
    use super::{append, create, entry, model::Entry};
    use crate::store::Store;

    fn record(name: &str) -> Entry {
        Entry {
            provider: "claude".into(),
            name: Some(name.into()),
            at_ms: 1,
            replay: false,
            request: format!("req-{name}"),
        }
    }

    fn journal() -> Store {
        let store = Store::in_memory().unwrap();
        store.write(create).unwrap();
        store
    }

    #[test]
    fn numbers_events_in_arrival_order() {
        let store = journal();
        let first = store
            .write(|tx| append(tx, &record("UserPromptSubmit"), 100))
            .unwrap();
        let second = store.write(|tx| append(tx, &record("Stop"), 100)).unwrap();
        assert!(first < second);
        assert_eq!(
            store.read(|tx| entry(tx, second)).unwrap(),
            Some(record("Stop"))
        );
    }

    #[test]
    fn keeps_only_the_latest_events() {
        let store = journal();
        let append = |name| store.write(|tx| append(tx, &record(name), 2)).unwrap();
        let first = append("a");
        append("b");
        let third = append("c");
        assert_eq!(store.read(|tx| entry(tx, first)).unwrap(), None);
        assert!(store.read(|tx| entry(tx, third)).unwrap().is_some());
        assert_eq!(append("d"), third.next());
    }
}
