//! MPX Client. No connection, autoplay or configuration as a side effect of loading.
#![deny(unsafe_code)]
pub mod contract;
pub mod fixture;
pub mod listener;
pub mod queue;
#[cfg(feature = "renderer")]
pub mod renderer;
