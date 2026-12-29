//! Synchronous producer, asynchronous WinMM output. The driver owns prepared
//! blocks until it accepts Unprepare. Never poll driver-written WAVEHDR fields.
use super::*;
use std::ffi::c_void;
use std::ptr::null_mut;
use std::time::{Duration, Instant};

const SLOTS: usize = 3;
const FRAMES: usize = 4096;
const STILL_PLAYING: u32 = 33;
const HEADER_BYTES: u32 = size_of::<Header>() as u32;
type Handle = *mut c_void;

#[repr(C, packed)]
#[derive(Clone, Copy)]
struct WaveFormat {
    tag: u16,
    channels: u16,
    rate: u32,
    bytes_sec: u32,
    align: u16,
    bits: u16,
    extra: u16,
    valid: u16,
    speakers: u32,
    subtype: [u8; 16],
}

#[repr(C)]
#[derive(Default)]
struct Header {
    data: *mut u8,
    length: u32,
    recorded: u32,
    user: usize,
    flags: u32,
    loops: u32,
    next: *mut Header,
    reserved: usize,
}

const _: () = assert!(size_of::<WaveFormat>() == 40);
const _: () = assert!(
    size_of::<Header>()
        == if cfg!(target_pointer_width = "64") {
            48
        } else {
            32
        }
);

#[cfg(not(test))]
#[link(name = "winmm")]
unsafe extern "system" {
    fn waveOutOpen(
        out: *mut Handle,
        device: u32,
        format: *const WaveFormat,
        callback: usize,
        user: usize,
        flags: u32,
    ) -> u32;
    fn waveOutPrepareHeader(device: Handle, block: *mut Header, size: u32) -> u32;
    fn waveOutWrite(device: Handle, block: *mut Header, size: u32) -> u32;
    fn waveOutUnprepareHeader(device: Handle, block: *mut Header, size: u32) -> u32;
    fn waveOutReset(device: Handle) -> u32;
    fn waveOutClose(device: Handle) -> u32;
}

#[cfg(test)]
mod tests;
#[cfg(test)]
use tests::*;

#[derive(Default)]
struct Block {
    header: Header,
    samples: Vec<u8>,
}

struct Queue {
    device: Handle,
    // Null until prepared. No live Rust references to shared storage.
    pending: [*mut Block; SLOTS],
}

fn check(status: u32) -> io::Result<()> {
    if status != 0 {
        return Err(io::Error::other("audio output failed"));
    }
    Ok(())
}

impl Queue {
    fn reclaim(
        &mut self,
        index: usize,
        active: &mut impl FnMut() -> bool,
    ) -> io::Result<Option<Box<Block>>> {
        let slot = &mut self.pending[index];
        let start = Instant::now();
        loop {
            if !active() {
                return Err(io::ErrorKind::Interrupted.into());
            }
            if slot.is_null() {
                return Ok(None);
            }
            // SAFETY: only a successfully prepared block is installed in this slot.
            let status = unsafe {
                waveOutUnprepareHeader(self.device, &raw mut (**slot).header, HEADER_BYTES)
            };
            if status != STILL_PLAYING {
                check(status)?;
                // SAFETY: unprepared, allocated by Box::into_raw. Take ownership once.
                return Ok(Some(unsafe {
                    Box::from_raw(std::mem::replace(slot, null_mut()))
                }));
            }
            if start.elapsed() >= Duration::from_secs(5) {
                return Err(io::ErrorKind::TimedOut.into());
            }
            std::thread::sleep(Duration::from_millis(2));
        }
    }
}

impl Drop for Queue {
    fn drop(&mut self) {
        if self.device.is_null() {
            return;
        }
        // SAFETY: error, panic or cancel. Reset returns pending audio. If a
        // header cannot be released, retain that allocation for driver safety.
        unsafe {
            waveOutReset(self.device);
            for block in self.pending {
                if !block.is_null()
                    && waveOutUnprepareHeader(self.device, &raw mut (*block).header, HEADER_BYTES)
                        == 0
                {
                    drop(Box::from_raw(block));
                }
            }
            waveOutClose(self.device);
        }
    }
}

