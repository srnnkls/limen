//! The label on an hc terminal that names the harness session it shows.

use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::process::Command;

use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use serde_json::{Map, Value};
use viewing::{Relabel, Report, SessionId};

use crate::background::Sighting;
use crate::hc::{self, Request, SESSION_LABEL, Target};
use crate::hook::model::Provider;
use crate::origin::Job;
use crate::runtime::Runtime;

/// The most ancestors the walk from a hook to its agent visits.
const ANCESTRY_LIMIT: usize = 64;

/// A process as the walk from a hook to its agent sees it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Process {
    /// The parent's pid.
    pub(crate) parent: u32,
    /// The name of the executable it runs, without its directory.
    pub(crate) name: String,
}

/// The process whose hooks speak for a terminal.
#[derive(Clone, Debug, PartialEq, Eq)]
struct Agent {
    pid: u32,
    name: String,
}

/// The harness session a hook payload names.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Session {
    provider: Provider,
    id: SessionId,
    /// The session's transcript path, when the payload names one.
    path: Option<String>,
    event: Event,
}

/// What a hook payload says happened to its session.
#[derive(Clone, Debug, PartialEq, Eq)]
enum Event {
    /// It started, from the source the payload names.
    Started(Option<String>),
    /// Anything else.
    Continued,
}

impl Session {
    /// The session `payload` names, or none for a payload without one or from a
    /// harness run inside the agent: a Claude subagent or a nested Codex thread.
    pub(crate) fn read(
        provider: Provider,
        payload: &Value,
        var: impl Fn(&str) -> Option<String>,
    ) -> Option<Self> {
        let text = |name: &str| {
            payload
                .get(name)
                .and_then(Value::as_str)
                .filter(|value| !value.is_empty())
                .map(str::to_owned)
        };
        let id = SessionId::try_from(text("session_id")?).ok()?;
        match provider {
            Provider::Claude if text("agent_id").is_some() => return None,
            Provider::Codex
                if var("CODEX_THREAD_ID")
                    .is_some_and(|thread| !thread.is_empty() && thread != id.as_str()) =>
            {
                return None;
            }
            _ => {}
        }
        let event = if text("hook_event_name").as_deref() == Some("SessionStart") {
            Event::Started(text("source"))
        } else {
            Event::Continued
        };
        Some(Self {
            provider,
            id,
            path: text("transcript_path"),
            event,
        })
    }

    fn report(&self) -> Report {
        match self.event {
            Event::Started(_) => Report::Started(self.id.clone()),
            Event::Continued => Report::Continued(self.id.clone()),
        }
    }

    /// The labels that name the session; an empty one removes the previous session's.
    fn labels(&self) -> Map<String, Value> {
        let source = match &self.event {
            Event::Started(source) => source.as_deref(),
            Event::Continued => None,
        };
        labels([
            self.id.as_str(),
            self.path.as_deref().unwrap_or_default(),
            source.unwrap_or_default(),
            self.provider.name(),
        ])
    }
}

fn labels(values: [&str; 4]) -> Map<String, Value> {
    [
        SESSION_LABEL,
        "session.path",
        "session.source",
        "session.agent",
    ]
    .into_iter()
    .zip(values)
    .map(|(name, value)| (name.to_owned(), value.into()))
    .collect()
}

/// The record of the session `target` was last labelled with.
fn record(runtime: &Runtime, target: &Target) -> PathBuf {
    let name = format!("{}\0{}", target.socket, target.terminal.as_str());
    runtime.labels().join(URL_SAFE_NO_PAD.encode(name))
}

/// Whether hook process `hook` runs under `agent` rather than under an agent it started.
///
/// The walk up from `hook` stops at the first process named like `agent`: a headless
/// `claude -p` run from inside the terminal's Claude is named alike but is not it.  A walk
/// that `process_of` cannot follow finds no other agent and counts as the terminal's own.
fn runs_under(agent: &Agent, hook: u32, process_of: impl Fn(u32) -> Option<Process>) -> bool {
    let mut pid = hook;
    for _ in 0..ANCESTRY_LIMIT {
        if pid == agent.pid {
            return true;
        }
        let Some(process) = process_of(pid) else {
            return true;
        };
        if process.name == agent.name {
            return false;
        }
        if process.parent <= 1 || process.parent == pid {
            return true;
        }
        pid = process.parent;
    }
    true
}

