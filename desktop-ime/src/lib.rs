//! AgentDeck v1 desktop voice input method.
//!
//! One small native window, one tray icon, one clipboard-backed delivery path.
//! The ASR model runs in a separate `whisper-server` process, so this binary's
//! resident footprint stays in the low megabytes.

pub mod asr;
pub mod audio;
pub mod config;
pub mod correct;
pub mod engine;
pub mod gateway;
pub mod net;
pub mod pipeline;
pub mod protocol;
pub mod state;
pub mod store;
pub mod ui;
pub mod win;
