//! MPX Client. No connection, autoplay or configuration as a side effect of loading.
#![deny(unsafe_code)]
pub mod contract;
#[cfg(any(test, all(feature = "apple", target_vendor = "apple")))]
mod cover;
pub mod fixture;
#[cfg(feature = "renderer")]
pub mod frame_sink;
pub mod framing;
pub mod listener;
#[cfg(feature = "renderer")]
pub mod pcm;
pub mod playlist;
pub mod playlist_record;
pub mod queue;
#[cfg(feature = "renderer")]
pub mod renderer;
pub mod search;
#[cfg(feature = "renderer")]
pub mod stream;

#[cfg(all(feature = "apple", target_vendor = "apple"))]
#[allow(unsafe_code)]
mod apple;
