//! The agent's own hc terminal, labelled with the harness session it runs.

use std::collections::HashMap;
use std::fs;
use std::io::{self, BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::process::Command;
use std::time::Duration;

use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use serde_json::{Map, Value, json};

use crate::hook::model::Provider;
use crate::runtime::Runtime;

/// The longest the label request waits on the hc core.
const LABEL_TIMEOUT: Duration = Duration::from_millis(500);

/// The most ancestors the walk from a hook to its agent visits.
const ANCESTRY_LIMIT: usize = 64;

/// A process as the walk from a hook to its agent sees it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Process {
    /// The parent's pid.
    pub parent: u32,
    /// The name of the executable it runs, without its directory.
    pub name: String,
}

/// The process hc reports in the foreground of a terminal: the terminal's own agent.
#[derive(Clone, Debug, PartialEq, Eq)]
struct Foreground {
    pid: u32,
    name: String,
}

/// An hc terminal and the core socket it lives on.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Terminal {
    /// The hc core's socket path.
    pub socket: String,
    /// The terminal's id on that core.
    pub terminal: String,
}

impl Terminal {
    /// The terminal `HC_TERMINAL_SOCKET` and `HC_TERMINAL_ID` name in `var`.
    fn from_vars(var: impl Fn(&str) -> Option<String>) -> Option<Self> {
        let set = |name: &str| var(name).filter(|value| !value.is_empty());
        Some(Self {
            socket: set("HC_TERMINAL_SOCKET")?,
            terminal: set("HC_TERMINAL_ID")?,
        })
    }

    /// The name of this terminal's record of its last labelled session.
    fn record_name(&self) -> String {
        URL_SAFE_NO_PAD.encode(format!("{}\0{}", self.socket, self.terminal))
    }
}

/// The harness session a hook payload names.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Session {
    /// The harness's session id.
    pub id: String,
    /// The session's transcript path, when the payload names one.
    pub path: Option<String>,
    /// How the session started, when the payload says.
    pub source: Option<String>,
    /// Whether the payload starts the session.
    pub start: bool,
}

impl Session {
    /// The session `payload` names, or none for a payload without one or from a
    /// harness run inside the agent: a Claude subagent or a nested Codex thread.
    #[must_use]
    pub fn read(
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
        let id = text("session_id")?;
        match provider {
            Provider::Claude if text("agent_id").is_some() => return None,
            Provider::Codex
                if var("CODEX_THREAD_ID")
                    .is_some_and(|thread| !thread.is_empty() && thread != id) =>
            {
                return None;
            }
            _ => {}
        }
        let start = text("hook_event_name").as_deref() == Some("SessionStart");
        Some(Self {
            id,
            path: text("transcript_path"),
            source: if start { text("source") } else { None },
            start,
        })
    }
}

/// The `terminal.label` request line that labels `terminal` with `session` of `provider`.
///
/// A missing path or source is sent empty, which removes the previous session's.
#[must_use]
pub fn request(terminal: &str, session: &Session, provider: Provider) -> String {
    let mut labels = Map::new();
    labels.insert("session.id".into(), session.id.clone().into());
    labels.insert(
        "session.path".into(),
        session.path.clone().unwrap_or_default().into(),
    );
    labels.insert(
        "session.source".into(),
        session.source.clone().unwrap_or_default().into(),
    );
    labels.insert("session.agent".into(), provider.name().into());
    let request = json!({
        "jsonrpc": "2.0",
        "id": 1,
        "method": "terminal.label",
        "params": {"terminal": terminal, "labels": labels},
    });
    format!("{request}\n")
}

/// The terminal the agent of this hook runs in.
///
/// A Claude background job runs under the shared daemon, whose environment is that of
/// whichever terminal started it, so its terminal is the one of the interactive
/// session that parked it, read from that process's environment through `env_of`.
pub fn terminal(
    provider: Provider,
    var: impl Fn(&str) -> Option<String>,
    env_of: impl Fn(u32) -> HashMap<String, String>,
) -> Option<Terminal> {
    if parked(provider, &var) {
        let job_dir = var("CLAUDE_JOB_DIR").filter(|dir| !dir.is_empty())?;
        return parking_terminal(Path::new(&job_dir), env_of);
    }
    Terminal::from_vars(var)
}

