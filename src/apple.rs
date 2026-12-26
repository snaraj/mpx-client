//! C boundary for trusted native callers. Handles never contain addresses,
//! never wrap, and are retired permanently on close. No locking on audio output.
use crate::queue::Queue;
use crate::renderer::Wave;
use std::collections::BTreeMap;
use std::ffi::{CStr, OsStr, c_char};
use std::fs::File;
use std::num::NonZeroU64 as Id;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::OpenOptionsExt;
use std::sync::{
    Mutex,
    atomic::{AtomicU64, Ordering},
};

static NEXT: AtomicU64 = AtomicU64::new(1);
struct Handles<T>(Mutex<BTreeMap<u64, T>>);
impl<T> Handles<T> {
    const fn new() -> Self {
        Self(Mutex::new(BTreeMap::new()))
    }

    fn insert(&self, item: T) -> u64 {
        let Ok(mut items) = self.0.lock() else {
            return 0;
        };
        if items.len() >= 32 {
            return 0;
        }
        let Ok(id) = NEXT.fetch_update(Ordering::Relaxed, Ordering::Relaxed, |i| i.checked_add(1))
        else {
            return 0;
        };
        items.insert(id, item);
        id
    }

    fn close(&self, id: u64) {
        if let Ok(mut items) = self.0.lock() {
            items.remove(&id);
        }
    }

    fn with<R>(&self, id: u64, f: impl FnOnce(&mut T) -> R) -> Option<R> {
        let mut items = self.0.lock().ok()?;
        Some(f(items.get_mut(&id)?))
    }
}
static QUEUES: Handles<Queue> = Handles::new();
static WAVES: Handles<Wave<File>> = Handles::new();

#[unsafe(no_mangle)]
pub extern "C" fn mpx_queue_create() -> u64 {
    QUEUES.insert(Queue::default())
}
#[unsafe(no_mangle)]
pub extern "C" fn mpx_queue_destroy(q: u64) {
    QUEUES.close(q)
}
#[unsafe(no_mangle)]
pub extern "C" fn mpx_count(q: u64) -> u64 {
    QUEUES.with(q, |v| v.entries().len() as u64).unwrap_or(0)
}
#[unsafe(no_mangle)]
pub extern "C" fn mpx_enqueue(q: u64, track: u64) -> u64 {
    QUEUES
        .with(q, |v| v.enqueue(Id::new(track)?))
        .flatten()
        .map_or(0, Id::get)
}
#[unsafe(no_mangle)]
pub extern "C" fn mpx_occurrence(q: u64, index: u64) -> u64 {
    QUEUES
        .with(q, |v| {
            Some(
                v.entries()
                    .get(usize::try_from(index).ok()?)?
                    .occurrence
                    .get(),
            )
        })
        .flatten()
        .unwrap_or(0)
}
#[unsafe(no_mangle)]
pub extern "C" fn mpx_track(q: u64, occurrence: u64) -> u64 {
    QUEUES
        .with(q, |v| {
            v.entries()
                .iter()
                .find(|e| e.occurrence.get() == occurrence)
                .map_or(0, |e| e.track.get())
        })
        .unwrap_or(0)
}
#[unsafe(no_mangle)]
pub extern "C" fn mpx_current(q: u64) -> u64 {
    QUEUES.with(q, |v| v.current()).flatten().map_or(0, Id::get)
}
#[unsafe(no_mangle)]
pub extern "C" fn mpx_select(q: u64, occurrence: u64) -> bool {
    QUEUES
        .with(q, |v| Id::new(occurrence).is_some_and(|id| v.select(id)))
        .unwrap_or(false)
}
#[unsafe(no_mangle)]
pub extern "C" fn mpx_advance(q: u64) -> bool {
    QUEUES.with(q, Queue::advance).unwrap_or(false)
}
#[unsafe(no_mangle)]
pub extern "C" fn mpx_move(q: u64, occurrence: u64, index: u64) -> bool {
    let Ok(to) = usize::try_from(index) else {
        return false;
    };
    QUEUES
        .with(q, |v| {
            Id::new(occurrence).is_some_and(|id| v.move_to(id, to))
        })
        .unwrap_or(false)
}
#[unsafe(no_mangle)]
pub extern "C" fn mpx_remove(q: u64, occurrence: u64) -> bool {
    QUEUES
        .with(q, |v| Id::new(occurrence).is_some_and(|id| v.remove(id)))
        .unwrap_or(false)
}

/// # Safety
/// The caller provides a valid NUL-terminated path until the function returns.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mpx_wave_open(path: *const c_char) -> u64 {
    if path.is_null() {
        return 0;
    }
    // SAFETY: borrowed only during this call per the C header.
    let bytes = unsafe { CStr::from_ptr(path) }.to_bytes();
    // Darwin O_NONBLOCK and O_NOFOLLOW. Never open for writing.
    let Ok(file) = File::options()
        .read(true)
        .custom_flags(0x0004 | 0x0100)
        .open(OsStr::from_bytes(bytes))
    else {
        return 0;
    };
    if !file.metadata().is_ok_and(|m| m.is_file()) {
        return 0;
    }
    Wave::open(file).map_or(0, |wave| WAVES.insert(wave))
}
#[unsafe(no_mangle)]
pub extern "C" fn mpx_wave_close(w: u64) {
    WAVES.close(w)
}
#[unsafe(no_mangle)]
pub extern "C" fn mpx_wave_frames(w: u64) -> u64 {
    WAVES.with(w, |a| a.frames()).unwrap_or(0)
}
#[unsafe(no_mangle)]
pub extern "C" fn mpx_wave_rate(w: u64) -> u32 {
    WAVES.with(w, |a| a.format().sample_rate).unwrap_or(0)
}
#[unsafe(no_mangle)]
pub extern "C" fn mpx_wave_channels(w: u64) -> u16 {
    WAVES.with(w, |a| a.format().channels).unwrap_or(0)
}
#[unsafe(no_mangle)]
pub extern "C" fn mpx_wave_bits(w: u64) -> u16 {
    WAVES.with(w, |a| a.format().bits).unwrap_or(0)
}
#[unsafe(no_mangle)]
pub extern "C" fn mpx_wave_seek(w: u64, frame: u64) -> bool {
    WAVES
        .with(w, |a| a.seek_frame(frame).is_ok())
        .unwrap_or(false)
}
/// # Safety
/// data must point to exclusive, writable storage of at least capacity bytes
/// for the duration of this call. Capacity is capped to bound read latency.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mpx_wave_read(w: u64, data: *mut u8, capacity: u32) -> i64 {
    if data.is_null() || capacity == 0 || capacity > 1_048_576 {
        return -1;
    }
    WAVES
        .with(w, |a| {
            // SAFETY: caller guarantees storage and exclusivity. Initialize bytes
            // before borrowing so native callers can pass uninitialized buffers.
            let output = unsafe {
                data.write_bytes(0, capacity as usize);
                std::slice::from_raw_parts_mut(data, capacity as usize)
            };
            a.read_frames(output).map_or(-1, |n| n as i64)
        })
        .unwrap_or(-1)
}
