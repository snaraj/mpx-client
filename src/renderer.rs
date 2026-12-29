//! Bounded RIFF/WAVE reader and synchronous desktop output adapters.
use std::io::{self, Read, Seek, SeekFrom};
use std::path::Path;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Format {
    pub channels: u16,
    pub sample_rate: u32,
    pub bits: u16,
}

impl Format {
    pub fn frame_bytes(self) -> usize {
        usize::from(self.channels) * usize::from(self.bits / 8)
    }

    fn supported(self) -> bool {
        matches!(self.channels, 1 | 2)
            && (8000..=192000).contains(&self.sample_rate)
            && matches!(self.bits, 16 | 24)
    }

    fn parse(bytes: [u8; 16]) -> io::Result<Self> {
        let word = |i: usize| u16::from_le_bytes([bytes[i], bytes[i + 1]]);
        let dword = |i| u32::from(word(i)) | (u32::from(word(i + 2)) << 16);
        let format = Self {
            channels: word(2),
            sample_rate: dword(4),
            bits: word(14),
        };
        if word(0) != 1
            || !format.supported()
            || usize::from(word(12)) != format.frame_bytes()
            || dword(8) != format.sample_rate * u32::from(word(12))
        {
            return Err(invalid());
        }
        Ok(format)
    }
}

fn invalid() -> io::Error {
    io::Error::new(
        io::ErrorKind::InvalidData,
        "invalid or unsupported PCM WAVE",
    )
}

/// Owns the source. No sample or metadata allocation is derived from file sizes.
pub struct Wave<R> {
    source: R,
    format: Format,
    data_start: u64,
    frames: u64,
    next: Option<u64>,
}

impl<R: Read + Seek> Wave<R> {
    pub fn open(mut source: R) -> io::Result<Self> {
        let length = source.seek(SeekFrom::End(0))?;
        source.rewind()?;
        let mut header = [0; 12];
        source.read_exact(&mut header)?;
        let size =
            |bytes: &[u8]| u64::from(u32::from_le_bytes([bytes[4], bytes[5], bytes[6], bytes[7]]));
        if &header[..4] != b"RIFF" || &header[8..] != b"WAVE" || size(&header) + 8 != length {
            return Err(invalid());
        }
        let (mut format, mut data) = (None, None);
        let mut offset = 12_u64;
        let mut skip = 0;
        // Bound both the number of seeks and the bytes read, including trailing metadata.
        for _ in 0..256 {
            if offset == length {
                break;
            }
            let mut chunk = [0; 8];
            // Preserve buffered header bytes across short padded chunks.
            if skip != 0 {
                source.seek_relative(skip)?;
            }
            source.read_exact(&mut chunk)?;
            let bytes = size(&chunk);
            let start = offset + 8;
            skip = (bytes + (bytes & 1)) as i64;
            offset = start + skip as u64;
            if offset > length {
                return Err(invalid());
            }
            match &chunk[..4] {
                b"fmt " => {
                    if format.is_some() || bytes != 16 {
                        return Err(invalid());
                    }
                    let mut raw = [0; 16];
                    source.read_exact(&mut raw)?;
                    skip = 0;
                    format = Some(Format::parse(raw)?);
                }
                b"data" if data.is_some() => return Err(invalid()),
                b"data" => data = Some((start, bytes)),
                _ => {}
            }
        }
        let format = format.ok_or_else(invalid)?;
        let (data_start, bytes) = data.ok_or_else(invalid)?;
        let stride = format.frame_bytes() as u64;
        if offset != length || bytes == 0 || bytes % stride != 0 {
            return Err(invalid());
        }
        source.seek(SeekFrom::Start(data_start))?;
        Ok(Self {
            source,
            format,
            data_start,
            frames: bytes / stride,
            next: Some(0),
        })
    }

    pub fn format(&self) -> Format {
        self.format
    }

    pub fn frames(&self) -> u64 {
        self.frames
    }

