//! Where a hook's agent runs: its Limen session and the hc terminal showing it.

use hc_terminal::{Agent, Terminal};

/// The place a hook came from.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Origin {
    /// `LIMEN_SESSION`, for a session Limen launched.
    pub session: Option<String>,
    /// The hc terminal showing the agent.
    pub terminal: Option<Terminal>,
    /// Whether the agent is a Claude background job, away from the terminal showing it.
    pub background: bool,
}

impl Origin {
    /// Reads `var`; a background job's `LIMEN_SESSION` is another session's.
    pub fn read(var: impl Fn(&str) -> Option<String>) -> Option<Self> {
        let set = |name: &str| var(name).filter(|value| !value.is_empty());
        let job_dir = set("CLAUDE_JOB_DIR");
        let background = job_dir.is_some();
        let agent = Agent::from_env(set("HC_TERMINAL_SOCKET"), set("HC_TERMINAL_ID"), job_dir);
        let origin = Self {
            session: set("LIMEN_SESSION").filter(|_| !background),
            terminal: agent.and_then(|agent| agent.terminal()),
            background,
        };
        (origin.session.is_some() || origin.terminal.is_some()).then_some(origin)
    }
}

#[cfg(test)]
mod tests {
    use super::Origin;
    use hc_terminal::Terminal;

    fn read(vars: &[(&str, &str)]) -> Option<Origin> {
        Origin::read(|name| {
            let (_, value) = vars.iter().find(|(set, _)| *set == name)?;
            Some((*value).to_owned())
        })
    }

    #[test]
    fn an_agent_runs_in_its_limen_session_and_its_terminal() {
        let hc = [("HC_TERMINAL_SOCKET", "/hc.sock"), ("HC_TERMINAL_ID", "t3")];
        let shown = Terminal {
            socket: "/hc.sock".into(),
            id: "t3".into(),
        };
        let origin = read(&[hc[0], hc[1], ("LIMEN_SESSION", "s")]).unwrap();
        assert_eq!(origin.session.as_deref(), Some("s"));
        assert_eq!(origin.terminal, Some(shown.clone()));
        assert_eq!(read(&hc).unwrap().terminal, Some(shown));
        assert_eq!(read(&[("LIMEN_SESSION", "s")]).unwrap().terminal, None);
    }

    #[test]
    fn no_agent_runs_outside_limen_and_hc() {
        assert_eq!(read(&[]), None);
        assert_eq!(read(&[("LIMEN_SESSION", ""), ("HC_TERMINAL_ID", "")]), None);
    }

    #[test]
    fn a_background_job_shown_nowhere_borrows_no_other_session() {
        let inherited = [
            ("LIMEN_SESSION", "s"),
            ("HC_TERMINAL_SOCKET", "/no/such.sock"),
            ("HC_TERMINAL_ID", "t3"),
            ("CLAUDE_JOB_DIR", "/claude/jobs/3765d2d4"),
        ];
        assert_eq!(read(&inherited), None);
    }
}
