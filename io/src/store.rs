//! The holder's redb database, shared by the features that keep tables in it.
//!
//! Writes commit without syncing and [`Store::flush`] makes them durable, so no hook waits
//! on a sync; the holder flushes on a short cadence.

use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};

use redb::backends::InMemoryBackend;
use redb::{Database, Durability, ReadTransaction, ReadableDatabase, WriteTransaction};

/// A failure to read or write the store.
#[derive(Debug, thiserror::Error)]
pub enum StoreError {
    /// redb failed.
    #[error("redb: {0}")]
    Redb(#[from] redb::Error),
    /// A stored record does not parse.
    #[error("corrupt record: {0}")]
    Corrupt(#[from] serde_json::Error),
}

macro_rules! redb_errors {
    ($($error:ty),*) => {$(
        impl From<$error> for StoreError {
            fn from(error: $error) -> Self {
                Self::Redb(error.into())
            }
        }
    )*};
}

redb_errors!(
    redb::DatabaseError,
    redb::TransactionError,
    redb::TableError,
    redb::StorageError,
    redb::CommitError,
    redb::SetDurabilityError
);

/// The holder's store.
#[derive(Debug)]
pub struct Store {
    db: Database,
    dirty: AtomicBool,
}

impl Store {
    /// Opens or creates the store at `path`.
    ///
    /// # Errors
    ///
    /// Fails when redb cannot open the file or another process holds it.
    pub fn open(path: &Path) -> Result<Self, StoreError> {
        Ok(Self::over(Database::create(path)?))
    }

    /// A store that lives in memory only.
    ///
    /// # Errors
    ///
    /// Fails when redb cannot set up the database.
    pub fn in_memory() -> Result<Self, StoreError> {
        Ok(Self::over(
            Database::builder().create_with_backend(InMemoryBackend::new())?,
        ))
    }

    fn over(db: Database) -> Self {
        Self {
            db,
            dirty: AtomicBool::new(false),
        }
    }

    /// Runs `work` in one write transaction and commits it without syncing.
    ///
    /// # Errors
    ///
    /// Fails when `work` fails or redb cannot commit; then nothing is written.
    pub fn write<T>(
        &self,
        work: impl FnOnce(&WriteTransaction) -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        let mut tx = self.db.begin_write()?;
        tx.set_durability(Durability::None)?;
        let value = work(&tx)?;
        tx.commit()?;
        self.dirty.store(true, Ordering::Release);
        Ok(value)
    }

    /// Runs `work` over a snapshot of every write so far.
    ///
    /// # Errors
    ///
    /// Fails when `work` fails or redb cannot begin the transaction.
    pub fn read<T>(
        &self,
        work: impl FnOnce(&ReadTransaction) -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        work(&self.db.begin_read()?)
    }

    /// Makes every write so far durable.
    ///
    /// # Errors
    ///
    /// Fails when redb cannot commit.
    pub fn flush(&self) -> Result<(), StoreError> {
        if self.dirty.swap(false, Ordering::AcqRel) {
            self.db.begin_write()?.commit()?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::Store;
    use redb::{ReadableTable, TableDefinition};

    const TABLE: TableDefinition<'static, u64, u64> = TableDefinition::new("test");

    #[test]
    fn keeps_flushed_writes_across_reopening() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("io.redb");
        let store = Store::open(&path).unwrap();
        store
            .write(|tx| {
                tx.open_table(TABLE)?.insert(1, 2)?;
                Ok(())
            })
            .unwrap();
        store.flush().unwrap();
        drop(store);
        let store = Store::open(&path).unwrap();
        let value = store
            .read(|tx| Ok(tx.open_table(TABLE)?.get(1)?.map(|value| value.value())))
            .unwrap();
        assert_eq!(value, Some(2));
    }

    #[test]
    fn a_failed_write_leaves_nothing_behind() {
        let store = Store::in_memory().unwrap();
        let failed: Result<(), _> = store.write(|tx| {
            tx.open_table(TABLE)?.insert(1, 2)?;
            Err(serde_json::from_str::<u8>("x").unwrap_err().into())
        });
        assert!(failed.is_err());
        let table = store.read(|tx| Ok(tx.open_table(TABLE).is_ok())).unwrap();
        assert!(!table);
    }
}