    #[cfg(all(feature = "apple", target_vendor = "apple"))]
    pub(crate) fn data_start(&self) -> u64 {
        self.data_start
    }

    /// Reattach a fresh scoped reader to the same immutable, probed WAV.
    /// The caller checks the binding. Recheck bounds before any arithmetic.
    #[cfg(all(feature = "apple", target_vendor = "apple"))]
    pub(crate) fn resume(
        mut source: R,
        format: Format,
        data_start: u64,
        frames: u64,
        frame: u64,
    ) -> io::Result<Self> {
        let length = source.seek(SeekFrom::End(0))?;
        if !format.supported()
            || !(44..=u64::from(u32::MAX) + 8).contains(&length)
            || !(20..length).contains(&data_start)
            || !data_start.is_multiple_of(2)
            || frames == 0
            || frames > (length - data_start) / format.frame_bytes() as u64
        {
            return Err(invalid());
        }
        let mut wave = Self {
            source,
            format,
            data_start,
            frames,
            next: None,
        };
        wave.seek_frame(frame)?;
        Ok(wave)
    }

    /// Absolute frame offset. Seeking to the end is valid.
    pub fn seek_frame(&mut self, frame: u64) -> io::Result<()> {
        if frame > self.frames {
            return Err(io::ErrorKind::InvalidInput.into());
        }
        self.next = None;
        self.source.seek(SeekFrom::Start(
            self.data_start + frame * self.format.frame_bytes() as u64,
        ))?;
        self.next = Some(frame);
        Ok(())
    }

    /// Fills whole interleaved signed little-endian frames. Returns a frame count.
    /// On I/O failure discard the partial output and seek explicitly before retry.
    pub fn read_frames(&mut self, output: &mut [u8]) -> io::Result<usize> {
        let stride = self.format.frame_bytes();
        if output.len() < stride {
            return Err(io::ErrorKind::InvalidInput.into());
        }
        let next = self.next.take().ok_or_else(invalid)?;
        let count = (output.len() / stride).min((self.frames - next) as usize);
        self.source.read_exact(&mut output[..count * stride])?;
        self.next = Some(next + count as u64);
        Ok(count)
    }
}

#[cfg(any(target_os = "macos", windows, test))]
mod diagnostics;
#[cfg(any(target_os = "macos", windows, test))]
use diagnostics::Trace;

/// Plays an explicit local selection to the default macOS output. Returns the
/// source frame count only after host queue drain. No device settings are changed.
#[cfg(target_os = "macos")]
pub fn play(path: &Path) -> io::Result<u64> {
    play_mac(path, None)
}

/// Capture one local playback attempt. Emit only after the queue is released.
#[cfg(target_os = "macos")]
pub fn diagnose(path: &Path) -> (io::Result<u64>, String) {
    let mut trace = Trace::new();
    let result = play_mac(path, Some(&mut trace));
    let report = trace.finish(&result);
    (result, report)
}

#[cfg(target_os = "macos")]
fn play_mac(path: &Path, mut trace: Option<&mut Trace>) -> io::Result<u64> {
    use std::os::unix::fs::OpenOptionsExt;
    // Darwin O_NONBLOCK | O_NOFOLLOW. Check the opened object before parsing.
    let source = std::fs::File::options()
        .read(true)
        .custom_flags(0x0004 | 0x0100)
        .open(path)?;
    if !source.metadata()?.is_file() {
        return Err(io::ErrorKind::InvalidInput.into());
    }
    if let Some(t) = &mut trace {
        t.mark("input.open");
        t.step("wave.validate");
    }
    let wave = Wave::open(source)?;
    if let Some(t) = &mut trace {
        t.mark("wave.validate");
        t.step("output.open");
    }
    host::output(wave, trace)
}

#[cfg(any(windows, test))]
#[allow(unsafe_code)]
mod wave_out;

#[cfg(windows)]
pub use wave_out::{diagnose_while, play_while};

#[cfg(windows)]
pub fn diagnose(path: &Path) -> (io::Result<u64>, String) {
    diagnose_while(path, || true)
}

