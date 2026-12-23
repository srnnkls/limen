//! `limen-io hook`: hand one hook event to the holder and print what it answers.

pub mod model;
pub mod wire;

use std::fs;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use crate::background;
use crate::hc::Target;
use crate::label::{self, Session};
use crate::origin::{Origin, Place};
use crate::runtime::Runtime;
use model::{Hook, HookFrame, Provider};
use wire::{ACK, ShimAnswer};

/// The longest a hook waits for the holder's answer.
const ANSWER_TIMEOUT: Duration = Duration::from_secs(2);

/// Runs the hook for `provider`, reading the payload from `input` and printing to `output`.
///
/// Every failure ends the hook silently: the agent never waits on, or fails through, Limen.
pub fn run(
    provider: Provider,
    input: impl Read,
    output: impl Write,
    cwd: &Path,
    var: impl Fn(&str) -> Option<String>,
) {
    let Some(origin) = Origin::parse(&var) else {
        return;
    };
    let mut payload = Vec::new();
    if input.take(64 << 20).read_to_end(&mut payload).is_err() {
        return;
    }
    let runtime = Runtime::from_env(&var);
    let session = serde_json::from_slice(&payload)
        .ok()
        .and_then(|payload| Session::read(provider, &payload, &var));
    let place = match origin {
        Origin::Interactive(place) => {
            if let (Some(target), Some(session)) = (place.target(), &session) {
                label::own(target, session, &runtime, label::process);
            }
            place
        }
        Origin::Background(job) => {
            let Ok(sighting) = background::observe(&job) else {
                return;
            };
            if let Some(session) = &session {
                label::follow(&job, &sighting, session, &runtime, label::process);
            }
            let Some(viewer) = sighting.viewing.viewer() else {
                return;
            };
            Place::Terminal(job.target(viewer))
        }
    };
    let target = place.target();
    let frame = HookFrame {
        provider,
        session: place.session().map(str::to_owned),
        server: target.map(|target| target.socket.clone()),
        pane: target.map(|target| target.terminal.as_str().to_owned()),
        cwd: cwd.to_string_lossy().into_owned(),
        payload,
    };
    let Some(hook) = Hook::parse(frame) else {
        return;
    };
    let _ = deliver(&runtime, hook.frame(), output);
}

/// The hc terminal showing the agent whose environment `var` reads.
pub fn terminal(var: impl Fn(&str) -> Option<String>) -> Option<Target> {
    match Origin::parse(var)? {
        Origin::Interactive(place) => place.target().cloned(),
        Origin::Background(job) => {
            let sighting = background::observe(&job).ok()?;
            sighting.viewing.viewer().map(|viewer| job.target(viewer))
        }
    }
}

fn deliver(runtime: &Runtime, event: &HookFrame, mut output: impl Write) -> io::Result<()> {
    let socket = runtime.socket();
    let mut stream = match UnixStream::connect(&socket) {
        Ok(stream) => stream,
        Err(_) if socket.exists() => return spool(runtime, event),
        Err(error) => return Err(error),
    };
    stream.set_read_timeout(Some(ANSWER_TIMEOUT))?;
    stream.set_write_timeout(Some(ANSWER_TIMEOUT))?;
    let mut line = serde_json::to_vec(event)?;
    line.push(b'\n');
    stream.write_all(&line)?;
    let mut reader = BufReader::new(stream.try_clone()?);
    let mut answer = String::new();
    reader.read_line(&mut answer)?;
    let answer: ShimAnswer = serde_json::from_str(&answer)?;
    if !answer.output.is_empty() {
        writeln!(output, "{}", answer.output)?;
    }
    output.flush()?;
    stream.write_all(format!("{ACK}\n").as_bytes())
}

/// Leaves `event` where the next holder replays it from.
fn spool(runtime: &Runtime, event: &HookFrame) -> io::Result<()> {
    let dir = runtime.spool();
    fs::create_dir_all(&dir)?;
    let stamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    let name = format!("{stamp:020}-{}", std::process::id());
    let partial = dir.join(format!(".{name}"));
    fs::write(&partial, serde_json::to_vec(event)?)?;
    fs::rename(partial, dir.join(format!("{name}.json")))
}

#[cfg(test)]
mod tests {
    use super::run;
    use crate::hook::model::Provider;
    use crate::runtime::Runtime;
    use std::path::Path;

    #[test]
    fn prints_nothing_and_spools_when_the_holder_died() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("limen");
        let runtime = Runtime::at(root.clone());
        runtime.ensure().unwrap();
        std::fs::write(runtime.socket(), b"").unwrap();
        let root = root.to_string_lossy().into_owned();
        let var = move |name: &str| match name {
            "LIMEN_SESSION" => Some("s".into()),
            "LIMEN_RUNTIME_DIR" => Some(root.clone()),
            _ => None,
        };
        let mut output = Vec::new();
        run(
            Provider::Claude,
            &br#"{"hook_event_name":"Stop"}"#[..],
            &mut output,
            Path::new("/work"),
            var,
        );
        assert_eq!(output, b"");
        let spooled: Vec<_> = std::fs::read_dir(runtime.spool()).unwrap().collect();
        assert_eq!(spooled.len(), 1);
    }

    #[test]
    fn neither_spools_nor_prints_while_no_holder_ever_ran() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().to_string_lossy().into_owned();
        let var = move |name: &str| match name {
            "LIMEN_SESSION" => Some("s".into()),
            "LIMEN_RUNTIME_DIR" => Some(root.clone()),
            _ => None,
        };
        let mut output = Vec::new();
        run(
            Provider::Claude,
            &b"{}"[..],
            &mut output,
            Path::new("/"),
            var,
        );
        assert_eq!(output, b"");
        assert!(!dir.path().join("spool").exists());
    }
}