/// The parent and executable name of process `pid`, or none when it cannot be read.
pub(crate) fn process(pid: u32) -> Option<Process> {
    if let Ok(stat) = fs::read_to_string(format!("/proc/{pid}/stat")) {
        let (head, tail) = stat.rsplit_once(')')?;
        return Some(Process {
            parent: tail.split_whitespace().nth(1)?.parse().ok()?,
            name: head.split_once('(')?.1.to_owned(),
        });
    }
    let output = Command::new("ps")
        .args(["-o", "ppid=,comm=", "-p", &pid.to_string()])
        .output()
        .ok()?;
    let text = String::from_utf8_lossy(&output.stdout);
    let (parent, command) = text.trim().split_once(char::is_whitespace)?;
    Some(Process {
        parent: parent.parse().ok()?,
        name: Path::new(command.trim())
            .file_name()?
            .to_string_lossy()
            .into_owned(),
    })
}

/// Labels an interactive agent's own terminal, once per session and on every start of one.
pub(crate) fn own(
    target: &Target,
    session: &Session,
    runtime: &Runtime,
    process_of: impl Fn(u32) -> Option<Process>,
) {
    let known = || {
        fs::read_to_string(record(runtime, target)).is_ok_and(|last| last == session.id.as_str())
    };
    if session.event == Event::Continued && known() {
        return;
    }
    if speaks_for(foreground(target), process_of) {
        set(target, session, runtime);
    }
}

/// Moves the label of a background job's session to the terminal that shows the job.
pub(crate) fn follow(
    job: &Job,
    sighting: &Sighting,
    session: &Session,
    runtime: &Runtime,
    process_of: impl Fn(u32) -> Option<Process>,
) {
    let changes = sighting.viewing.relabel(&session.report());
    let agent = || {
        let pid = u32::from(sighting.agent?);
        let name = process_of(pid)?.name;
        Some(Agent { pid, name })
    };
    if changes.is_empty() || !speaks_for(agent(), &process_of) {
        return;
    }
    for change in changes {
        match change {
            Relabel::Set(terminal) => set(&job.target(&terminal), session, runtime),
            Relabel::Clear(terminal) => clear(&job.target(&terminal), runtime),
        }
    }
}

/// Whether this hook is the agent's own; one whose agent is unknown counts as such.
fn speaks_for(agent: Option<Agent>, process_of: impl Fn(u32) -> Option<Process>) -> bool {
    agent.is_none_or(|agent| runs_under(&agent, std::process::id(), process_of))
}

/// The process in the foreground of `target`, or none when hc does not say.
fn foreground(target: &Target) -> Option<Agent> {
    let result = hc::call(&target.socket, &Request::Get(&target.terminal)).ok()?;
    let foreground = result.get("foreground")?;
    Some(Agent {
        pid: u32::try_from(foreground.get("pid")?.as_u64()?).ok()?,
        name: foreground.get("name")?.as_str()?.to_owned(),
    })
}

fn set(target: &Target, session: &Session, runtime: &Runtime) {
    let request = Request::Label(&target.terminal, session.labels());
    if hc::call(&target.socket, &request).is_ok() {
        let _ = remember(runtime, &record(runtime, target), session.id.as_str());
    }
}

fn clear(target: &Target, runtime: &Runtime) {
    let request = Request::Label(&target.terminal, labels([""; 4]));
    if hc::call(&target.socket, &request).is_ok() {
        let _ = fs::remove_file(record(runtime, target));
    }
}

fn remember(runtime: &Runtime, record: &Path, session: &str) -> io::Result<()> {
    runtime.ensure()?;
    fs::create_dir_all(runtime.labels())?;
    let partial = record.with_extension(format!("{}.tmp", std::process::id()));
    fs::write(&partial, session)?;
    fs::rename(partial, record)
}

#[cfg(test)]
mod tests {
    use super::{
        Agent, Event, Process, Session, follow, own, process, record as record_of, remember,
        runs_under,
    };
    use crate::background::observe;
    use crate::hc::{Request, Target};
    use crate::hook::model::Provider;
    use crate::origin::Job;
    use crate::runtime::Runtime;
    use serde_json::{Value, json};
    use std::io::{BufRead, BufReader, Write};
    use std::os::unix::net::{UnixListener, UnixStream};
    use std::path::Path;
    use std::thread::JoinHandle;

    fn no_process(_: u32) -> Option<Process> {
        None
    }

    struct Core(JoinHandle<Vec<Value>>);

    impl Core {
        /// The requests the core received.
        fn finish(self, socket: &Path) -> Vec<Value> {
            let mut done = UnixStream::connect(socket).unwrap();
            done.write_all(b"{\"method\":\"done\"}\n").unwrap();
            self.0.join().unwrap()
        }
    }