/// Whether the hook runs in a Claude background job, away from the terminal it labels.
fn parked(provider: Provider, var: impl Fn(&str) -> Option<String>) -> bool {
    provider == Provider::Claude && var("CLAUDE_CODE_SESSION_KIND").as_deref() == Some("bg")
}

/// Whether hook process `hook` runs under `foreground` rather than under an agent it started.
///
/// The walk up from `hook` stops at the first process named like `foreground`: a headless
/// `claude -p` run from inside the terminal's Claude is named alike but is not it.  A walk
/// that `process_of` cannot follow finds no other agent and counts as the terminal's own.
fn runs_under(
    foreground: &Foreground,
    hook: u32,
    process_of: impl Fn(u32) -> Option<Process>,
) -> bool {
    let mut pid = hook;
    for _ in 0..ANCESTRY_LIMIT {
        if pid == foreground.pid {
            return true;
        }
        let Some(process) = process_of(pid) else {
            return true;
        };
        if process.name == foreground.name {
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
#[must_use]
pub fn process(pid: u32) -> Option<Process> {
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

/// The terminal of the interactive Claude session that parked the job in `job_dir`.
fn parking_terminal(
    job_dir: &Path,
    env_of: impl Fn(u32) -> HashMap<String, String>,
) -> Option<Terminal> {
    let job_id = job_dir.file_name()?.to_str()?;
    let sessions = job_dir.parent()?.parent()?.join("sessions");
    fs::read_dir(sessions)
        .ok()?
        .filter_map(Result::ok)
        .map(|entry| entry.path())
        .filter(|path| path.extension().is_some_and(|ext| ext == "json"))
        .filter_map(|path| serde_json::from_slice::<Value>(&fs::read(path).ok()?).ok())
        .filter(|record| {
            record.get("kind").and_then(Value::as_str) == Some("interactive")
                && record.get("parkedJobId").and_then(Value::as_str) == Some(job_id)
        })
        .filter_map(|record| u32::try_from(record.get("pid")?.as_u64()?).ok())
        .find_map(|pid| {
            let env = env_of(pid);
            Terminal::from_vars(|name| env.get(name).cloned())
        })
}

/// The `HC_TERMINAL_*` environment of process `pid`, empty when it cannot be read.
#[must_use]
pub fn process_env(pid: u32) -> HashMap<String, String> {
    let entries: Vec<String> = match fs::read(format!("/proc/{pid}/environ")) {
        Ok(bytes) => String::from_utf8_lossy(&bytes)
            .split('\0')
            .map(str::to_owned)
            .collect(),
        Err(_) => Command::new("ps")
            .args(["eww", "-o", "command=", "-p", &pid.to_string()])
            .output()
            .map(|output| {
                String::from_utf8_lossy(&output.stdout)
                    .split_whitespace()
                    .map(str::to_owned)
                    .collect()
            })
            .unwrap_or_default(),
    };
    entries
        .into_iter()
        .filter(|entry| entry.starts_with("HC_TERMINAL_"))
        .filter_map(|entry| {
            let (name, value) = entry.split_once('=')?;
            Some((name.to_owned(), value.to_owned()))
        })
        .collect()
}

/// Labels the hook's terminal with the session `payload` names, when it names one the
/// terminal does not carry yet, or on every `SessionStart`.  Failures are silent.
///
/// The terminal belongs to its foreground agent: an agent that one started inherits the
/// terminal's environment, and its hooks, found through `process_of`, label nothing.
pub fn update(
    provider: Provider,
    payload: &[u8],
    runtime: &Runtime,
    var: impl Fn(&str) -> Option<String>,
    env_of: impl Fn(u32) -> HashMap<String, String>,
    process_of: impl Fn(u32) -> Option<Process>,
) {
    let Ok(payload) = serde_json::from_slice::<Value>(payload) else {
        return;
    };
    let Some(session) = Session::read(provider, &payload, &var) else {
        return;
    };
    let parked = parked(provider, &var);
    let Some(target) = terminal(provider, &var, env_of) else {
        return;
    };
    let record = runtime.labels().join(target.record_name());
    if !session.start && fs::read_to_string(&record).is_ok_and(|last| last == session.id) {
        return;
    }
    if !parked
        && foreground(&target)
            .is_some_and(|agent| !runs_under(&agent, std::process::id(), &process_of))
    {
        return;
    }
    if call(&target, &request(&target.terminal, &session, provider)).is_ok() {
        let _ = remember(runtime, &record, &session.id);
    }
}

/// The process in the foreground of `target`, or none when hc does not say.
fn foreground(target: &Terminal) -> Option<Foreground> {
    let request = json!({
        "jsonrpc": "2.0",
        "id": 1,
        "method": "terminal.get",
        "params": {"terminal": target.terminal},
    });
    let result = call(target, &format!("{request}\n")).ok()?;
    let foreground = result.get("foreground")?;
    Some(Foreground {
        pid: u32::try_from(foreground.get("pid")?.as_u64()?).ok()?,
        name: foreground.get("name")?.as_str()?.to_owned(),
    })
}

/// Sends the request `line` to the core of `target` and returns its result.
fn call(target: &Terminal, line: &str) -> io::Result<Value> {
    let mut stream = UnixStream::connect(&target.socket)?;
    stream.set_read_timeout(Some(LABEL_TIMEOUT))?;
    stream.set_write_timeout(Some(LABEL_TIMEOUT))?;
    stream.write_all(line.as_bytes())?;
    let mut reply = String::new();
    BufReader::new(stream).read_line(&mut reply)?;
    let mut reply: Value = serde_json::from_str(&reply)?;
    reply
        .get_mut("result")
        .map(Value::take)
        .ok_or_else(|| io::Error::other("hc refused the request"))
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
        Foreground, Process, Session, Terminal, process, request, runs_under, terminal, update,
    };
    use crate::hook::model::Provider;
    use crate::runtime::Runtime;
    use serde_json::{Value, json};
    use std::collections::HashMap;
    use std::io::{BufRead, BufReader, Write};
    use std::os::unix::net::{UnixListener, UnixStream};
    use std::path::Path;
    use std::thread::JoinHandle;

    fn no_env(_: u32) -> HashMap<String, String> {
        HashMap::new()
    }

    fn no_process(_: u32) -> Option<Process> {
        None
    }

    /// An hc core at `socket` that answers `connections` requests, reporting `foreground`
    /// for `terminal.get`, and returns the requests it received.
    fn hc_core(socket: &Path, connections: usize, foreground: Value) -> JoinHandle<Vec<Value>> {
        let listener = UnixListener::bind(socket).unwrap();
        std::thread::spawn(move || {
            let mut received = Vec::new();
            for stream in listener.incoming().take(connections) {
                let mut stream = stream.unwrap();
                let mut line = String::new();
                BufReader::new(&stream).read_line(&mut line).unwrap();
                let request = serde_json::from_str::<Value>(&line).unwrap();
                let result = if request["method"] == "terminal.get" {
                    json!({"foreground": foreground})
                } else {
                    json!({})
                };
                let reply = json!({"jsonrpc": "2.0", "id": 1, "result": result});
                stream.write_all(format!("{reply}\n").as_bytes()).unwrap();
                received.push(request);
            }
            received
        })
    }

    fn hc_vars(socket: &Path) -> impl Fn(&str) -> Option<String> {
        let socket = socket.to_string_lossy().into_owned();
        move |name: &str| match name {
            "HC_TERMINAL_SOCKET" => Some(socket.clone()),
            "HC_TERMINAL_ID" => Some("t2".to_owned()),
            _ => None,
        }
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
        let session = Session::read(Provider::Claude, &start(), |_| None).unwrap();
        let line = request("t4", &session, Provider::Claude);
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
        assert!(!session.start);
        let sent: Value = serde_json::from_str(&request("t1", &session, Provider::Codex)).unwrap();
        let labels = &sent["params"]["labels"];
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
    fn finds_a_background_job_s_terminal_through_the_parking_session() {
        let home = tempfile::tempdir().unwrap();
        let sessions = home.path().join("sessions");
        std::fs::create_dir_all(&sessions).unwrap();
        let job_dir = home.path().join("jobs").join("job-7");
        for (pid, kind, job) in [
            (11, "interactive", "job-6"),
            (12, "bg", "job-7"),
            (13, "interactive", "job-7"),
        ] {
            let record = json!({"pid": pid, "kind": kind, "parkedJobId": job});
            std::fs::write(sessions.join(format!("{pid}.json")), record.to_string()).unwrap();
        }
        let job = job_dir.to_string_lossy().into_owned();
        let var = |name: &str| match name {
            "CLAUDE_CODE_SESSION_KIND" => Some("bg".to_owned()),
            "CLAUDE_JOB_DIR" => Some(job.clone()),
            "HC_TERMINAL_SOCKET" => Some("/daemon.sock".to_owned()),
            "HC_TERMINAL_ID" => Some("t1".to_owned()),
            _ => None,
        };
        let env_of = |pid: u32| {
            let terminal = format!("t{pid}");
            [
                ("HC_TERMINAL_SOCKET", "/hc.sock"),
                ("HC_TERMINAL_ID", terminal.as_str()),
            ]
            .into_iter()
            .map(|(name, value)| (name.to_owned(), value.to_owned()))
            .collect()
        };
        assert_eq!(
            terminal(Provider::Claude, var, env_of),
            Some(Terminal {
                socket: "/hc.sock".into(),
                terminal: "t13".into()
            })
        );
        assert_eq!(terminal(Provider::Claude, var, no_env), None);
        assert_eq!(
            terminal(Provider::Codex, var, no_env),
            Some(Terminal {
                socket: "/daemon.sock".into(),
                terminal: "t1".into()
            })
        );
    }

    #[test]
    fn a_hook_belongs_to_the_nearest_agent_named_like_the_foreground() {
        let foreground = Foreground {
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
        assert!(runs_under(&foreground, 100, tree));
        assert!(!runs_under(&foreground, 200, tree));
        assert!(runs_under(&foreground, 300, tree));
        assert!(runs_under(&foreground, 400, tree));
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
        let own = json!({"pid": std::process::id(), "name": "claude"});
        let core = hc_core(&socket, 6, own);
        let runtime = Runtime::at(dir.path().join("limen"));
        let event = |name: &str, id: &str| {
            json!({"hook_event_name": name, "session_id": id})
                .to_string()
                .into_bytes()
        };
        for payload in [
            start().to_string().into_bytes(),
            event("Stop", "abc-123"),
            start().to_string().into_bytes(),
            event("PreToolUse", "abc-123"),
            event("Stop", "def-456"),
        ] {
            update(
                Provider::Claude,
                &payload,
                &runtime,
                hc_vars(&socket),
                no_env,
                no_process,
            );
        }
        let ids: Vec<_> = core
            .join()
            .unwrap()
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
        let core = hc_core(&socket, 2, json!({"pid": 4_000_000, "name": "claude"}));
        let runtime = Runtime::at(dir.path().join("limen"));
        let hook = std::process::id();
        let nested = move |pid: u32| match pid {
            pid if pid == hook => Some(Process {
                parent: 3_000_000,
                name: "limen-io".into(),
            }),
            3_000_000 => Some(Process {
                parent: 4_000_000,
                name: "claude".into(),
            }),
            _ => None,
        };
        update(
            Provider::Claude,
            &start().to_string().into_bytes(),
            &runtime,
            hc_vars(&socket),
            no_env,
            nested,
        );
        let mut done = UnixStream::connect(&socket).unwrap();
        done.write_all(b"{\"method\":\"done\"}\n").unwrap();
        let mut reply = String::new();
        BufReader::new(done).read_line(&mut reply).unwrap();
        let methods: Vec<_> = core
            .join()
            .unwrap()
            .iter()
            .map(|request| request["method"].clone())
            .collect();
        assert_eq!(methods, ["terminal.get", "done"]);
        assert!(!runtime.labels().exists());
    }
}
