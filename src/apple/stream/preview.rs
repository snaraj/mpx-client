//! An explicitly selected, immutable local file. No observer or range exchange.
use super::{Binding, Consume, FlacLayout, Live, c_void, mpx_stream_flac_available};

const LOCAL: Binding = Binding {
    server: 0,
    bytes: 0,
    library: [0; 64],
    track: [0; 64],
    sha256: [0; 64],
};

fn valid_input(bytes: *const u8, length: u32) -> bool {
    mpx_stream_flac_available() && !bytes.is_null() && (1..=32 << 20).contains(&length)
}

/// # Safety
/// Borrow length immutable bytes until return. Supply one disjoint, exclusive
/// and aligned output layout. The caller retains the selected file for decode.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mpx_preview_flac_probe(
    bytes: *const u8,
    length: u32,
    layout: *mut FlacLayout,
) -> bool {
    if layout.is_null() || !layout.is_aligned() {
        return false;
    }
    // SAFETY: one exclusive, writable output for this call.
    unsafe { layout.write_bytes(0, 1) };
    if !valid_input(bytes, length) {
        return false;
    }
    // SAFETY: the caller keeps the bounded input readable and immutable.
    let data = unsafe { std::slice::from_raw_parts(bytes, length as usize) };
    let Some(found) = probe(data) else {
        return false;
    };
    // SAFETY: same exclusive storage as above.
    unsafe { layout.write(found) };
    true
}

/// # Safety
/// Supply the same immutable bytes and initialized layout as the probe.
/// Keep context and callbacks valid until return. Follow the synchronous
/// PCM lifetime and cancellation contract in mpx_client.h.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mpx_preview_flac_decode(
    bytes: *const u8,
    length: u32,
    layout: *const FlacLayout,
    start_frame: u64,
    context: *mut c_void,
    live: Option<Live>,
    consume: Option<Consume>,
) -> bool {
    if !valid_input(bytes, length) || layout.is_null() || !layout.is_aligned() || context.is_null()
    {
        return false;
    }
    let (Some(live), Some(consume)) = (live, consume) else {
        return false;
    };
    // SAFETY: copy the initialized, aligned layout before calling out.
    let layout = unsafe { layout.read() };
    if layout.binding != LOCAL || !layout.supported() || start_frame >= layout.frames {
        return false;
    }
    // SAFETY: immutable input remains valid across all synchronous callbacks.
    let data = unsafe { std::slice::from_raw_parts(bytes, length as usize) };
    decode(
        data,
        layout,
        start_frame,
        // SAFETY: live context borrowed only for the duration of decode.
        || unsafe { live(context) },
        |frame, pcm, frames| {
            // SAFETY: the complete block is borrowed for this callback only.
            unsafe { consume(context, frame, pcm.as_ptr(), frames) }
        },
    )
}

#[cfg(not(mpx_local_flac))]
fn probe(_: &[u8]) -> Option<FlacLayout> {
    None
}

#[cfg(not(mpx_local_flac))]
fn decode(
    _: &[u8],
    _: FlacLayout,
    _: u64,
    _: impl Fn() -> bool,
    _: impl FnMut(u64, &[u8], u32) -> bool,
) -> bool {
    false
}

#[cfg(mpx_local_flac)]
fn probe(data: &[u8]) -> Option<FlacLayout> {
    super::engine::inspect(LOCAL, &mpx_flac::Decoder::new(data).ok()?)
}

#[cfg(mpx_local_flac)]
fn decode(
    data: &[u8],
    layout: FlacLayout,
    start: u64,
    live: impl Fn() -> bool,
    mut consume: impl FnMut(u64, &[u8], u32) -> bool,
) -> bool {
    use crate::frame_sink::{Cancel, FrameSink};
    use std::io::{self, ErrorKind, Read};

    // Metadata and a large encoded frame can span several decoder refills.
    struct Input<'a> {
        remaining: &'a [u8],
        live: &'a dyn Fn() -> bool,
    }
    impl Read for Input<'_> {
        fn read(&mut self, out: &mut [u8]) -> io::Result<usize> {
            if !(self.live)() {
                return Err(ErrorKind::ConnectionAborted.into());
            }
            self.remaining.read(out)
        }
    }

    let mut input = Input {
        remaining: data,
        live: &live,
    };
    let Ok(decoder) = mpx_flac::Decoder::new(&mut input) else {
        return false;
    };
    if super::engine::inspect(LOCAL, &decoder) != Some(layout) {
        return false;
    }
    let mut position = 0_u64;
    let stride = usize::from(layout.bits / 8) * 2;
    let Ok(mut sink) = FrameSink::new(
        2,
        layout.bits as u8,
        Some(layout.frames),
        Cancel::default(),
        |block| {
            // The sink checks alignment, exact upper bound and 16 KiB blocks.
            // Poll even during a seek through highly compressed silence.
            if !live() {
                return Err(ErrorKind::ConnectionAborted.into());
            }
            let next = position + (block.len() / stride) as u64;
            if next > start {
                let first = position.max(start);
                let skip = (first - position) as usize * stride;
                if !consume(first, &block[skip..], (next - first) as u32) {
                    return Err(ErrorKind::BrokenPipe.into());
                }
            }
            position = next;
            Ok(())
        },
    ) else {
        return false;
    };
    // Only the decoder can confirm a clean EOF inside its read-ahead buffer.
    // Independently check the borrowed source and all accepted PCM frames.
    let Ok(frames) = mpx_flac::decode_frames(decoder, &mut sink) else {
        return false;
    };
    frames == layout.frames
        && input.remaining.is_empty()
        && sink.finish(Ok(())).is_ok_and(|n| n == frames)
        && position == frames
        && live()
}
