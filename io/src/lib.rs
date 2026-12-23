//! Limen's hook transport outside Emacs: the hook shim and the holder Emacs runs as its child.
#![forbid(unsafe_code)]

pub mod delivery;
pub mod holder;
pub mod hook;
pub mod journal;
pub mod label;
pub mod origin;
pub mod runtime;
pub mod store;
