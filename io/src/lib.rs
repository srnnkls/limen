//! Limen's hook transport outside Emacs: the hook shim and the holder Emacs runs as its child.
#![forbid(unsafe_code)]

mod background;
mod claude;
pub mod delivery;
pub mod hc;
pub mod holder;
pub mod hook;
pub mod journal;
mod label;
mod origin;
pub mod runtime;
pub mod store;
