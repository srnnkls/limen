//! The hc core's protocol: its requests and replies as values, and the one call that carries them.

use std::collections::BTreeMap;
use std::io::{self, BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::time::Duration;

use serde::Deserialize;
use serde_json::{Map, Value, json};
use viewing::{EmptyId, Pid, Program, SessionId, Terminal, TerminalId};

/// The longest a request waits on the core.
const TIMEOUT: Duration = Duration::from_millis(500);

/// The label naming the session a terminal shows; linea looks sessions up by it.
pub(crate) const SESSION_LABEL: &str = "session.id";

/// A terminal on the core at a socket.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Target {
    /// The core's socket path.
    pub socket: String,
    /// The terminal.
    pub terminal: TerminalId,
}

/// A request to a core.
#[derive(Clone, Debug, PartialEq)]
pub(crate) enum Request<'a> {
    /// Every terminal.
    List,
    /// One terminal.
    Get(&'a TerminalId),
    /// Sets labels on a terminal; an empty one is removed.
    Label(&'a TerminalId, Map<String, Value>),
}

impl Request<'_> {
    /// The line that asks it.
    pub(crate) fn encode(&self) -> String {
        let (method, params) = match self {
            Self::List => ("terminal.list", json!({})),
            Self::Get(terminal) => ("terminal.get", json!({"terminal": terminal.as_str()})),
            Self::Label(terminal, labels) => (
                "terminal.label",
                json!({"terminal": terminal.as_str(), "labels": labels}),
            ),
        };
        let request = json!({"jsonrpc": "2.0", "id": 1, "method": method, "params": params});
        format!("{request}\n")
    }
}

/// Why a reply carries no terminals.
#[derive(Debug, thiserror::Error)]
pub(crate) enum InvalidListing {
    #[error("hc listed terminals in an unknown shape: {0}")]
    Shape(#[from] serde_json::Error),
    #[error("hc listed a terminal without an address: {0}")]
    Address(#[from] EmptyId),
}

#[derive(Deserialize)]
struct Listing {
    terminals: Vec<TerminalRecord>,
}

#[derive(Deserialize)]
struct TerminalRecord {
    address: String,
    foreground: Option<ForegroundRecord>,
    #[serde(default)]
    labels: BTreeMap<String, String>,
}

#[derive(Deserialize)]
struct ForegroundRecord {
    pid: u32,
    argv: Vec<String>,
}

impl TryFrom<TerminalRecord> for Terminal {
    type Error = EmptyId;

    fn try_from(mut record: TerminalRecord) -> Result<Self, EmptyId> {
        let session = record.labels.remove(SESSION_LABEL);
        Ok(Self {
            id: record.address.try_into()?,
            program: record
                .foreground
                .map(|program| Program::parse(Pid::from(program.pid), &program.argv)),
            session: session.and_then(|id| SessionId::try_from(id).ok()),
        })
    }
}

/// The terminals in the result of a `List`.
pub(crate) fn listed(result: Value) -> Result<Vec<Terminal>, InvalidListing> {
    let listing: Listing = serde_json::from_value(result)?;
    listing
        .terminals
        .into_iter()
        .map(|record| Terminal::try_from(record).map_err(InvalidListing::from))
        .collect()
}

/// Sends `request` to the core at `socket` and returns its result.
pub(crate) fn call(socket: &str, request: &Request<'_>) -> io::Result<Value> {
    let mut stream = UnixStream::connect(socket)?;
    stream.set_read_timeout(Some(TIMEOUT))?;
    stream.set_write_timeout(Some(TIMEOUT))?;
    stream.write_all(request.encode().as_bytes())?;
    let mut reply = String::new();
    BufReader::new(stream).read_line(&mut reply)?;
    let mut reply: Value = serde_json::from_str(&reply)?;
    reply
        .get_mut("result")
        .map(Value::take)
        .ok_or_else(|| io::Error::other("hc refused the request"))
}

#[cfg(test)]
mod tests {
    use super::{InvalidListing, listed};
    use serde_json::json;
    use viewing::{JobId, Pid, Program};

    #[test]
    fn lists_what_each_terminal_runs_and_names() {
        let terminals = listed(json!({"terminals": [
            {"address": "t1", "foreground": {"pid": 7, "name": "claude",
             "argv": ["claude", "attach", "3765d2d4"]},
             "labels": {"session.id": "3765d2d4-1", "ws": "limen"}},
            {"address": "t2", "foreground": {"pid": 8, "argv": ["zsh"]},
             "labels": {"session.id": ""}},
            {"address": "t3", "foreground": null},
        ]}))
        .unwrap();
        let job = JobId::try_from("3765d2d4".to_owned()).unwrap();
        assert_eq!(terminals[0].program, Some(Program::Attached(job)));
        let session = terminals[0].session.as_ref().unwrap();
        assert_eq!(session.as_str(), "3765d2d4-1");
        assert_eq!(terminals[1].program, Some(Program::Other(Pid::from(8))));
        assert_eq!(terminals[1].session, None);
        assert_eq!(terminals[2].program, None);
    }

    #[test]
    fn refuses_a_listing_it_cannot_read() {
        let nameless = json!({"terminals": [{"address": ""}]});
        assert!(matches!(listed(nameless), Err(InvalidListing::Address(_))));
        assert!(matches!(listed(json!({})), Err(InvalidListing::Shape(_))));
    }
}
