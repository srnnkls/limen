use std::path::Path;

use rusqlite::{Connection, Transaction, TransactionBehavior, params};

use super::{Pairs, Storage, StoreError, StoreTx};

/// A [`Storage`] in one SQLite table, in WAL mode.
#[derive(Debug)]
pub struct SqliteStorage {
    connection: Connection,
}

/// A transaction over [`SqliteStorage`].
#[derive(Debug)]
pub struct SqliteTx<'s> {
    tx: Transaction<'s>,
    write: bool,
}

impl SqliteStorage {
    /// Opens or creates the store at `path`.
    ///
    /// # Errors
    ///
    /// Fails when SQLite cannot open the file or create the table.
    pub fn open(path: &Path) -> Result<Self, StoreError> {
        Self::over(Connection::open(path)?)
    }

    /// Opens a store that lives in memory only.
    ///
    /// # Errors
    ///
    /// Fails when SQLite cannot create the table.
    pub fn open_in_memory() -> Result<Self, StoreError> {
        Self::over(Connection::open_in_memory()?)
    }

    fn over(connection: Connection) -> Result<Self, StoreError> {
        connection.pragma_update(None, "journal_mode", "WAL")?;
        connection.pragma_update(None, "synchronous", "NORMAL")?;
        connection.execute_batch(
            "CREATE TABLE IF NOT EXISTS kv (k BLOB PRIMARY KEY, v BLOB NOT NULL) WITHOUT ROWID",
        )?;
        Ok(Self { connection })
    }
}

impl Storage for SqliteStorage {
    type Tx<'s> = SqliteTx<'s>;

    fn storage_kind(&self) -> &'static str {
        "sqlite"
    }

    fn transact(&mut self, write: bool) -> Result<SqliteTx<'_>, StoreError> {
        let behavior = if write {
            TransactionBehavior::Immediate
        } else {
            TransactionBehavior::Deferred
        };
        Ok(SqliteTx {
            tx: self.connection.transaction_with_behavior(behavior)?,
            write,
        })
    }
}

impl SqliteTx<'_> {
    fn writable(&self) -> Result<(), StoreError> {
        if self.write {
            Ok(())
        } else {
            Err(StoreError::ReadOnly)
        }
    }
}

impl StoreTx for SqliteTx<'_> {
    fn get(&self, key: &[u8]) -> Result<Option<Vec<u8>>, StoreError> {
        let mut statement = self.tx.prepare_cached("SELECT v FROM kv WHERE k = ?1")?;
        let mut rows = statement.query(params![key])?;
        Ok(match rows.next()? {
            Some(row) => Some(row.get(0)?),
            None => None,
        })
    }

    fn put(&mut self, key: &[u8], value: &[u8]) -> Result<(), StoreError> {
        self.writable()?;
        self.tx
            .prepare_cached("INSERT OR REPLACE INTO kv (k, v) VALUES (?1, ?2)")?
            .execute(params![key, value])?;
        Ok(())
    }

    fn del(&mut self, key: &[u8]) -> Result<(), StoreError> {
        self.writable()?;
        self.tx
            .prepare_cached("DELETE FROM kv WHERE k = ?1")?
            .execute(params![key])?;
        Ok(())
    }

    fn del_range(&mut self, lower: &[u8], upper: &[u8]) -> Result<(), StoreError> {
        self.writable()?;
        self.tx
            .prepare_cached("DELETE FROM kv WHERE k >= ?1 AND k < ?2")?
            .execute(params![lower, upper])?;
        Ok(())
    }

    fn range_scan(&self, lower: &[u8], upper: &[u8]) -> Result<Pairs, StoreError> {
        let mut statement = self
            .tx
            .prepare_cached("SELECT k, v FROM kv WHERE k >= ?1 AND k < ?2 ORDER BY k")?;
        let rows = statement.query_map(params![lower, upper], |row| {
            Ok((row.get::<_, Vec<u8>>(0)?, row.get::<_, Vec<u8>>(1)?))
        })?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    fn commit(self) -> Result<(), StoreError> {
        self.tx.commit()?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::SqliteStorage;
    use crate::store::tests::{exercise, rejects_writes_when_reading};
    use crate::store::{Storage, StoreTx};

    #[test]
    fn behaves_as_a_transactional_ordered_map() {
        exercise(&mut SqliteStorage::open_in_memory().unwrap());
    }

    #[test]
    fn refuses_writes_in_a_read_transaction() {
        rejects_writes_when_reading(&mut SqliteStorage::open_in_memory().unwrap());
    }

    #[test]
    fn keeps_committed_writes_across_reopening() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("io.db");
        let mut storage = SqliteStorage::open(&path).unwrap();
        let mut tx = storage.transact(true).unwrap();
        tx.put(b"k", b"v").unwrap();
        tx.commit().unwrap();
        drop(storage);
        let mut storage = SqliteStorage::open(&path).unwrap();
        let tx = storage.transact(false).unwrap();
        assert_eq!(tx.get(b"k").unwrap().as_deref(), Some(&b"v"[..]));
    }
}
