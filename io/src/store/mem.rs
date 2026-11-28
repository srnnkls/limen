use std::collections::BTreeMap;

use super::{Pairs, Storage, StoreError, StoreTx};

/// An in-memory [`Storage`], for tests and for running without a file.
#[derive(Debug, Default)]
pub struct MemStorage {
    map: BTreeMap<Vec<u8>, Vec<u8>>,
}

/// A transaction over [`MemStorage`]: reads see its own staged writes.
#[derive(Debug)]
pub struct MemTx<'s> {
    map: &'s mut BTreeMap<Vec<u8>, Vec<u8>>,
    staged: BTreeMap<Vec<u8>, Option<Vec<u8>>>,
    write: bool,
}

impl Storage for MemStorage {
    type Tx<'s> = MemTx<'s>;

    fn storage_kind(&self) -> &'static str {
        "mem"
    }

    fn transact(&mut self, write: bool) -> Result<MemTx<'_>, StoreError> {
        Ok(MemTx {
            map: &mut self.map,
            staged: BTreeMap::new(),
            write,
        })
    }
}

impl MemTx<'_> {
    fn writable(&self) -> Result<(), StoreError> {
        if self.write {
            Ok(())
        } else {
            Err(StoreError::ReadOnly)
        }
    }
}

impl StoreTx for MemTx<'_> {
    fn get(&self, key: &[u8]) -> Result<Option<Vec<u8>>, StoreError> {
        Ok(match self.staged.get(key) {
            Some(staged) => staged.clone(),
            None => self.map.get(key).cloned(),
        })
    }

    fn put(&mut self, key: &[u8], value: &[u8]) -> Result<(), StoreError> {
        self.writable()?;
        self.staged.insert(key.to_vec(), Some(value.to_vec()));
        Ok(())
    }

    fn del(&mut self, key: &[u8]) -> Result<(), StoreError> {
        self.writable()?;
        self.staged.insert(key.to_vec(), None);
        Ok(())
    }

    fn del_range(&mut self, lower: &[u8], upper: &[u8]) -> Result<(), StoreError> {
        self.writable()?;
        for (key, _) in self.range_scan(lower, upper)? {
            self.staged.insert(key, None);
        }
        Ok(())
    }

    fn range_scan(&self, lower: &[u8], upper: &[u8]) -> Result<Pairs, StoreError> {
        let mut merged: BTreeMap<Vec<u8>, Option<Vec<u8>>> = self
            .map
            .range(lower.to_vec()..upper.to_vec())
            .map(|(key, value)| (key.clone(), Some(value.clone())))
            .collect();
        for (key, value) in self.staged.range(lower.to_vec()..upper.to_vec()) {
            merged.insert(key.clone(), value.clone());
        }
        Ok(merged
            .into_iter()
            .filter_map(|(key, value)| value.map(|value| (key, value)))
            .collect())
    }

    fn commit(self) -> Result<(), StoreError> {
        for (key, value) in self.staged {
            match value {
                Some(value) => self.map.insert(key, value),
                None => self.map.remove(&key),
            };
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::MemStorage;
    use crate::store::tests::{exercise, rejects_writes_when_reading};

    #[test]
    fn behaves_as_a_transactional_ordered_map() {
        exercise(&mut MemStorage::default());
    }

    #[test]
    fn refuses_writes_in_a_read_transaction() {
        rejects_writes_when_reading(&mut MemStorage::default());
    }
}
