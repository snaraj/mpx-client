//! A callback is borrowed for one operation, never retained in a handle.
//! Keep only the probed layout and its immutable selection in the caller.
mod flac;

use crate::playlist::{Prepared, Source};
use crate::renderer::{Format, Wave};
use crate::stream::{Channel, RangeReader, Request};
use std::ffi::{CStr, c_char, c_void};
use std::io;
use std::num::NonZeroU64;
use std::sync::Arc;

type Exchange = unsafe extern "C" fn(*mut c_void, u64, u32, *mut u8, u32) -> i32;

#[repr(C)]
#[derive(Clone, Copy, PartialEq, Eq)]
pub struct Binding {
    server: u64,
    bytes: u64,
    library: [u8; 64],
    track: [u8; 64],
    sha256: [u8; 64],
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Layout {
    data_start: u64,
    frames: u64,
    rate: u32,
    channels: u16,
    bits: u16,
    binding: Binding,
}

impl Binding {
    // SAFETY: each non-null pointer denotes a valid NUL-terminated C string.
    unsafe fn copy_from(
        server: u64,
        library: *const c_char,
        track: *const c_char,
        sha256: *const c_char,
        bytes: u64,
    ) -> Option<Self> {
        let copy = |pointer: *const c_char| {
            if pointer.is_null() {
                return None;
            }
            // SAFETY: caller guarantees string validity. Copy before calling out.
            let text = unsafe { CStr::from_ptr(pointer) }.to_bytes();
            let mut field = [0; 64];
            field.get_mut(..text.len())?.copy_from_slice(text);
            Some(field)
        };
        Some(Self {
            server,
            bytes,
            library: copy(library)?,
            track: copy(track)?,
            sha256: copy(sha256)?,
        })
    }

    // SAFETY: callback and context must stay valid until the reader drops,
    // honoring the authenticated single-flight exchange contract in C.
    unsafe fn observer(
        &self,
        context: *mut c_void,
        exchange: Option<Exchange>,
    ) -> Option<Observer<'_>> {
        fn text(field: &[u8]) -> Option<&str> {
            Some(std::str::from_utf8(field).ok()?.trim_end_matches('\0'))
        }

        let track = text(&self.track)?;
        if context.is_null()
            || track.len() != 32
            || !track
                .bytes()
                .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
        {
            return None;
        }
        let detail = Prepared {
            source: Source {
                server: NonZeroU64::new(self.server)?,
                library: text(&self.library)?,
            },
            track,
            sha256: text(&self.sha256)?,
            bytes: self.bytes,
        };
        Some(Observer {
            detail,
            context,
            exchange: exchange?,
        })
    }

    // SAFETY: same single-flight callback and context contract as observer().
    unsafe fn reader(
        &self,
        context: *mut c_void,
        exchange: Option<Exchange>,
    ) -> Option<RangeReader<'_, Observer<'_>>> {
        // SAFETY: callback and context remain valid until reader drop.
        let channel = unsafe { self.observer(context, exchange) }?;
        // Each reader lives only for this call. The native observer owns
        // retirement across calls and must interrupt a pending exchange.
        RangeReader::new(channel.detail, channel)
            .ok()
            .map(|(reader, _)| reader)
    }
}

struct Observer<'a> {
    detail: Prepared<'a>,
    context: *mut c_void,
    exchange: Exchange,
}

impl<'a> Channel<'a> for Observer<'a> {
    fn source(&self) -> Source<'a> {
        self.detail.source
    }

    fn exchange(
        &mut self,
        request: Arc<Request<'a>>,
        frame: &mut [u8],
    ) -> io::Result<(Arc<Request<'a>>, usize)> {
        // SAFETY: callback and context live for the enclosing native call.
        // This one synchronous invocation borrows the entire output buffer.
        let n = unsafe {
            (self.exchange)(
                self.context,
                request.offset,
                request.count,
                frame.as_mut_ptr(),
                frame.len() as u32,
            )
        };
        let written = usize::try_from(n).map_err(|_| io::ErrorKind::ConnectionAborted)?;
        Ok((request, written))
    }

    fn verify(&self, request: &Request<'a>, payload: &[u8]) -> bool {
        // Only a successful authenticated exchange reaches this check. The
        // callback supplies transport integrity. Recheck the exact selection
        // and count, never interpret a trailer as a range checksum.
        request.detail == self.detail && payload.len() == request.count as usize
    }
}

/// # Safety
/// Follow mpx_client.h for string, context, callback and layout lifetimes.
/// The callback may only write the supplied frame and its own context.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mpx_stream_probe(
    server: u64,
    library: *const c_char,
    track: *const c_char,
    sha256: *const c_char,
    bytes: u64,
    context: *mut c_void,
    exchange: Option<Exchange>,
    layout: *mut Layout,
) -> bool {
    if layout.is_null() {
        return false;
    }
    // SAFETY: strings are borrowed, output is exclusive and writable.
    unsafe { layout.write_bytes(0, 1) };
    let Some(binding) = (unsafe { Binding::copy_from(server, library, track, sha256, bytes) })
    else {
        return false;
    };
    // SAFETY: reader and callback both end inside the enclosing probe.
    let Some(reader) = (unsafe { binding.reader(context, exchange) }) else {
        return false;
    };
    let Ok(wave) = Wave::open(io::BufReader::with_capacity(64, reader)) else {
        return false;
    };
    let format = wave.format();
    // SAFETY: caller provides exclusive storage for one layout.
    unsafe {
        layout.write(Layout {
            data_start: wave.data_start(),
            frames: wave.frames(),
            rate: format.sample_rate,
            channels: format.channels,
            bits: format.bits,
            binding,
        });
    }
    true
}

/// # Safety
/// In addition to the probe contract, supply one initialized layout from
/// this observer and exclusive writable storage for capacity bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mpx_stream_read(
    server: u64,
    library: *const c_char,
    track: *const c_char,
    sha256: *const c_char,
    bytes: u64,
    context: *mut c_void,
    exchange: Option<Exchange>,
    layout: *const Layout,
    frame: u64,
    output: *mut u8,
    capacity: u32,
) -> i64 {
    if layout.is_null() || output.is_null() || !(1..=1_048_576).contains(&capacity) {
        return -1;
    }
    // SAFETY: copy layout before calling out, initialize exclusive output
    // storage before constructing a byte slice. Strings are borrowed only.
    let (layout, output, binding) = unsafe {
        let layout = layout.read();
        output.write_bytes(0, capacity as usize);
        let output = std::slice::from_raw_parts_mut(output, capacity as usize);
        (
            layout,
            output,
            Binding::copy_from(server, library, track, sha256, bytes),
        )
    };
    if layout.data_start == 0 || binding != Some(layout.binding) {
        return -1;
    }
    // SAFETY: reader and callback both end inside the enclosing read.
    let Some(reader) = (unsafe { layout.binding.reader(context, exchange) }) else {
        return -1;
    };
    let format = Format {
        sample_rate: layout.rate,
        channels: layout.channels,
        bits: layout.bits,
    };
    let Ok(mut wave) = Wave::resume(
        reader.native(),
        format,
        layout.data_start,
        layout.frames,
        frame,
    ) else {
        return -1;
    };
    match wave.read_frames(output) {
        Ok(n) => n as i64,
        Err(_) => {
            // Read::read_exact can have written earlier ranges. No partial
            // frame or stale prefix may escape a failed multi-range read.
            output.fill(0);
            -1
        }
    }
}
