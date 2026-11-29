//! Limen's hook transport outside Emacs: the hook shim and the holder Emacs runs as its child.
#![forbid(unsafe_code)]

pub mod holder;
pub mod hook;
pub mod journal;
pub mod protocol;
pub mod runtime;
pub mod shim;
pub mod store;
