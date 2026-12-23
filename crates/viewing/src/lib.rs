//! Which hc terminal shows a Claude background job, and which terminals to relabel to say so.

#![no_std]
#![forbid(unsafe_code)]
#![deny(clippy::wildcard_enum_match_arm)]

extern crate alloc;

use alloc::{string::String, vec::Vec};
use core::{error::Error, fmt};

/// Empty text where an id belongs.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct EmptyId;

impl fmt::Display for EmptyId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("an id is empty")
    }
}

impl Error for EmptyId {}

fn present(text: String) -> Result<String, EmptyId> {
    if text.is_empty() {
        Err(EmptyId)
    } else {
        Ok(text)
    }
}

/// The address hc gives a terminal, such as `t1ff`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TerminalId(String);

impl TerminalId {
    /// The address as hc spells it.
    #[must_use]
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl TryFrom<String> for TerminalId {
    type Error = EmptyId;

    fn try_from(text: String) -> Result<Self, EmptyId> {
        present(text).map(Self)
    }
}

/// A harness's id for one of its sessions.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SessionId(String);

impl SessionId {
    /// The id as the harness spells it.
    #[must_use]
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl TryFrom<String> for SessionId {
    type Error = EmptyId;

    fn try_from(text: String) -> Result<Self, EmptyId> {
        present(text).map(Self)
    }
}

/// Claude's id for a background job.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct JobId(String);

impl TryFrom<String> for JobId {
    type Error = EmptyId;

    fn try_from(text: String) -> Result<Self, EmptyId> {
        present(text).map(Self)
    }
}

/// A process on the machine the terminals run on.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Pid(u32);

impl From<u32> for Pid {
    fn from(pid: u32) -> Self {
        Self(pid)
    }
}

impl From<Pid> for u32 {
    fn from(pid: Pid) -> Self {
        pid.0
    }
}

/// The program in a terminal's foreground.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Program {
    /// `claude attach`, which shows this job.
    Attached(JobId),
    /// Any other program, an interactive Claude included.
    Other(Pid),
}

impl Program {
    /// Reads the program that runs `argv` as `pid`.
    #[must_use]
    pub fn parse(pid: Pid, argv: &[String]) -> Self {
        match argv {
            [_, command, job, ..] if command == "attach" => {
                JobId::try_from(job.clone()).map_or(Self::Other(pid), Self::Attached)
            }
            _ => Self::Other(pid),
        }
    }
}

/// A terminal as hc lists it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Terminal {
    /// Its address.
    pub id: TerminalId,
    /// Its foreground program, when hc sees one.
    pub program: Option<Program>,
    /// The session its label names.
    pub session: Option<SessionId>,
}

impl Terminal {
    fn attached_to(&self, job: &JobId) -> bool {
        match &self.program {
            Some(Program::Attached(shown)) => shown == job,
            Some(Program::Other(_)) | None => false,
        }
    }

    fn parks(&self, job: &JobId, claudes: &[Claude]) -> bool {
        match self.program {
            Some(Program::Other(program)) => claudes.iter().any(|claude| match claude {
                Claude::Parks { pid, job: parked } => *pid == program && parked == job,
                Claude::Runs { .. } => false,
            }),
            Some(Program::Attached(_)) | None => false,
        }
    }
}

/// A running Claude's part in a background job.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Claude {
    /// It is the job's agent.
    Runs {
        /// Its process.
        pid: Pid,
        /// The job.
        job: JobId,
    },
    /// It moved its own session into the job and keeps showing it.
    Parks {
        /// Its process.
        pid: Pid,
        /// The job.
        job: JobId,
    },
}

/// The process of the agent `job` runs, when a Claude says it is that agent.
#[must_use]
pub fn agent(job: &JobId, claudes: &[Claude]) -> Option<Pid> {
    claudes.iter().find_map(|claude| match claude {
        Claude::Runs { pid, job: run } if run == job => Some(*pid),
        Claude::Runs { .. } | Claude::Parks { .. } => None,
    })
}

/// A core's terminals, at most one of them the viewer of a job.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Viewing {
    viewer: Option<Terminal>,
    others: Vec<Terminal>,
}

impl Viewing {
    /// Finds the viewer of `job`: a terminal attached to it, else the Claude that parks it.
    #[must_use]
    pub fn of(job: &JobId, terminals: Vec<Terminal>, claudes: &[Claude]) -> Self {
        let mut others = terminals;
        let viewer = others
            .iter()
            .position(|terminal| terminal.attached_to(job))
            .or_else(|| {
                others
                    .iter()
                    .position(|terminal| terminal.parks(job, claudes))
            })
            .map(|index| others.remove(index));
        Self { viewer, others }
    }

    /// The terminal showing the job.
    #[must_use]
    pub fn viewer(&self) -> Option<&TerminalId> {
        self.viewer.as_ref().map(|terminal| &terminal.id)
    }

    /// The changes after which the viewer alone names the job's session, stale labels first.
    #[must_use]
    pub fn relabel(&self, report: &Report) -> Vec<Relabel> {
        let names = |terminal: &&Terminal| terminal.session.as_ref() == Some(report.session());
        let stale = self.others.iter().filter(names);
        let viewer = self.viewer.iter().filter(|terminal| match report {
            Report::Started(_) => true,
            Report::Continued(_) => !names(terminal),
        });
        stale
            .map(|terminal| Relabel::Clear(terminal.id.clone()))
            .chain(viewer.map(|terminal| Relabel::Set(terminal.id.clone())))
            .collect()
    }
}

