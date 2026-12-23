//! What hc and Claude say about a background job right now.

use std::io;

use viewing::{Pid, Viewing, agent};

use crate::claude;
use crate::hc::{self, Request};
use crate::origin::Job;

/// A background job as seen from outside it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Sighting {
    /// The terminals of its core, and which of them shows it.
    pub(crate) viewing: Viewing,
    /// The process of its agent, when Claude recorded one.
    pub(crate) agent: Option<Pid>,
}

/// Asks hc and Claude about `job`.
pub(crate) fn observe(job: &Job) -> io::Result<Sighting> {
    let listing = hc::call(&job.socket, &Request::List)?;
    let terminals = hc::listed(listing).map_err(io::Error::other)?;
    let claudes = claude::running(&job.sessions);
    Ok(Sighting {
        viewing: Viewing::of(&job.id, terminals, &claudes),
        agent: agent(&job.id, &claudes),
    })
}
