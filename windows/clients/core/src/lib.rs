//! Shared core of the Handsfree Windows and Linux clients.
//!
//! Everything here is OS-neutral and runs on any machine: the wire protocol,
//! the session, the command grammar and event planning, the safety and
//! privacy rules, and fake OS backends. The `handsfree-windows` and
//! `handsfree-linux` crates add the real capture, accessibility and input
//! backends behind the traits in [`backend`].

pub mod app;
pub mod backend;
pub mod consent;
pub mod demonstration;
pub mod disclosure;
pub mod draw;
pub mod fakes;
pub mod history;
pub mod lines;
pub mod live;
pub mod media;
pub mod meetings;
pub mod open;
pub mod owner;
pub mod plan;
pub mod privacy;
pub mod product;
pub use handsfree_protocol as protocol;
pub mod runner;
pub mod safety;
pub mod session;
pub mod settings;
pub mod transport;
pub mod voice;

pub use session::{Client, ClientConfig};