#[cfg(windows)]
pub fn play(path: &Path) -> io::Result<u64> {
    play_while(path, || true)
}

#[cfg(not(any(target_os = "macos", windows)))]
pub fn play(_: &Path) -> io::Result<u64> {
    Err(io::ErrorKind::Unsupported.into())
}

#[cfg(target_os = "macos")]
#[allow(unsafe_code)]
mod host {
    use super::*;
    use std::ffi::c_void;
    use std::ptr::{null, null_mut};
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::time::{Duration, Instant};

    type Handle = *mut c_void;
    const SLOTS: usize = 3;
    const FRAMES: usize = 4096;

    #[repr(C)]
    struct Description {
        rate: f64,
        format: u32,
        flags: u32,
        packet_bytes: u32,
        packet_frames: u32,
        frame_bytes: u32,
        channels: u32,
        bits: u32,
        reserved: u32,
    }

    // Prefix of AudioQueueBuffer. AudioToolbox owns both the struct and its storage.
    #[repr(C)]
    struct Buffer {
        capacity: u32,
        data: *mut u8,
        used: u32,
        ready: *const AtomicBool,
    }

    #[link(name = "AudioToolbox", kind = "framework")]
    unsafe extern "C" {
        fn AudioQueueNewOutput(
            format: *const Description,
            callback: unsafe extern "C" fn(Handle, Handle, *mut Buffer),
            user: Handle,
            run_loop: Handle,
            mode: Handle,
            flags: u32,
            out: *mut Handle,
        ) -> i32;
        fn AudioQueueAllocateBuffer(queue: Handle, bytes: u32, out: *mut *mut Buffer) -> i32;
        fn AudioQueueEnqueueBuffer(
            queue: Handle,
            buffer: *mut Buffer,
            packets: u32,
            descriptions: Handle,
        ) -> i32;
        fn AudioQueueStart(queue: Handle, time: *const c_void) -> i32;
        fn AudioQueueStop(queue: Handle, immediate: u8) -> i32;
        fn AudioQueueGetProperty(queue: Handle, id: u32, data: Handle, size: *mut u32) -> i32;
        fn AudioQueueDispose(queue: Handle, immediate: u8) -> i32;
    }

    unsafe extern "C" fn returned(_: Handle, _: Handle, buffer: *mut Buffer) {
        // SAFETY: each enqueued buffer carries its own flag until synchronous disposal.
        unsafe { (*(*buffer).ready).store(true, Ordering::Release) };
    }

    struct Queue {
        handle: Handle,
        ready: Box<[AtomicBool; SLOTS]>,
    }

    impl Drop for Queue {
        fn drop(&mut self) {
            // SAFETY: called on the producer, never the callback. Synchronous disposal
            // ends all callbacks before releasing the flags. Retain them on failure.
            if unsafe { AudioQueueDispose(self.handle, 1) } != 0 {
                Box::leak(std::mem::take(&mut self.ready));
            }
        }
    }

    fn check(status: i32) -> io::Result<()> {
        if status != 0 {
            return Err(io::Error::other("audio output failed"));
        }
        Ok(())
    }

    fn wait(mut done: impl FnMut() -> io::Result<bool>) -> io::Result<()> {
        let start = Instant::now();
        while !done()? {
            if start.elapsed() >= Duration::from_secs(5) {
                return Err(io::ErrorKind::TimedOut.into());
            }
            std::thread::sleep(Duration::from_millis(1));
        }
        Ok(())
    }

