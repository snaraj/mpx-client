//! Decoder symbols are always present. Only an explicit local build supplies
//! the pinned, separately reviewed FLAC crate. No callback survives a call.
#[path = "preview.rs"]
mod preview;

use super::{Binding, Exchange, Observer, c_char, c_void};

type Live = unsafe extern "C" fn(*mut c_void) -> bool;
type Consume = unsafe extern "C" fn(*mut c_void, u64, *const u8, u32) -> bool;

#[repr(C)]
#[derive(Clone, Copy, PartialEq, Eq)]
pub struct FlacLayout {
    // A WAV layout requires a nonzero data_start at this offset.
    reserved: u64,
    frames: u64,
    rate: u32,
    channels: u16,
    bits: u16,
    binding: Binding,
}

impl FlacLayout {
    fn supported(self) -> bool {
        self.reserved == 0
            && (1..1 << 36).contains(&self.frames)
            && (8000..=192000).contains(&self.rate)
            && self.channels == 2
            && matches!(self.bits, 16 | 24)
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn mpx_stream_flac_available() -> bool {
    cfg!(mpx_local_flac)
}

/// # Safety
/// Borrow the same strings, callback and context as mpx_stream_probe.
/// Supply exclusive writable storage for a FLAC layout.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mpx_stream_flac_probe(
    server: u64,
    library: *const c_char,
    track: *const c_char,
    sha256: *const c_char,
    bytes: u64,
    context: *mut c_void,
    exchange: Option<Exchange>,
    layout: *mut FlacLayout,
) -> bool {
    // SAFETY: same arguments and no image callback.
    unsafe {
        mpx_stream_flac_probe_front(
            server,
            library,
            track,
            sha256,
            bytes,
            context,
            exchange,
            layout,
            std::ptr::null_mut(),
            None,
        )
    }
}

type Front = unsafe extern "C" fn(*mut c_void, *const u8, u32);

/// # Safety
/// Same as mpx_stream_flac_probe. If provided, front and its capture
/// context remain valid until return. The image is borrowed only for
/// the synchronous callback, which must not reenter the reader.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mpx_stream_flac_probe_front(
    server: u64,
    library: *const c_char,
    track: *const c_char,
    sha256: *const c_char,
    bytes: u64,
    context: *mut c_void,
    exchange: Option<Exchange>,
    layout: *mut FlacLayout,
    capture: *mut c_void,
    front: Option<Front>,
) -> bool {
    if layout.is_null() || !layout.is_aligned() {
        return false;
    }
    // SAFETY: caller supplies one exclusive, aligned output.
    unsafe { layout.write_bytes(0, 1) };
    if !mpx_stream_flac_available() {
        return false;
    }
    // SAFETY: caller supplies valid NUL-terminated strings until return.
    let Some(binding) = (unsafe { Binding::copy_from(server, library, track, sha256, bytes) })
    else {
        return false;
    };
    // SAFETY: the context and callback remain live until the probe returns.
    let Some(channel) = (unsafe { binding.observer(context, exchange) }) else {
        return false;
    };
    let mut prefix = Vec::new();
    let Some(found) = engine::probe(binding, channel, front.map(|_| &mut prefix)) else {
        return false;
    };
    // SAFETY: same exclusive output as above, after all callbacks return.
    unsafe { layout.write(found) };
    if let Some(report) = front
        && let Some(range) = crate::stream::preview::flac_front_cover(&prefix)
        && let Some(image) = prefix.get(range)
    {
        // SAFETY: bounded by MAX_FLAC_PREFIX. The immutable bytes are
        // owned here through the callback and no audio request is made.
        unsafe { report(capture, image.as_ptr(), image.len() as u32) };
    }
    true
}

/// # Safety
/// Use a valid initialized FLAC layout from the same observer. All callbacks
/// are synchronous and must honor the lifetime and retirement rules in C.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mpx_stream_flac_decode(
    server: u64,
    library: *const c_char,
    track: *const c_char,
    sha256: *const c_char,
    bytes: u64,
    context: *mut c_void,
    exchange: Option<Exchange>,
    layout: *const FlacLayout,
    start_frame: u64,
    live: Option<Live>,
    consume: Option<Consume>,
) -> bool {
    if !mpx_stream_flac_available() || layout.is_null() || !layout.is_aligned() {
        return false;
    }
    let (Some(live), Some(consume)) = (live, consume) else {
        return false;
    };
    // SAFETY: borrow the strings and copy the layout before any callback.
    let (layout, binding) = unsafe {
        (
            layout.read(),
            Binding::copy_from(server, library, track, sha256, bytes),
        )
    };
    if !layout.supported() || start_frame >= layout.frames || binding != Some(layout.binding) {
        return false;
    }
    // SAFETY: observer and all callback borrows end within this call.
    let Some(channel) = (unsafe { layout.binding.observer(context, exchange) }) else {
        return false;
    };
    engine::decode(
        layout,
        channel,
        start_frame,
        // SAFETY: synchronous, borrowed context for this call only.
        || unsafe { live(context) },
        |frame, pcm, frames| {
            // SAFETY: pcm is borrowed for this one synchronous call only.
            unsafe { consume(context, frame, pcm.as_ptr(), frames) }
        },
    )
}

