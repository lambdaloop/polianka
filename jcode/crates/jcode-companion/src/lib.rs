//! `jcode companion`: the per-login helper for desktop-only effects.
//!
//! The harness server and agent runtime stay free of screens, keyboards,
//! microphones and lids. This process runs as the user, inside their graphical
//! session, and handles those on request over a local socket
//! ([`jcode_base::companion_client`]):
//!
//! * `open` / `reveal`: URLs and files with the desktop's own tools.
//! * `spawn_terminal`: new terminal windows in the user's session.
//! * `power_activity`: the macOS/Windows lid-close override while agents work.
//!
//! Test with `justrust test -p jcode-companion`.

pub mod lid_override;
mod server;

pub use server::{Companion, CompanionOptions, run};
