//! `limen-io serve`: the holder Emacs runs as its child. It journals every hook event,
//! forwards it to Emacs, answers each hook without waiting longer than the deadline, and
//! holds what Emacs answers late for the session's next hook.

use std::collections::HashMap;
use std::fs::{self, File};
use std::io::{self, BufRead, BufReader, Write};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::Path;
use std::sync::mpsc::{self, Receiver, Sender};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, RwLock};
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

pub mod emacs;

use crate::delivery::{
    self,
    model::{Answer, Context, Outgoing, Plan, Route, Settings},
};
use crate::hook::model::{Hook, HookFrame};
use crate::hook::wire::{ACK, ShimAnswer};
use crate::journal::{
    self, KEEP,
    model::{Entry, EventId},
};
use crate::runtime::Runtime;
use crate::store::{Store, StoreError};
use emacs::{Forward, FromEmacs, dispatch_request};

/// The exit status of a holder that found another one owning the runtime.
pub const NOT_OWNER: i32 = 3;

/// How long a connected hook may take to send its event and acknowledge its answer.
const HOOK_TIMEOUT: Duration = Duration::from_secs(3);

/// How long a write may stay undurable.
const FLUSH_EVERY: Duration = Duration::from_millis(100);

/// A failure that stops the holder.
#[derive(Debug, thiserror::Error)]
pub enum HolderError {
    /// The socket, the lock or a pipe to Emacs failed.
    #[error(transparent)]
    Io(#[from] io::Error),
    /// The store could not be opened, read or written.
    #[error(transparent)]
    Store(#[from] StoreError),
    /// Another holder holds the runtime's lock.
    #[error("another holder owns the runtime")]
    NotOwner,
}

/// The holder's state, shared by the threads serving hooks and Emacs.
pub struct Holder {
    store: Store,
    settings: RwLock<Option<Settings>>,
    waiters: Mutex<HashMap<EventId, Sender<Option<Context>>>>,
    emacs: Sender<String>,
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

fn now_ms() -> i64 {
    let elapsed = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default();
    i64::try_from(elapsed.as_millis()).unwrap_or(i64::MAX)
}

impl Holder {
    /// A holder over `store` that sends Emacs its frames through `emacs`.
    ///
    /// # Errors
    ///
    /// Fails when the store cannot create its tables.
    pub fn new(store: Store, emacs: Sender<String>) -> Result<Self, StoreError> {
        store.write(|tx| {
            journal::create(tx)?;
            delivery::create(tx)
        })?;
        Ok(Self {
            store,
            settings: RwLock::new(None),
            waiters: Mutex::new(HashMap::new()),
            emacs,
        })
    }

    fn forward(&self, id: EventId, request: &str, wait: bool) {
        if let Ok(line) = serde_json::to_string(&Forward { id, request, wait }) {
            let _ = self.emacs.send(line);
        }
    }

    /// Waits up to `deadline` for Emacs's context for `id`.
    fn await_context(&self, id: EventId, request: &str, deadline: Duration) -> Option<Context> {
        let (sender, receiver) = mpsc::channel();
        lock(&self.waiters).insert(id, sender);
        self.forward(id, request, true);
        if let Ok(context) = receiver.recv_timeout(deadline) {
            return context;
        }
        lock(&self.waiters).remove(&id);
        receiver.try_recv().ok().flatten()
    }

    /// Journals and forwards `hook`, arriving at `at_ms`, and returns its answer.
    ///
    /// # Errors
    ///
    /// Fails when the store cannot be written.
    pub fn answer(&self, hook: &Hook, at_ms: i64) -> Result<Answer, StoreError> {
        let settings = self
            .settings
            .read()
            .unwrap_or_else(PoisonError::into_inner)
            .clone();
        let plan = Plan::of(settings.as_ref(), hook);
        let outgoing = Outgoing {
            request: dispatch_request(hook.frame()),
            route: Route::of(hook),
        };
        let entry = Entry::of(hook, outgoing.request.clone(), at_ms, false);
        let id = self.store.write(|tx| {
            let id = journal::append(tx, &entry, KEEP)?;
            delivery::enqueue(tx, id, &outgoing)?;
            Ok(id)
        })?;
        let fresh = if let Some(deadline) = plan.wait {
            self.await_context(id, &outgoing.request, deadline)
        } else {
            self.forward(id, &outgoing.request, false);
            None
        };
        let held = if plan.carries_held {
            self.store.read(|tx| delivery::held(tx, hook.key()))?
        } else {
            Vec::new()
        };
        Ok(Answer::compose(hook, fresh.as_ref(), held))
    }

    /// Drops the held texts `answer` carried, once its hook printed them.
    ///
    /// # Errors
    ///
    /// Fails when the store cannot be written.
    pub fn delivered(&self, answer: &Answer) -> Result<(), StoreError> {
        match &answer.delivery {
            Some(carried) => self.store.write(|tx| delivery::release(tx, carried)),
            None => Ok(()),
        }
    }

    /// Takes in one frame from Emacs.
    ///
    /// # Errors
    ///
    /// Fails when the store cannot be read or written.
    pub fn from_emacs(&self, frame: FromEmacs) -> Result<(), StoreError> {
        match frame {
            FromEmacs::Hello(settings) => {
                *self
                    .settings
                    .write()
                    .unwrap_or_else(PoisonError::into_inner) = Some(settings);
                for (id, outgoing) in self.store.read(delivery::queued)? {
                    self.forward(id, &outgoing.request, false);
                }
                Ok(())
            }
            FromEmacs::Reply { id, context } => {
                let late = {
                    let mut waiters = lock(&self.waiters);
                    match waiters.remove(&id) {
                        Some(waiter) => waiter.send(context).err().and_then(|error| error.0),
                        None => context,
                    }
                };
                self.store.write(|tx| delivery::settle(tx, id, late))
            }
        }
    }

    /// Makes every write so far durable.
    ///
    /// # Errors
    ///
    /// Fails when the store cannot commit.
    pub fn flush(&self) -> Result<(), StoreError> {
        self.store.flush()
    }

    /// Journals the events hooks spooled in `dir` while no holder ran, as replay.
    ///
    /// # Errors
    ///
    /// Fails when the spool cannot be read or the store written.
    pub fn replay_spool(&self, dir: &Path, at_ms: i64) -> Result<usize, HolderError> {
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
            if let Some(hook) = serde_json::from_slice::<HookFrame>(&fs::read(file)?)
                .ok()
                .and_then(Hook::parse)
            {
                let entry = Entry::of(&hook, dispatch_request(hook.frame()), at_ms, true);
                self.store.write(|tx| journal::append(tx, &entry, KEEP))?;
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
        let answer = match Hook::parse(frame) {
            Some(hook) => self.answer(&hook, now_ms()).map_err(io::Error::other)?,
            None => Answer::silent(),
        };
        let mut reply = serde_json::to_vec(&ShimAnswer {
            output: answer.output.clone(),
        })?;
        reply.push(b'\n');
        let mut writer = stream;
        writer.write_all(&reply)?;
        let mut ack = String::new();
        reader.read_line(&mut ack)?;
        if ack.trim() == ACK {
            self.delivered(&answer).map_err(io::Error::other)?;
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

fn flush_on_cadence(holder: &Holder) {
    loop {
        thread::sleep(FLUSH_EVERY);
        if let Err(error) = holder.flush() {
            eprintln!("limen-io: cannot flush the store: {error}");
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
    let store = Store::open(&runtime.store())?;
    let (emacs, frames) = mpsc::channel();
    let holder = Arc::new(Holder::new(store, emacs)?);
    holder.replay_spool(&runtime.spool(), now_ms())?;
    thread::spawn(move || write_to_emacs(&frames));
    let flushing = Arc::clone(&holder);
    thread::spawn(move || flush_on_cadence(&flushing));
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
        match FromEmacs::parse(&line) {
            Ok(frame) => holder.from_emacs(frame)?,
            Err(error) => eprintln!("limen-io: unreadable frame from Emacs: {error}"),
        }
    }
    let _ = fs::remove_file(runtime.socket());
    holder.flush()?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::Holder;
    use super::emacs::FromEmacs;
    use crate::delivery::model::Settings;
    use crate::hook::model::{Hook, HookFrame, Provider};
    use crate::journal::model::EventId;
    use crate::store::Store;
    use std::collections::HashMap;
    use std::sync::Arc;
    use std::sync::mpsc::{self, Receiver};
    use std::thread;
    use std::time::Duration;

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

    fn hook(name: &str) -> Hook {
        Hook::parse(frame(name)).unwrap()
    }

    fn hello(deadline_ms: u64) -> FromEmacs {
        FromEmacs::Hello(Settings::new(
            Duration::from_millis(deadline_ms),
            HashMap::from([(
                "claude".to_owned(),
                vec!["UserPromptSubmit".to_owned(), "PostToolUse".to_owned()],
            )]),
        ))
    }

    fn holder(deadline_ms: u64) -> (Arc<Holder>, Receiver<String>) {
        let (emacs, frames) = mpsc::channel();
        let holder = Arc::new(Holder::new(Store::in_memory().unwrap(), emacs).unwrap());
        holder.from_emacs(hello(deadline_ms)).unwrap();
        (holder, frames)
    }

    fn reply(id: EventId, text: &str) -> FromEmacs {
        let output = serde_json::json!({
            "hookSpecificOutput": {"hookEventName": "UserPromptSubmit", "additionalContext": text}
        });
        let line = serde_json::json!({
            "type": "reply",
            "id": id,
            "response": format!("0:{}", base64::Engine::encode(
                &base64::engine::general_purpose::STANDARD,
                output.to_string()
            )),
        });
        FromEmacs::parse(&line.to_string()).unwrap()
    }

    fn frame_id(frame: &str) -> EventId {
        EventId(
            serde_json::from_str::<serde_json::Value>(frame).unwrap()["id"]
                .as_u64()
                .unwrap(),
        )
    }

    fn context_of(output: &str) -> Option<String> {
        let value: serde_json::Value = serde_json::from_str(output).ok()?;
        Some(
            value["hookSpecificOutput"]["additionalContext"]
                .as_str()?
                .to_owned(),
        )
    }

    #[test]
    fn a_prompt_gets_the_context_emacs_renders_within_the_deadline() {
        let (holder, frames) = holder(2000);
        let emacs = Arc::clone(&holder);
        let renderer = thread::spawn(move || {
            let id = frame_id(&frames.recv().unwrap());
            emacs.from_emacs(reply(id, "block")).unwrap();
        });
        let answer = holder.answer(&hook("UserPromptSubmit"), 0).unwrap();
        renderer.join().unwrap();
        assert_eq!(context_of(&answer.output).as_deref(), Some("block"));
    }

    #[test]
    fn a_late_render_rides_the_next_hook_that_carries_context() {
        let (holder, frames) = holder(0);
        let answer = holder.answer(&hook("UserPromptSubmit"), 0).unwrap();
        assert_eq!(answer.output, "");
        let id = frame_id(&frames.recv().unwrap());
        holder.from_emacs(reply(id, "late block")).unwrap();
        let stop = holder.answer(&hook("Stop"), 0).unwrap();
        assert_eq!(stop.output, "");
        let next = holder.answer(&hook("PostToolUse"), 0).unwrap();
        assert_eq!(context_of(&next.output).as_deref(), Some("late block"));
        holder.delivered(&next).unwrap();
        let after = holder.answer(&hook("PostToolUse"), 0).unwrap();
        assert_eq!(after.output, "");
    }

    #[test]
    fn an_unacknowledged_answer_is_offered_again() {
        let (holder, frames) = holder(0);
        holder.answer(&hook("PostToolUse"), 0).unwrap();
        let id = frame_id(&frames.recv().unwrap());
        holder.from_emacs(reply(id, "notice")).unwrap();
        let first = holder.answer(&hook("PostToolUse"), 0).unwrap();
        assert_eq!(context_of(&first.output).as_deref(), Some("notice"));
        let again = holder.answer(&hook("PostToolUse"), 0).unwrap();
        assert_eq!(context_of(&again.output).as_deref(), Some("notice"));
    }

    #[test]
    fn events_emacs_never_took_are_forwarded_on_its_next_hello() {
        let (holder, frames) = holder(0);
        holder.answer(&hook("Stop"), 0).unwrap();
        let first = frames.recv().unwrap();
        holder.from_emacs(hello(0)).unwrap();
        assert_eq!(frame_id(&frames.recv().unwrap()), frame_id(&first));
    }

    #[test]
    fn a_status_line_is_answered_without_emacs() {
        let (holder, _frames) = holder(0);
        let answer = holder.answer(&hook("StatusLine"), 0).unwrap();
        assert_eq!(answer.output, r#"{"received":true}"#);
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
        assert_eq!(holder.replay_spool(dir.path(), 0).unwrap(), 1);
        assert!(frames.try_recv().is_err());
        assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 0);
    }
}