#[cfg(not(mpx_local_flac))]
mod engine {
    use super::*;

    pub(super) fn probe(
        _: Binding,
        _: Observer<'_>,
        _: Option<&mut Vec<u8>>,
    ) -> Option<FlacLayout> {
        None
    }

    pub(super) fn decode(
        _: FlacLayout,
        _: Observer<'_>,
        _: u64,
        _: impl FnMut() -> bool,
        _: impl FnMut(u64, &[u8], u32) -> bool,
    ) -> bool {
        false
    }
}

#[cfg(mpx_local_flac)]
mod engine {
    use super::*;
    use crate::contract::AudioFormat::Flac;
    use crate::stream::{DecodeSession, RangeReader};
    use std::io::{ErrorKind, Read};
    use std::time::{Duration, Instant};

    const _: () = assert!(mpx_flac::API_VERSION == 1);

    // These are additional local ceilings. The host enforces its own earlier
    // grant deadline and checks the live generation around both callbacks.
    const OVERHEAD: Duration = Duration::from_secs(60);

    pub(super) fn inspect<R: Read>(
        binding: Binding,
        decoder: &mpx_flac::Decoder<R>,
    ) -> Option<FlacLayout> {
        let (rate, bits, channels) = decoder.format();
        let layout = FlacLayout {
            reserved: 0,
            frames: decoder.total_frames()?,
            rate,
            channels: channels.try_into().ok()?,
            bits: bits.try_into().ok()?,
            binding,
        };
        layout.supported().then_some(layout)
    }

    // The decoder determines all reads. Mirror only the authenticated
    // prefix it actually consumes. Oversized tags still decode as audio.
    struct Selected<'a, R>(R, Option<&'a mut Vec<u8>>);

    impl<R: Read> Read for Selected<'_, R> {
        fn read(&mut self, buffer: &mut [u8]) -> std::io::Result<usize> {
            let n = self.0.read(buffer)?;
            if let Some(prefix) = &mut self.1 {
                let remaining = crate::stream::preview::MAX_FLAC_PREFIX - prefix.len();
                prefix.extend_from_slice(&buffer[..remaining.min(n)]);
            }
            Ok(n)
        }
    }

    pub(super) fn probe(
        binding: Binding,
        channel: Observer<'_>,
        prefix: Option<&mut Vec<u8>>,
    ) -> Option<FlacLayout> {
        let deadline = Instant::now().checked_add(OVERHEAD)?;
        let (reader, stop) =
            RangeReader::sequential(channel.detail, channel, Flac, deadline).ok()?;
        let decoder = mpx_flac::Decoder::new(Selected(reader, prefix)).ok()?;
        let layout = inspect(binding, &decoder)?;
        stop.check().ok()?;
        stop.retire();
        Some(layout)
    }

    pub(super) fn decode(
        layout: FlacLayout,
        channel: Observer<'_>,
        start: u64,
        mut live: impl FnMut() -> bool,
        mut consume: impl FnMut(u64, &[u8], u32) -> bool,
    ) -> bool {
        let seconds = layout.frames.div_ceil(u64::from(layout.rate));
        let Some(end) = Instant::now().checked_add(Duration::from_secs(seconds) + OVERHEAD) else {
            return false;
        };
        let Ok((session, stop)) = DecodeSession::new(channel.detail, channel, Flac, end) else {
            return false;
        };
        let stride = usize::from(layout.bits / 8) * 2;
        let mut position = 0_u64;
        let result = session.native_flac(start, layout.rate).run(
            2,
            layout.bits as u8,
            Some(layout.frames),
            |input, output| {
                let decoder = mpx_flac::Decoder::new(input).map_err(|_| ErrorKind::InvalidData)?;
                if inspect(layout.binding, &decoder) != Some(layout) {
                    return Err(ErrorKind::InvalidData.into());
                }
                mpx_flac::decode_frames(decoder, output).map_err(|_| ErrorKind::InvalidData.into())
            },
            |block| {
                // FrameSink already checked alignment, the expected total and
                // the 16 KiB bound. Skip only complete frames, never input bytes.
                // Silence may decode to many seconds without another fill.
                // A discarded seek prefix must observe cancellation too.
                if !live() {
                    return Err(ErrorKind::ConnectionAborted.into());
                }
                let next = position + (block.len() / stride) as u64;
                if next > start {
                    let first = position.max(start);
                    let skip = (first - position) as usize * stride;
                    stop.check()?;
                    if !consume(first, &block[skip..], (next - first) as u32) {
                        return Err(ErrorKind::BrokenPipe.into());
                    }
                }
                stop.check()?;
                position = next;
                Ok(())
            },
        );
        // DecodeSession requires complete source consumption, a clean decoder
        // return and exact sink counts. The host owns the subsequent device drain.
        result.is_ok_and(|drain| {
            position == layout.frames && drain.check().is_ok_and(|n| n == layout.frames)
        })
    }
}