fn output(
    mut wave: Wave<impl Read + Seek>,
    mut active: impl FnMut() -> bool,
    mut trace: Option<&mut Trace>,
) -> io::Result<u64> {
    if let Some(t) = &mut trace {
        t.step("output.open");
    }
    let format = wave.format();
    let stride = format.frame_bytes();
    // Keep the 16-bit PCM prefix for ordinary devices. For packed 24-bit
    // samples supply WAVEFORMATEXTENSIBLE and KSDATAFORMAT_SUBTYPE_PCM.
    let extended = format.bits == 24;
    let spec = WaveFormat {
        tag: if extended { 0xfffe } else { 1 },
        channels: format.channels,
        rate: format.sample_rate,
        bytes_sec: format.sample_rate * stride as u32,
        align: stride as u16,
        bits: format.bits,
        extra: if extended { 22 } else { 0 },
        valid: format.bits,
        speakers: if format.channels == 1 { 4 } else { 3 },
        subtype: [
            1, 0, 0, 0, 0, 0, 0x10, 0, 0x80, 0, 0, 0xaa, 0, 0x38, 0x9b, 0x71,
        ],
    };
    let mut device = null_mut();
    // SAFETY: PCM WAVEFORMATEX and writable output handle, WAVE_MAPPER, no callback.
    check(unsafe { waveOutOpen(&mut device, u32::MAX, &spec, 0, 0, 0) })?;
    if device.is_null() {
        return Err(io::Error::other("no audio output"));
    }
    if let Some(t) = &mut trace {
        t.mark("output.open");
    }
    let mut queue = Queue {
        device,
        pending: [null_mut(); SLOTS],
    };
    let mut sent = 0;
    let mut index = 0;
    while sent < wave.frames() {
        if let Some(t) = &mut trace {
            t.step("output.reclaim");
        }
        let mut block = queue.reclaim(index, &mut active)?.unwrap_or_else(|| {
            Box::new(Block {
                samples: vec![0; FRAMES * stride],
                ..Block::default()
            })
        });
        if let Some(t) = &mut trace {
            t.step("input.read");
        }
        let count = wave.read_frames(&mut block.samples)?;
        if !active() {
            return Err(io::ErrorKind::Interrupted.into());
        }
        block.header = Header {
            data: block.samples.as_mut_ptr(),
            length: (count * stride) as u32,
            ..Header::default()
        };
        if let Some(t) = &mut trace {
            t.step("output.prepare");
        }
        let block = Box::into_raw(block);
        // SAFETY: the header and initialized payload remain at stable addresses
        // until Unprepare succeeds, including on a failed write.
        unsafe {
            let header = &raw mut (*block).header;
            let status = waveOutPrepareHeader(device, header, HEADER_BYTES);
            if status != 0 {
                drop(Box::from_raw(block));
                return Err(io::Error::other("audio buffer unavailable"));
            }
            queue.pending[index] = block;
            if let Some(t) = &mut trace {
                t.step("output.write");
            }
            check(waveOutWrite(device, header, HEADER_BYTES))?;
        }
        if sent == 0
            && let Some(t) = &mut trace
        {
            t.mark("output.first_buffer");
        }
        sent += count as u64;
        index = (index + 1) % SLOTS;
    }
    if let Some(t) = &mut trace {
        t.step("output.reclaim");
    }
    for index in 0..SLOTS {
        queue.reclaim(index, &mut active)?;
    }
    if let Some(t) = &mut trace {
        t.step("output.close");
    }
    // SAFETY: no prepared blocks remain. A close failure is not a drain receipt.
    check(unsafe { waveOutClose(device) })?;
    queue.device = null_mut();
    if let Some(t) = trace {
        t.mark("output.drain");
    }
    Ok(sent)
}

