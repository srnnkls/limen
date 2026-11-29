//! `limen-io serve`: the holder Emacs runs as its child. It journals every hook event,
//! forwards it to Emacs, answers each hook without waiting longer than the deadline, and
//! holds what Emacs answers late for the session's next hook.

use std::collections::HashMap;
use std::fs::{self, File};
use std::io::{self, BufRead, BufReader, Write};
use std::os::unix::net::{UnixListener, UnixStream};
use std::sync::mpsc::{self, Receiver, Sender};
use std::sync::{Arc, Mutex, PoisonError, RwLock};
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use crate::hook::{EventName, HookEvent, HookFrame, SessionKey};
use crate::journal::{EventId, Journal, JournalError};
use crate::protocol::{self, Forward, FromEmacs, Settings};
use crate::runtime::Runtime;
use crate::store::{SqliteStorage, Storage};

/// The exit status of a holder that found another one owning the runtime.
pub const NOT_OWNER: i32 = 3;

/// How many events the journal keeps.
const KEEP: u64 = 10_000;

/// How long a connected hook may take to send its event and acknowledge its answer.
const HOOK_TIMEOUT: Duration = Duration::from_secs(3);

/// A failure that stops the holder.
#[derive(Debug, thiserror::Error)]
pub enum HolderError {
    /// The socket, the lock or a pipe to Emacs failed.
    #[error(transparent)]
    Io(#[from] io::Error),
    /// The journal could not be read or written.
    #[error(transparent)]
    Journal(#[from] JournalError),
    /// The store could not be opened.
    #[error(transparent)]
    Store(#[from] crate::store::StoreError),
    /// Another holder holds the runtime's lock.
    #[error("another holder owns the runtime")]
    NotOwner,
}

struct Pending {
    key: SessionKey,
    status_line: bool,
}

/// The holder's state, shared by the threads serving hooks and Emacs.
pub struct Holder<S> {
    journal: Mutex<Journal<S>>,
    settings: RwLock<Option<Settings>>,
    waiters: Mutex<HashMap<EventId, Sender<String>>>,
    pending: Mutex<HashMap<EventId, Pending>>,
    emacs: Sender<String>,
}

/// One answered hook: its output, and the held texts it delivers once printed.
pub struct Answered {
    /// What the hook prints.
    pub output: String,
    delivery: Option<Delivery>,
}

/// Held texts of one session that an answer carries; never empty.
struct Delivery {
    key: SessionKey,
    held: Vec<EventId>,
}

fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

fn now_ms() -> i64 {
    let elapsed = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default();
    i64::try_from(elapsed.as_millis()).unwrap_or(i64::MAX)
}

impl<S: Storage> Holder<S> {
    /// A holder over `journal` that sends Emacs its frames through `emacs`.
    pub fn new(journal: Journal<S>, emacs: Sender<String>) -> Self {
        Self {
            journal: Mutex::new(journal),
            settings: RwLock::new(None),
            waiters: Mutex::new(HashMap::new()),
            pending: Mutex::new(HashMap::new()),
            emacs,
        }
    }

    fn forward(&self, id: EventId, request: &str, wait: bool) {
        if let Ok(line) = serde_json::to_string(&Forward { id, request, wait }) {
            let _ = self.emacs.send(line);
        }
    }

    /// Journals and forwards `event`, and returns the output for its hook.
    ///
    /// # Errors
    ///
    /// Fails when the journal cannot be written.
    pub fn answer(&self, event: &HookEvent) -> Result<Answered, JournalError> {
        let id = lock(&self.journal).record(event, now_ms(), false)?;
        let request = event.dispatch_request();
        let settings = self
            .settings
            .read()
            .unwrap_or_else(PoisonError::into_inner)
            .clone();
        let Some(settings) = settings else {
            self.forward(id, &request, false);
            return Ok(Answered {
                output: protocol::compose(event.name(), None, &[]),
                delivery: None,
            });
        };
        lock(&self.pending).insert(
            id,
            Pending {
                key: event.key().clone(),
                status_line: event.name() == Some(&EventName::StatusLine),
            },
        );
        let fresh = if event.name().is_some_and(EventName::awaits_emacs) {
            let (sender, receiver) = mpsc::channel();
            lock(&self.waiters).insert(id, sender);
            self.forward(id, &request, true);
            let fresh = receiver.recv_timeout(settings.deadline).ok();
            lock(&self.waiters).remove(&id);
            fresh
        } else {
            self.forward(id, &request, false);
            None
        };
        let held = match event.name() {
            Some(name) if settings.carries_context(event.provider(), name) => {
                lock(&self.journal).held(event.key())?
            }
            _ => Vec::new(),
        };
        let texts: Vec<String> = held.iter().map(|(_, text)| text.clone()).collect();
        let delivery = (!held.is_empty()).then(|| Delivery {
            key: event.key().clone(),
            held: held.into_iter().map(|(id, _)| id).collect(),
        });
        Ok(Answered {
            output: protocol::compose(event.name(), fresh.as_deref(), &texts),
            delivery,
        })
    }

    /// Drops the held texts `answered` carried, once its hook printed them.
    ///
    /// # Errors
    ///
    /// Fails when the journal cannot be written.
    pub fn delivered(&self, answered: &Answered) -> Result<(), JournalError> {
        match &answered.delivery {
            Some(delivery) => lock(&self.journal).release(&delivery.key, &delivery.held),
            None => Ok(()),
        }
    }

    /// Takes in one frame from Emacs.
    ///
    /// # Errors
    ///
    /// Fails when the journal cannot be read or written.
    pub fn from_emacs(&self, frame: FromEmacs) -> Result<(), JournalError> {
        match frame {
            FromEmacs::Hello {
                deadline_ms,
                context_events,
                ..
            } => {
                *self
                    .settings
                    .write()
                    .unwrap_or_else(PoisonError::into_inner) =
                    Some(Settings::new(deadline_ms, context_events));
                let unacknowledged = lock(&self.journal).unacknowledged()?;
                for (id, request) in unacknowledged {
                    self.forward(id, &request, false);
                }
            }
            FromEmacs::Reply { id, response } => {
                let output = protocol::decode_response(&response).unwrap_or_default();
                let waiter = lock(&self.waiters).remove(&id);
                let pending = lock(&self.pending).remove(&id);
                let late = match waiter {
                    Some(waiter) => waiter.send(output).err().map(|error| error.0),
                    None => Some(output),
                };
                if let (Some(output), Some(pending)) = (late, pending)
                    && !pending.status_line
                    && let Some(text) = protocol::context_of(&output)
                {
                    lock(&self.journal).hold(&pending.key, id, &text)?;
                }
                lock(&self.journal).acknowledge(id)?;
            }
        }
        Ok(())
    }

    /// Journals the events hooks spooled in `dir` while no holder ran, as replay.
    ///
    /// # Errors
    ///
    /// Fails when the spool cannot be read or the journal written.
    pub fn replay_spool(&self, dir: &std::path::Path) -> Result<usize, HolderError> {
        let Ok(entries) = fs::read_dir(dir) else {
            return Ok(0);
        };
        let mut files: Vec<_> = entries
            .filter_map(Result::ok)
            .map(|entry| entry.path())
            .filter(|path| {
                path.extension()
                    .is_some_and(|extension| extension == "json")
            })
            .collect();
        files.sort();
        for file in &files {
            if let Some(event) = serde_json::from_slice::<HookFrame>(&fs::read(file)?)
                .ok()
                .and_then(HookEvent::parse)
            {
                lock(&self.journal).record(&event, now_ms(), true)?;
            }
            fs::remove_file(file)?;
        }
        Ok(files.len())
    }

    fn serve_hook(&self, stream: &UnixStream) -> io::Result<()> {
        stream.set_read_timeout(Some(HOOK_TIMEOUT))?;
        stream.set_write_timeout(Some(HOOK_TIMEOUT))?;
        let mut reader = BufReader::new(stream.try_clone()?);
        let mut line = String::new();
        reader.read_line(&mut line)?;
        let frame: HookFrame = serde_json::from_str(&line)?;
        let answered = match HookEvent::parse(frame) {
            Some(event) => self.answer(&event).map_err(io::Error::other)?,
            None => Answered {
                output: String::new(),
                delivery: None,
            },
        };
        let mut writer = stream;
        let reply = serde_json::json!({ "output": answered.output });
        writer.write_all(format!("{reply}\n").as_bytes())?;
        let mut ack = String::new();
        reader.read_line(&mut ack)?;
        if ack.trim() == "ack" {
            self.delivered(&answered).map_err(io::Error::other)?;
        }
        Ok(())
    }
}

fn take_ownership(runtime: &Runtime) -> Result<(File, UnixListener), HolderError> {
    runtime.ensure()?;
    let lock = File::options()
        .create(true)
        .truncate(false)
        .write(true)
        .open(runtime.lock())?;
    if lock.try_lock().is_err() {
        return Err(HolderError::NotOwner);
    }
    let socket = runtime.socket();
    let staging = socket.with_extension(format!("sock.{}", std::process::id()));
    let _ = fs::remove_file(&staging);
    let listener = UnixListener::bind(&staging)?;
    fs::rename(&staging, &socket)?;
    Ok((lock, listener))
}

fn write_to_emacs(frames: &Receiver<String>) {
    let stdout = io::stdout();
    for frame in frames {
        let mut out = stdout.lock();
        if writeln!(out, "{frame}").and_then(|()| out.flush()).is_err() {
            return;
        }
    }
}

/// Serves hooks in `runtime` until Emacs closes the holder's standard input.
///
/// # Errors
///
/// Fails when another holder owns the runtime or the socket or store cannot be opened.
pub fn serve(runtime: &Runtime) -> Result<(), HolderError> {
    let (_lock, listener) = take_ownership(runtime)?;
    let journal = Journal::new(SqliteStorage::open(&runtime.store())?, KEEP);
    let (emacs, frames) = mpsc::channel();
    let holder = Arc::new(Holder::new(journal, emacs));
    holder.replay_spool(&runtime.spool())?;
    thread::spawn(move || write_to_emacs(&frames));
    let accepting = Arc::clone(&holder);
    thread::spawn(move || {
        for stream in listener.incoming().flatten() {
            let holder = Arc::clone(&accepting);
            thread::spawn(move || {
                let _ = holder.serve_hook(&stream);
            });
        }
    });
    for line in io::stdin().lock().lines() {
        let Ok(line) = line else { break };
        match serde_json::from_str::<FromEmacs>(&line) {
            Ok(frame) => holder.from_emacs(frame)?,
            Err(error) => eprintln!("limen-io: unreadable frame from Emacs: {error}"),
        }
    }
    let _ = fs::remove_file(runtime.socket());
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::Holder;
    use crate::hook::{HookEvent, HookFrame, Provider};
    use crate::journal::Journal;
    use crate::protocol::{FromEmacs, context_of};
    use crate::store::MemStorage;
    use base64::Engine;
    use base64::engine::general_purpose::STANDARD;
    use std::collections::HashMap;
    use std::sync::Arc;
    use std::sync::mpsc::{self, Receiver};
    use std::thread;

    fn frame(name: &str) -> HookFrame {
        HookFrame {
            provider: Provider::Claude,
            session: Some("s".into()),
            server: None,
            pane: None,
            cwd: "/work".into(),
            payload: format!(r#"{{"hook_event_name":"{name}"}}"#).into_bytes(),
        }
    }

    fn event(name: &str) -> HookEvent {
        HookEvent::parse(frame(name)).unwrap()
    }

    fn holder(deadline_ms: u64) -> (Arc<Holder<MemStorage>>, Receiver<String>) {
        let (emacs, frames) = mpsc::channel();
        let holder = Arc::new(Holder::new(Journal::new(MemStorage::default(), 100), emacs));
        let context_events = HashMap::from([(
            "claude".to_owned(),
            vec!["UserPromptSubmit".to_owned(), "PostToolUse".to_owned()],
        )]);
        holder
            .from_emacs(FromEmacs::Hello {
                version: 1,
                deadline_ms,
                context_events,
            })
            .unwrap();
        (holder, frames)
    }

    fn reply(event: &str, text: &str) -> String {
        let output = serde_json::json!({
            "hookSpecificOutput": {"hookEventName": event, "additionalContext": text}
        });
        format!("0:{}", STANDARD.encode(output.to_string()))
    }

    fn frame_id(frame: &str) -> u64 {
        serde_json::from_str::<serde_json::Value>(frame).unwrap()["id"]
            .as_u64()
            .unwrap()
    }

    #[test]
    fn a_prompt_gets_the_context_emacs_renders_within_the_deadline() {
        let (holder, frames) = holder(2000);
        let emacs = Arc::clone(&holder);
        let renderer = thread::spawn(move || {
            let id = frame_id(&frames.recv().unwrap());
            emacs
                .from_emacs(FromEmacs::Reply {
                    id,
                    response: reply("UserPromptSubmit", "block"),
                })
                .unwrap();
        });
        let answered = holder.answer(&event("UserPromptSubmit")).unwrap();
        renderer.join().unwrap();
        assert_eq!(context_of(&answered.output).as_deref(), Some("block"));
    }

    #[test]
    fn a_late_render_rides_the_next_hook_that_carries_context() {
        let (holder, frames) = holder(0);
        let answered = holder.answer(&event("UserPromptSubmit")).unwrap();
        assert_eq!(answered.output, "");
        let id = frame_id(&frames.recv().unwrap());
        holder
            .from_emacs(FromEmacs::Reply {
                id,
                response: reply("UserPromptSubmit", "late block"),
            })
            .unwrap();
        let stop = holder.answer(&event("Stop")).unwrap();
        assert_eq!(stop.output, "");
        let next = holder.answer(&event("PostToolUse")).unwrap();
        assert_eq!(context_of(&next.output).as_deref(), Some("late block"));
        holder.delivered(&next).unwrap();
        let after = holder.answer(&event("PostToolUse")).unwrap();
        assert_eq!(after.output, "");
    }

    #[test]
    fn an_unacknowledged_answer_is_offered_again() {
        let (holder, frames) = holder(0);
        holder.answer(&event("PostToolUse")).unwrap();
        let id = frame_id(&frames.recv().unwrap());
        holder
            .from_emacs(FromEmacs::Reply {
                id,
                response: reply("PostToolUse", "notice"),
            })
            .unwrap();
        let first = holder.answer(&event("PostToolUse")).unwrap();
        assert_eq!(context_of(&first.output).as_deref(), Some("notice"));
        let again = holder.answer(&event("PostToolUse")).unwrap();
        assert_eq!(context_of(&again.output).as_deref(), Some("notice"));
    }

    #[test]
    fn events_emacs_never_took_are_forwarded_on_its_next_hello() {
        let (holder, frames) = holder(0);
        holder.answer(&event("Stop")).unwrap();
        let first = frames.recv().unwrap();
        holder
            .from_emacs(FromEmacs::Hello {
                version: 1,
                deadline_ms: 0,
                context_events: HashMap::new(),
            })
            .unwrap();
        assert_eq!(frame_id(&frames.recv().unwrap()), frame_id(&first));
    }

    #[test]
    fn a_status_line_is_answered_without_emacs() {
        let (holder, _frames) = holder(0);
        let answered = holder.answer(&event("StatusLine")).unwrap();
        assert_eq!(answered.output, r#"{"received":true}"#);
    }

    #[test]
    fn replays_the_spool_into_the_journal_without_forwarding() {
        let (holder, frames) = holder(0);
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(
            dir.path().join("1-1.json"),
            serde_json::to_vec(&frame("Stop")).unwrap(),
        )
        .unwrap();
        assert_eq!(holder.replay_spool(dir.path()).unwrap(), 1);
        assert!(frames.try_recv().is_err());
        assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 0);
    }
}