    /// An hc core at `socket` that answers every request with `result`.
    fn hc_core(socket: &Path, result: Value) -> Core {
        let listener = UnixListener::bind(socket).unwrap();
        Core(std::thread::spawn(move || {
            let mut received = Vec::new();
            for stream in listener.incoming() {
                let mut stream = stream.unwrap();
                let mut line = String::new();
                BufReader::new(&stream).read_line(&mut line).unwrap();
                let request = serde_json::from_str::<Value>(&line).unwrap();
                if request["method"] == "done" {
                    break;
                }
                let reply = json!({"jsonrpc": "2.0", "id": 1, "result": result});
                stream.write_all(format!("{reply}\n").as_bytes()).unwrap();
                received.push(request);
            }
            received
        }))
    }

    /// This process, run by a `claude` that the `claude` at `agent` started.
    fn nested_in(agent: u32) -> impl Fn(u32) -> Option<Process> {
        let hook = std::process::id();
        move |pid| {
            let (parent, name) = match pid {
                3_000_000 => (agent, "claude"),
                pid if pid == agent => (1, "claude"),
                pid if pid == hook => (3_000_000, "limen-io"),
                _ => return None,
            };
            Some(Process {
                parent,
                name: name.into(),
            })
        }
    }

    fn target(socket: &Path) -> Target {
        Target {
            socket: socket.to_string_lossy().into_owned(),
            terminal: "t2".to_owned().try_into().unwrap(),
        }
    }

    fn session(payload: &Value) -> Session {
        Session::read(Provider::Claude, payload, |_| None).unwrap()
    }

    fn start() -> Value {
        json!({
            "hook_event_name": "SessionStart",
            "session_id": "abc-123",
            "transcript_path": "/tmp/abc-123.jsonl",
            "source": "clear",
        })
    }

    #[test]
    fn requests_the_four_labels_in_one_line() {
        let terminal = "t4".to_owned().try_into().unwrap();
        let line = Request::Label(&terminal, session(&start()).labels()).encode();
        assert!(line.ends_with('\n') && line.matches('\n').count() == 1);
        let sent: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(
            sent,
            json!({
                "jsonrpc": "2.0",
                "id": 1,
                "method": "terminal.label",
                "params": {"terminal": "t4", "labels": {
                    "session.id": "abc-123",
                    "session.path": "/tmp/abc-123.jsonl",
                    "session.source": "clear",
                    "session.agent": "claude",
                }},
            })
        );
    }

    #[test]
    fn clears_a_path_and_source_the_payload_lacks() {
        let payload = json!({"hook_event_name": "Stop", "session_id": "s", "source": "resume"});
        let session = Session::read(Provider::Codex, &payload, |_| None).unwrap();
        assert_eq!(session.event, Event::Continued);
        let labels = session.labels();
        assert_eq!(labels["session.path"], "");
        assert_eq!(labels["session.source"], "");
        assert_eq!(labels["session.agent"], "codex");
    }

    #[test]
    fn reads_no_session_from_a_subagent_or_a_nested_thread() {
        let mut subagent = start();
        subagent["agent_id"] = "a1".into();
        assert_eq!(Session::read(Provider::Claude, &subagent, |_| None), None);
        let thread = |name: &str| (name == "CODEX_THREAD_ID").then(|| "parent".to_owned());
        assert_eq!(Session::read(Provider::Codex, &start(), thread), None);
        assert!(Session::read(Provider::Codex, &start(), |_| Some("abc-123".into())).is_some());
        assert_eq!(
            Session::read(Provider::Pi, &json!({"session_id": ""}), |_| None),
            None
        );
    }

    #[test]
    fn a_hook_belongs_to_the_nearest_agent_of_the_same_name() {
        let agent = Agent {
            pid: 10,
            name: "claude".into(),
        };
        let tree = |pid: u32| {
            let (parent, name) = match pid {
                100 => (50, "limen-io"),
                50 => (10, "sh"),
                200 => (150, "claude"),
                150 => (140, "zsh"),
                140 => (10, "claude"),
                400 => (1, "launchd-child"),
                _ => return None,
            };
            Some(Process {
                parent,
                name: name.into(),
            })
        };
        assert!(runs_under(&agent, 100, tree));
        assert!(!runs_under(&agent, 200, tree));
        assert!(runs_under(&agent, 300, tree));
        assert!(runs_under(&agent, 400, tree));
    }

