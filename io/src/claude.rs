//! Claude Code's records of its running sessions.

use std::fs;
use std::path::Path;

use serde::Deserialize;
use viewing::{Claude, JobId, Pid};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SessionRecord {
    pid: u32,
    job_id: Option<String>,
    parked_job_id: Option<String>,
}

/// The parts the Claude that wrote `record` has in background jobs.
fn parse(record: &[u8]) -> Vec<Claude> {
    let Ok(record) = serde_json::from_slice::<SessionRecord>(record) else {
        return Vec::new();
    };
    let pid = Pid::from(record.pid);
    let job = |id: Option<String>| id.and_then(|id| JobId::try_from(id).ok());
    let runs = job(record.job_id).map(|job| Claude::Runs { pid, job });
    let parks = job(record.parked_job_id).map(|job| Claude::Parks { pid, job });
    runs.into_iter().chain(parks).collect()
}

/// The running Claudes with a part in a background job, per their records in `sessions`.
pub(crate) fn running(sessions: &Path) -> Vec<Claude> {
    fs::read_dir(sessions)
        .into_iter()
        .flatten()
        .filter_map(|entry| fs::read(entry.ok()?.path()).ok())
        .flat_map(|record| parse(&record))
        .collect()
}

#[cfg(test)]
mod tests {
    use super::{parse, running};
    use std::path::Path;
    use viewing::{Claude, JobId, Pid};

    #[test]
    fn a_claude_runs_a_job_or_parks_one() {
        let job = JobId::try_from("af18dfad".to_owned()).unwrap();
        let pid = Pid::from(32179);
        assert_eq!(
            parse(br#"{"pid": 32179, "kind": "bg", "jobId": "af18dfad"}"#),
            [Claude::Runs {
                pid,
                job: job.clone()
            }]
        );
        assert_eq!(
            parse(br#"{"pid": 32179, "jobId": null, "parkedJobId": "af18dfad"}"#),
            [Claude::Parks { pid, job }]
        );
        assert_eq!(parse(br#"{"pid": 1, "kind": "interactive"}"#), []);
        assert_eq!(parse(b"not json"), []);
    }

    #[test]
    fn no_claude_runs_without_records() {
        assert_eq!(running(Path::new("/no/such/sessions")), []);
    }
}
