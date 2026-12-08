//! Delivery: the outbox of events Emacs has not answered, and a mailbox per session of the
//! texts held for its next hook that can carry context.

pub mod model;

use redb::{ReadTransaction, ReadableTable, TableDefinition, WriteTransaction};

use crate::hook::model::SessionKey;
use crate::journal::model::EventId;
use crate::store::StoreError;
use model::{Context, Delivery, Held, Outgoing};

const OUTBOX: TableDefinition<'static, u64, &[u8]> = TableDefinition::new("outbox");
const MAILBOX: TableDefinition<'static, (&[u8], u64), &str> = TableDefinition::new("mailbox");

/// Creates the outbox and mailbox tables.
///
/// # Errors
///
/// Fails when the store cannot write.
pub fn create(tx: &WriteTransaction) -> Result<(), StoreError> {
    tx.open_table(OUTBOX)?;
    tx.open_table(MAILBOX)?;
    Ok(())
}

/// Queues event `id` until Emacs answers it.
///
/// # Errors
///
/// Fails when the store cannot write.
pub fn enqueue(tx: &WriteTransaction, id: EventId, outgoing: &Outgoing) -> Result<(), StoreError> {
    tx.open_table(OUTBOX)?
        .insert(id.0, serde_json::to_vec(outgoing)?.as_slice())?;
    Ok(())
}

/// The events Emacs has not answered yet, oldest first.
///
/// # Errors
///
/// Fails when the store cannot read or a queued event does not parse.
pub fn queued(tx: &ReadTransaction) -> Result<Vec<(EventId, Outgoing)>, StoreError> {
    let outbox = tx.open_table(OUTBOX)?;
    let mut queued = Vec::new();
    for row in outbox.iter()? {
        let (id, bytes) = row?;
        queued.push((EventId(id.value()), serde_json::from_slice(bytes.value())?));
    }
    Ok(queued)
}

/// Takes event `id` off the outbox and sends `late`, the context no hook waited for, on
/// its route.
///
/// # Errors
///
/// Fails when the store cannot write or the queued event does not parse.
pub fn settle(tx: &WriteTransaction, id: EventId, late: Option<Context>) -> Result<(), StoreError> {
    let outgoing: Outgoing = {
        let mut outbox = tx.open_table(OUTBOX)?;
        let Some(bytes) = outbox.remove(id.0)? else {
            return Ok(());
        };
        serde_json::from_slice(bytes.value())?
    };
    if let Some((key, context)) = outgoing.route.deliver(late) {
        tx.open_table(MAILBOX)?
            .insert((key.to_bytes().as_slice(), id.0), context.as_str())?;
    }
    Ok(())
}

/// The texts held for `key`, oldest first.
///
/// # Errors
///
/// Fails when the store cannot read.
pub fn held(tx: &ReadTransaction, key: &SessionKey) -> Result<Vec<Held>, StoreError> {
    let key = key.to_bytes();
    let mailbox = tx.open_table(MAILBOX)?;
    let mut held = Vec::new();
    for row in mailbox.range((key.as_slice(), 0)..=(key.as_slice(), u64::MAX))? {
        let (stored, text) = row?;
        if let Some(context) = Context::new(text.value().to_owned()) {
            held.push(Held {
                id: EventId(stored.value().1),
                context,
            });
        }
    }
    Ok(held)
}

/// Drops the held texts `delivery` carried, once its hook printed them.
///
/// # Errors
///
/// Fails when the store cannot write.
pub fn release(tx: &WriteTransaction, delivery: &Delivery) -> Result<(), StoreError> {
    let key = delivery.key.to_bytes();
    let mut mailbox = tx.open_table(MAILBOX)?;
    for id in &delivery.ids {
        mailbox.remove((key.as_slice(), id.0))?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::model::{Context, Delivery, Outgoing, Route};
    use super::{create, enqueue, held, queued, release, settle};
    use crate::hook::model::SessionKey;
    use crate::journal::model::EventId;
    use crate::store::Store;

    fn outgoing(name: &str, route: Route) -> Outgoing {
        Outgoing {
            request: format!("req-{name}"),
            route,
        }
    }

    fn session(id: &str) -> SessionKey {
        SessionKey::Session(id.into())
    }

    fn context(text: &str) -> Option<Context> {
        Context::new(text.into())
    }

    fn delivery() -> Store {
        let store = Store::in_memory().unwrap();
        store.write(create).unwrap();
        store
    }

    #[test]
    fn queues_forwarded_events_until_emacs_answers() {
        let store = delivery();
        let queued_event = outgoing("Stop", Route::Hold(session("s")));
        store
            .write(|tx| enqueue(tx, EventId(4), &queued_event))
            .unwrap();
        assert_eq!(
            store.read(queued).unwrap(),
            vec![(EventId(4), queued_event)]
        );
        store.write(|tx| settle(tx, EventId(4), None)).unwrap();
        assert_eq!(store.read(queued).unwrap(), vec![]);
        assert_eq!(store.read(|tx| held(tx, &session("s"))).unwrap(), vec![]);
    }

    #[test]
    fn a_late_answer_waits_in_its_sessions_mailbox_until_released() {
        let store = delivery();
        let routes = [
            (1, Route::Hold(session("s")), "first"),
            (2, Route::Hold(session("s")), "second"),
            (3, Route::Hold(session("t")), "theirs"),
            (4, Route::Drop, "dropped"),
        ];
        for (id, route, _) in &routes {
            store
                .write(|tx| enqueue(tx, EventId(*id), &outgoing("e", route.clone())))
                .unwrap();
        }
        for (id, _, text) in routes.iter().rev() {
            store
                .write(|tx| settle(tx, EventId(*id), context(text)))
                .unwrap();
        }
        let mine = store.read(|tx| held(tx, &session("s"))).unwrap();
        let ids: Vec<EventId> = mine.iter().map(|held| held.id).collect();
        assert_eq!(ids, vec![EventId(1), EventId(2)]);
        store
            .write(|tx| {
                release(
                    tx,
                    &Delivery {
                        key: session("s"),
                        ids: vec![EventId(1)],
                    },
                )
            })
            .unwrap();
        let mine = store.read(|tx| held(tx, &session("s"))).unwrap();
        assert_eq!(mine.len(), 1);
        assert_eq!(mine[0].context.as_str(), "second");
        assert_eq!(store.read(|tx| held(tx, &session("t"))).unwrap().len(), 1);
    }
}