    #[test]
    fn reads_this_process_s_parent_and_name() {
        let this = process(std::process::id()).unwrap();
        assert_eq!(this.parent, std::os::unix::process::parent_id());
        assert!(!this.name.is_empty() && !this.name.contains('/'));
    }

    #[test]
    fn labels_a_new_session_once_and_every_session_start() {
        let dir = tempfile::tempdir().unwrap();
        let socket = dir.path().join("hc.sock");
        let agent = json!({"pid": std::process::id(), "name": "claude"});
        let core = hc_core(&socket, json!({"foreground": agent}));
        let runtime = Runtime::at(dir.path().join("limen"));
        let event = |name: &str, id: &str| json!({"hook_event_name": name, "session_id": id});
        for payload in [
            start(),
            event("Stop", "abc-123"),
            start(),
            event("PreToolUse", "abc-123"),
            event("Stop", "def-456"),
        ] {
            own(&target(&socket), &session(&payload), &runtime, no_process);
        }
        let ids: Vec<_> = core
            .finish(&socket)
            .iter()
            .filter(|request| request["method"] == "terminal.label")
            .map(|request| request["params"]["labels"]["session.id"].clone())
            .collect();
        assert_eq!(ids, ["abc-123", "abc-123", "def-456"]);
    }

    #[test]
    fn an_agent_the_terminal_s_agent_started_labels_nothing() {
        let dir = tempfile::tempdir().unwrap();
        let socket = dir.path().join("hc.sock");
        let foreground = json!({"pid": 4_000_000, "name": "claude"});
        let core = hc_core(&socket, json!({"foreground": foreground}));
        let runtime = Runtime::at(dir.path().join("limen"));
        let nested = nested_in(4_000_000);
        own(&target(&socket), &session(&start()), &runtime, nested);
        let requests = core.finish(&socket);
        assert_eq!(requests.len(), 1);
        assert_eq!(requests[0]["method"], "terminal.get");
        assert!(!runtime.labels().exists());
    }

    /// Runs one hook of job `3765d2d4`, shown on `t2` while `t1` still carries its label.
    fn report_from_a_job(process_of: impl Fn(u32) -> Option<Process>) -> (Vec<Value>, Vec<bool>) {
        let dir = tempfile::tempdir().unwrap();
        let sessions = dir.path().join("sessions");
        std::fs::create_dir(&sessions).unwrap();
        let record = json!({"pid": 4_000_000, "jobId": "3765d2d4"});
        std::fs::write(sessions.join("4000000.json"), record.to_string()).unwrap();
        let terminals = json!([
            {"address": "t1", "foreground": {"pid": 7, "argv": ["zsh"]},
             "labels": {"session.id": "abc-123"}},
            {"address": "t2", "foreground": {"pid": 8, "argv": ["claude", "attach", "3765d2d4"]}},
        ]);
        let socket = dir.path().join("hc.sock");
        let core = hc_core(&socket, json!({"terminals": terminals}));
        let runtime = Runtime::at(dir.path().join("limen"));
        let job = Job {
            id: "3765d2d4".to_owned().try_into().unwrap(),
            socket: socket.to_string_lossy().into_owned(),
            sessions,
        };
        let on = |terminal: &str| job.target(&terminal.to_owned().try_into().unwrap());
        remember(&runtime, &record_of(&runtime, &on("t1")), "abc-123").unwrap();
        let event = json!({"hook_event_name": "Stop", "session_id": "abc-123"});
        let sighting = observe(&job).unwrap();
        follow(&job, &sighting, &session(&event), &runtime, process_of);
        let recorded = ["t1", "t2"].map(|terminal| record_of(&runtime, &on(terminal)).exists());
        (core.finish(&socket), recorded.to_vec())
    }

    #[test]
    fn a_background_job_s_label_moves_to_the_terminal_showing_it() {
        let (requests, recorded) = report_from_a_job(no_process);
        let labelled: Vec<_> = requests[1..]
            .iter()
            .map(|request| &request["params"])
            .map(|params| (&params["terminal"], &params["labels"]["session.id"]))
            .map(|(terminal, id)| (terminal.as_str().unwrap(), id.as_str().unwrap()))
            .collect();
        assert_eq!(labelled, [("t1", ""), ("t2", "abc-123")]);
        assert_eq!(recorded, [false, true]);
    }

    #[test]
    fn an_agent_a_background_job_started_moves_no_label() {
        let (requests, recorded) = report_from_a_job(nested_in(4_000_000));
        assert_eq!(requests.len(), 1);
        assert_eq!(requests[0]["method"], "terminal.list");
        assert_eq!(recorded, [true, false]);
    }
}