    pub(super) fn output(
        mut wave: Wave<std::fs::File>,
        mut trace: Option<&mut Trace>,
    ) -> io::Result<u64> {
        let format = wave.format();
        let stride = format.frame_bytes();
        let description = Description {
            rate: format.sample_rate.into(),
            format: u32::from_be_bytes(*b"lpcm"),
            flags: 4 | 8, // signed integer, packed, little-endian
            packet_bytes: stride as u32,
            packet_frames: 1,
            frame_bytes: stride as u32,
            channels: format.channels.into(),
            bits: format.bits.into(),
            reserved: 0,
        };
        let mut handle = null_mut();
        // SAFETY: initialized AudioStreamBasicDescription, internal callback thread.
        unsafe {
            check(AudioQueueNewOutput(
                &description,
                returned,
                null_mut(),
                null_mut(),
                null_mut(),
                0,
                &mut handle,
            ))?;
        }
        if handle.is_null() {
            return Err(io::Error::other("no audio output"));
        }
        if let Some(t) = &mut trace {
            t.mark("output.open");
            t.step("output.prepare");
        }
        let queue = Queue {
            handle,
            ready: Box::new(std::array::from_fn(|_| AtomicBool::new(true))),
        };
        let mut samples = vec![0; FRAMES * stride];
        let mut buffers = [null_mut(); SLOTS];
        for (buffer, ready) in buffers.iter_mut().zip(queue.ready.iter()) {
            // SAFETY: allocation is owned by the live queue. The stable boxed flag
            // is installed in mUserData before the first enqueue.
            unsafe {
                check(AudioQueueAllocateBuffer(
                    handle,
                    samples.len() as u32,
                    buffer,
                ))?;
                if buffer.is_null()
                    || (**buffer).data.is_null()
                    || (**buffer).capacity < samples.len() as u32
                {
                    return Err(io::Error::other("invalid audio buffer"));
                }
                (**buffer).ready = ready;
            }
        }
        let mut sent = 0;
        let mut started = false;
        for (index, &buffer) in buffers.iter().cycle().enumerate() {
            if let Some(t) = &mut trace {
                t.step("input.read");
            }
            let count = wave.read_frames(&mut samples)?;
            if count == 0 {
                break;
            }
            let ready = &queue.ready[index % SLOTS];
            if let Some(t) = &mut trace {
                t.step("output.reclaim");
            }
            wait(|| Ok(ready.load(Ordering::Acquire)))?;
            ready.store(false, Ordering::Relaxed);
            if let Some(t) = &mut trace {
                t.step("output.write");
            }
            let bytes = count * stride;
            // SAFETY: only this producer writes newly allocated or returned buffers.
            // Source and destination are distinct and fit the validated capacity.
            unsafe {
                std::ptr::copy_nonoverlapping(samples.as_ptr(), (*buffer).data, bytes);
                (*buffer).used = bytes as u32;
                check(AudioQueueEnqueueBuffer(handle, buffer, 0, null_mut()))?;
            }
            if sent == 0
                && let Some(t) = &mut trace
            {
                t.mark("output.first_buffer");
            }
            sent += count as u64;
            if !started && (index + 1 == SLOTS || sent == wave.frames()) {
                // SAFETY: queue is populated and starts immediately.
                if let Some(t) = &mut trace {
                    t.step("output.start");
                }
                check(unsafe { AudioQueueStart(handle, null()) })?;
                if let Some(t) = &mut trace {
                    t.mark("output.start");
                }
                started = true;
            }
        }
        // SAFETY: asynchronous stop drains pending frames. A buffer callback alone
        // only confirms host consumption, so also wait for IsRunning to clear.
        if let Some(t) = &mut trace {
            t.step("output.drain");
        }
        check(unsafe { AudioQueueStop(handle, 0) })?;
        wait(|| {
            if !queue
                .ready
                .iter()
                .all(|ready| ready.load(Ordering::Acquire))
            {
                return Ok(false);
            }
            let mut running = 1u32;
            let mut size = 4;
            // SAFETY: kAudioQueueProperty_IsRunning returns one UInt32.
            check(unsafe {
                AudioQueueGetProperty(
                    handle,
                    u32::from_be_bytes(*b"aqrn"),
                    (&raw mut running).cast(),
                    &mut size,
                )
            })?;
            Ok(size == 4 && running == 0)
        })?;
        if let Some(t) = trace {
            t.mark("output.drain");
        }
        Ok(sent)
    }
}
