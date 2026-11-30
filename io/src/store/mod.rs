//! Swappable key-value storage with transactions, in the shape of Cozo's storage traits.

mod mem;
mod sqlite;

pub use mem::{MemStorage, MemTx};
pub use sqlite::{SqliteStorage, SqliteTx};

/// A failure of the storage engine.
#[derive(Debug, thiserror::Error)]
pub enum StoreError {
    /// SQLite failed.
    #[error("sqlite: {0}")]
    Sqlite(#[from] rusqlite::Error),
    /// A read transaction was asked to write.
    #[error("write in a read transaction")]
    ReadOnly,
}

/// Key-value pairs in key order.
pub type Pairs = Vec<(Vec<u8>, Vec<u8>)>;

/// A storage engine: an ordered map of byte keys to byte values.
pub trait Storage {
    /// The transaction this engine hands out.
    type Tx<'s>: StoreTx
    where
        Self: 's;

    /// Names the engine.
    fn storage_kind(&self) -> &'static str;

    /// Begins a transaction; writes are accepted only when `write` is true.
    ///
    /// # Errors
    ///
    /// Fails when the engine cannot begin a transaction.
    fn transact(&mut self, write: bool) -> Result<Self::Tx<'_>, StoreError>;
}

/// A transaction over a [`Storage`]; nothing it writes is visible before [`StoreTx::commit`].
pub trait StoreTx {
    /// Returns the value stored under `key`.
    ///
    /// # Errors
    ///
    /// Fails when the engine cannot read.
    fn get(&self, key: &[u8]) -> Result<Option<Vec<u8>>, StoreError>;

    /// Stores `value` under `key`, replacing any previous value.
    ///
    /// # Errors
    ///
    /// Fails in a read transaction or when the engine cannot write.
    fn put(&mut self, key: &[u8], value: &[u8]) -> Result<(), StoreError>;

    /// Removes `key`.
    ///
    /// # Errors
    ///
    /// Fails in a read transaction or when the engine cannot write.
    fn del(&mut self, key: &[u8]) -> Result<(), StoreError>;

    /// Removes every key in `lower..upper`.
    ///
    /// # Errors
    ///
    /// Fails in a read transaction or when the engine cannot write.
    fn del_range(&mut self, lower: &[u8], upper: &[u8]) -> Result<(), StoreError>;

    /// Returns whether `key` is stored.
    ///
    /// # Errors
    ///
    /// Fails when the engine cannot read.
    fn exists(&self, key: &[u8]) -> Result<bool, StoreError> {
        Ok(self.get(key)?.is_some())
    }

    /// Returns the pairs in `lower..upper`, in key order.
    ///
    /// # Errors
    ///
    /// Fails when the engine cannot read.
    fn range_scan(&self, lower: &[u8], upper: &[u8]) -> Result<Pairs, StoreError>;

    /// Makes every write of this transaction visible at once.
    ///
    /// # Errors
    ///
    /// Fails when the engine cannot commit; then nothing is written.
    fn commit(self) -> Result<(), StoreError>;
}

/// Returns the smallest key greater than every key starting with `prefix`.
#[must_use]
pub fn prefix_end(prefix: &[u8]) -> Vec<u8> {
    let mut end = prefix.to_vec();
    while let Some(last) = end.pop() {
        if last < u8::MAX {
            end.push(last + 1);
            return end;
        }
    }
    vec![u8::MAX; prefix.len() + 1]
}

#[cfg(test)]
pub(crate) mod tests {
    use super::{Storage, StoreTx, prefix_end};

    pub(crate) fn exercise(storage: &mut impl Storage) {
        let mut tx = storage.transact(true).unwrap();
        tx.put(b"a/1", b"one").unwrap();
        tx.put(b"a/2", b"two").unwrap();
        tx.put(b"b/1", b"three").unwrap();
        tx.commit().unwrap();

        let tx = storage.transact(false).unwrap();
        assert_eq!(tx.get(b"a/1").unwrap().as_deref(), Some(&b"one"[..]));
        assert!(tx.exists(b"b/1").unwrap());
        assert!(!tx.exists(b"c").unwrap());
        let scanned = tx.range_scan(b"a/", &prefix_end(b"a/")).unwrap();
        assert_eq!(
            scanned,
            vec![
                (b"a/1".to_vec(), b"one".to_vec()),
                (b"a/2".to_vec(), b"two".to_vec())
            ]
        );
        drop(tx);

        let mut tx = storage.transact(true).unwrap();
        tx.put(b"a/1", b"uno").unwrap();
        tx.del(b"b/1").unwrap();
        drop(tx);
        let tx = storage.transact(false).unwrap();
        assert_eq!(tx.get(b"a/1").unwrap().as_deref(), Some(&b"one"[..]));
        assert!(tx.exists(b"b/1").unwrap());
        drop(tx);

        let mut tx = storage.transact(true).unwrap();
        tx.del_range(b"a/", &prefix_end(b"a/")).unwrap();
        tx.commit().unwrap();
        let tx = storage.transact(false).unwrap();
        assert_eq!(
            tx.range_scan(b"a/", &prefix_end(b"a/")).unwrap(),
            Vec::new()
        );
        assert!(tx.exists(b"b/1").unwrap());
    }

    pub(crate) fn rejects_writes_when_reading(storage: &mut impl Storage) {
        let mut tx = storage.transact(false).unwrap();
        assert!(tx.put(b"k", b"v").is_err());
    }

    #[test]
    fn prefix_end_bounds_every_key_with_the_prefix() {
        assert_eq!(prefix_end(b"a/"), b"a0".to_vec());
        assert_eq!(prefix_end(&[1, 0xff]), vec![2]);
        assert_eq!(prefix_end(&[0xff, 0xff]), vec![0xff, 0xff, 0xff]);
    }
}