/// What a hook reports about the session it runs in.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Report {
    /// The session starts, which renews its label.
    Started(SessionId),
    /// The session goes on.
    Continued(SessionId),
}

impl Report {
    /// The session reported.
    #[must_use]
    pub fn session(&self) -> &SessionId {
        match self {
            Self::Started(session) | Self::Continued(session) => session,
        }
    }
}

/// A change to a terminal's session label.
#[derive(Debug, Clone, PartialEq, Eq)]
#[must_use]
pub enum Relabel {
    /// Names the reported session.
    Set(TerminalId),
    /// Names no session.
    Clear(TerminalId),
}

#[cfg(test)]
mod tests {
    use super::{
        Claude, EmptyId, JobId, Pid, Program, Relabel, Report, SessionId, Terminal, TerminalId,
        Viewing, agent,
    };
    use alloc::{borrow::ToOwned, string::String, vec, vec::Vec};

    fn id<T: TryFrom<String, Error = EmptyId>>(text: &str) -> T {
        T::try_from(text.to_owned()).unwrap()
    }

    fn terminal(address: &str, pid: u32, command: &str, session: &str) -> Terminal {
        let argv: Vec<String> = command.split(' ').map(str::to_owned).collect();
        Terminal {
            id: id(address),
            program: Some(Program::parse(Pid(pid), &argv)),
            session: SessionId::try_from(session.to_owned()).ok(),
        }
    }

    fn core() -> Vec<Terminal> {
        vec![
            terminal("t1", 10, "zsh", ""),
            terminal("t2", 20, "claude --resume attach af18dfad", "af18dfad-1"),
            terminal("t3", 30, "/bin/claude attach 3765d2d4", "af18dfad-1"),
        ]
    }

    fn claudes() -> [Claude; 2] {
        let job: JobId = id("af18dfad");
        [
            Claude::Runs {
                pid: Pid(99),
                job: job.clone(),
            },
            Claude::Parks { pid: Pid(20), job },
        ]
    }

    fn viewing(job: &str) -> Viewing {
        Viewing::of(&id(job), core(), &claudes())
    }

    #[test]
    fn an_id_is_never_empty() {
        assert_eq!(TerminalId::try_from(String::new()), Err(EmptyId));
        assert_eq!(SessionId::try_from(String::new()), Err(EmptyId));
        assert_eq!(JobId::try_from(String::new()), Err(EmptyId));
    }

    #[test]
    fn only_the_attach_command_shows_a_job() {
        let argv = |command: &str| command.split(' ').map(str::to_owned).collect::<Vec<_>>();
        assert_eq!(
            Program::parse(Pid(1), &argv("claude attach 3765d2d4")),
            Program::Attached(id("3765d2d4"))
        );
        for command in [
            "claude",
            "claude attach",
            "claude attach ",
            "claude -p attach x",
        ] {
            assert_eq!(
                Program::parse(Pid(1), &argv(command)),
                Program::Other(Pid(1))
            );
        }
    }

    #[test]
    fn an_attached_terminal_views_a_job_before_the_claude_that_parks_it() {
        assert_eq!(viewing("3765d2d4").viewer(), Some(&id("t3")));
        assert_eq!(viewing("af18dfad").viewer(), Some(&id("t2")));
        let mut both = core();
        both.push(terminal("t4", 40, "claude attach af18dfad", ""));
        let job = id("af18dfad");
        assert_eq!(
            Viewing::of(&job, both, &claudes()).viewer(),
            Some(&id("t4"))
        );
    }

    #[test]
    fn a_job_no_terminal_shows_has_no_viewer() {
        assert_eq!(viewing("09980813").viewer(), None);
        assert_eq!(Viewing::of(&id("af18dfad"), core(), &[]).viewer(), None);
    }

    #[test]
    fn the_agent_of_a_job_runs_it_and_does_not_merely_park_it() {
        assert_eq!(agent(&id("af18dfad"), &claudes()), Some(Pid(99)));
        assert_eq!(agent(&id("3765d2d4"), &claudes()), None);
    }

    #[test]
    fn a_session_leaves_every_terminal_but_its_viewer() {
        let continued = Report::Continued(id("af18dfad-1"));
        let started = Report::Started(id("af18dfad-1"));
        let clear = |address: &str| Relabel::Clear(id(address));
        let set = |address: &str| Relabel::Set(id(address));
        assert_eq!(viewing("af18dfad").relabel(&continued), [clear("t3")]);
        assert_eq!(
            viewing("af18dfad").relabel(&started),
            [clear("t3"), set("t2")]
        );
        assert_eq!(
            viewing("09980813").relabel(&continued),
            [clear("t2"), clear("t3")]
        );
    }

    #[test]
    fn a_viewer_takes_the_label_of_the_session_it_shows() {
        let report = Report::Continued(id("3765d2d4-1"));
        assert_eq!(
            viewing("3765d2d4").relabel(&report),
            [Relabel::Set(id("t3"))]
        );
    }
}