// Only conventional, rooted DOS paths. Exclude device namespaces, UNC, ADS,
// alternate spellings of a component and ambiguous parent references.
fn local_path(path: &[u16]) -> bool {
    let slash = b'\\' as u16;
    (4..=32762).contains(&path.len())
        && (b'A' as u16..=b'Z' as u16).contains(&(path[0] & !32))
        && path[1] == b':' as u16
        && path[2] == slash
        && path[3..].split(|&c| c == slash).all(|part| {
            !part.is_empty()
                && !matches!(part.last(), Some(32 | 46))
                && !part.iter().any(|&c| matches!(c, 0..=31 | 47 | 58))
        })
}

#[cfg(windows)]
fn open(path: &Path) -> io::Result<std::fs::File> {
    use std::ffi::OsString;
    use std::fs::File;
    use std::os::windows::ffi::{OsStrExt, OsStringExt};
    use std::os::windows::fs::{MetadataExt, OpenOptionsExt};

    #[link(name = "kernel32")]
    unsafe extern "system" {
        fn GetDriveTypeW(root: *const u16) -> u32;
    }

    let full = std::path::absolute(path)?;
    let units: Vec<_> = full.as_os_str().encode_wide().take(32763).collect();
    if !local_path(&units) {
        return Err(io::ErrorKind::InvalidInput.into());
    }
    let drive = [units[0], units[1], units[2], 0];
    // SAFETY: NUL-terminated drive root. Allow removable, fixed, CD and RAM disks.
    if !matches!(unsafe { GetDriveTypeW(drive.as_ptr()) }, 2 | 3 | 5 | 6) {
        return Err(io::ErrorKind::InvalidInput.into());
    }

    // Use literal components. Never follow a junction, shortcut or link to
    // another device. Keep each parent open without delete sharing until the
    // read-only leaf is open. Leave media and directory contents untouched.
    let mut name = OsString::from(r"\\?\");
    name.push(OsString::from_wide(&units[..2]));
    let mut parents = Vec::new();
    let mut components = units[3..].split(|&c| c == b'\\' as u16).peekable();
    while let Some(part) = components.next() {
        name.push(r"\");
        name.push(OsString::from_wide(part));
        let mut options = File::options();
        if components.peek().is_some() {
            // FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE.
            options.access_mode(0x80).share_mode(3);
        } else {
            options.read(true).share_mode(1);
        }
        // OPEN_REPARSE_POINT | BACKUP_SEMANTICS, followed by handle metadata.
        let file = options.custom_flags(0x00200000 | 0x02000000).open(&name)?;
        let meta = file.metadata()?;
        // Reparse, offline and recall-on-access entries are outside this player.
        if meta.file_attributes() & (0x400 | 0x1000 | 0x40000 | 0x400000) != 0 {
            return Err(io::ErrorKind::InvalidInput.into());
        }
        if components.peek().is_none() && meta.is_file() {
            return Ok(file);
        }
        if !meta.is_dir() || parents.len() >= 128 {
            break;
        }
        parents.push(file);
    }
    Err(io::ErrorKind::InvalidInput.into())
}

/// Play one local PCM WAV. The producer calls `active` between blocks and
/// during waits. Returning false discards pending output and yields Interrupted.
#[cfg(windows)]
pub fn play_while(path: &Path, active: impl FnMut() -> bool) -> io::Result<u64> {
    output(Wave::open(open(path)?)?, active, None)
}

/// Local diagnostic mode shares the same file checks, queue and cleanup.
#[cfg(windows)]
pub fn diagnose_while(path: &Path, active: impl FnMut() -> bool) -> (io::Result<u64>, String) {
    let mut trace = Trace::new();
    let result = open(path).and_then(|file| {
        trace.mark("input.open");
        trace.step("wave.validate");
        let wave = Wave::open(file)?;
        trace.mark("wave.validate");
        output(wave, active, Some(&mut trace))
    });
    let report = trace.finish(&result);
    (result, report)
}
