//! Where a hook's agent runs, parsed from the environment the hook inherits.

use std::path::{Path, PathBuf};

use viewing::{JobId, TerminalId};

use crate::hc::Target;

/// The agent a hook runs for.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum Origin {
    /// An agent whose environment is its own.
    Interactive(Place),
    /// A Claude background job, whose environment names another session's place.
    Background(Job),
}

/// Where Limen finds an agent.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum Place {
    /// In the session Limen launched it as, outside hc.
    Session(String),
    /// In an hc terminal.
    Terminal(Target),
    /// In the session Limen launched it as, in an hc terminal.
    SessionTerminal(String, Target),
}

/// A Claude background job and where its machine keeps what is known about it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Job {
    pub(crate) id: JobId,
    /// The socket of the hc core whose terminals may show it.
    pub(crate) socket: String,
    /// The directory of Claude's session records.
    pub(crate) sessions: PathBuf,
}

impl Origin {
    /// Reads `var`, where an empty value counts as unset.
    pub(crate) fn parse(var: impl Fn(&str) -> Option<String>) -> Option<Self> {
        let set = |name: &str| var(name).filter(|value| !value.is_empty());
        let socket = set("HC_TERMINAL_SOCKET");
        if let Some(directory) = set("CLAUDE_JOB_DIR") {
            return Job::parse(Path::new(&directory), socket?).map(Self::Background);
        }
        let terminal = set("HC_TERMINAL_ID").and_then(|id| TerminalId::try_from(id).ok());
        let target = socket
            .zip(terminal)
            .map(|(socket, terminal)| Target { socket, terminal });
        let place = match (set("LIMEN_SESSION"), target) {
            (Some(session), Some(target)) => Place::SessionTerminal(session, target),
            (Some(session), None) => Place::Session(session),
            (None, Some(target)) => Place::Terminal(target),
            (None, None) => return None,
        };
        Some(Self::Interactive(place))
    }
}

impl Place {
    /// The Limen session, when Limen launched the agent.
    pub(crate) fn session(&self) -> Option<&str> {
        match self {
            Self::Session(session) | Self::SessionTerminal(session, _) => Some(session),
            Self::Terminal(_) => None,
        }
    }

    /// The hc terminal, when the agent runs in one.
    pub(crate) fn target(&self) -> Option<&Target> {
        match self {
            Self::Terminal(target) | Self::SessionTerminal(_, target) => Some(target),
            Self::Session(_) => None,
        }
    }
}

impl Job {
    /// Reads `<claude>/jobs/<id>`, whose Claude keeps its records in `<claude>/sessions`.
    fn parse(directory: &Path, socket: String) -> Option<Self> {
        let id = directory.file_name()?.to_str()?.to_owned();
        Some(Self {
            id: JobId::try_from(id).ok()?,
            socket,
            sessions: directory.parent()?.parent()?.join("sessions"),
        })
    }

    /// `terminal` on the job's core.
    pub(crate) fn target(&self, terminal: &TerminalId) -> Target {
        Target {
            socket: self.socket.clone(),
            terminal: terminal.clone(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{Job, Origin, Place};
    use crate::hc::Target;
    use std::path::PathBuf;

    const SOCKET: (&str, &str) = ("HC_TERMINAL_SOCKET", "/hc.sock");
    const TERMINAL: (&str, &str) = ("HC_TERMINAL_ID", "t3");
    const SESSION: (&str, &str) = ("LIMEN_SESSION", "s");

    fn parse(vars: &[(&str, &str)]) -> Option<Origin> {
        Origin::parse(|name| {
            let (_, value) = vars.iter().find(|(set, _)| *set == name)?;
            Some((*value).to_owned())
        })
    }

    #[test]
    fn an_agent_runs_in_its_limen_session_its_terminal_or_both() {
        let target = Target {
            socket: "/hc.sock".into(),
            terminal: "t3".to_owned().try_into().unwrap(),
        };
        let interactive = |place| Some(Origin::Interactive(place));
        assert_eq!(parse(&[SESSION]), interactive(Place::Session("s".into())));
        assert_eq!(
            parse(&[SOCKET, TERMINAL]),
            interactive(Place::Terminal(target.clone()))
        );
        assert_eq!(
            parse(&[SOCKET, TERMINAL, SESSION]),
            interactive(Place::SessionTerminal("s".into(), target))
        );
    }

    #[test]
    fn no_agent_runs_outside_limen_and_hc() {
        assert_eq!(parse(&[]), None);
        assert_eq!(parse(&[TERMINAL]), None);
        assert_eq!(
            parse(&[("LIMEN_SESSION", ""), ("HC_TERMINAL_ID", "")]),
            None
        );
    }

    #[test]
    fn a_background_job_borrows_no_place_from_its_environment() {
        let job = ("CLAUDE_JOB_DIR", "/claude/jobs/3765d2d4");
        assert_eq!(
            parse(&[SOCKET, TERMINAL, SESSION, job]),
            Some(Origin::Background(Job {
                id: "3765d2d4".to_owned().try_into().unwrap(),
                socket: "/hc.sock".into(),
                sessions: PathBuf::from("/claude/sessions"),
            }))
        );
        assert_eq!(parse(&[SESSION, job]), None);
    }
}
