//! C boundary for trusted native callers. Handles never contain addresses,
//! never wrap, and are retired permanently on close. No locking on audio output.
mod framing;
mod pcm;
mod playlist;
mod search;
mod stream;

use crate::queue::Queue;
use crate::renderer::Wave;
use std::collections::BTreeMap;
use std::ffi::{CStr, OsStr, c_char};
use std::fs::File;
use std::num::NonZeroU64 as Id;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::OpenOptionsExt;
use std::sync::{
    Arc, Mutex,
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

// Hold the table lock only long enough to borrow a reader. A slow read,
// seek or close must not stall a different source. Even a borrower that
// looked up the ID just before close must check the slot under its own lock.
type Reader<T> = Arc<Mutex<Option<T>>>;
struct Readers<T>(Handles<Reader<T>>);

impl<T> Readers<T> {
    const fn new() -> Self {
        Self(Handles::new())
    }

    fn insert(&self, item: T) -> u64 {
        self.0.insert(Arc::new(Mutex::new(Some(item))))
    }

    fn lookup(&self, id: u64) -> Option<Reader<T>> {
        self.0.with(id, |reader| Arc::clone(reader))
    }

    fn with<R>(&self, id: u64, f: impl FnOnce(&mut T) -> R) -> Option<R> {
        let reader = self.lookup(id)?;
        let mut slot = reader.lock().ok()?;
        slot.as_mut().map(f)
    }

    fn close(&self, id: u64) {
        let Some(reader) = self.lookup(id) else {
            return;
        };
        // Keep the capacity charged until the outstanding operation and
        // resource destruction finish. No table lock is held while waiting.
        {
            let mut slot = reader.lock().unwrap_or_else(|e| e.into_inner());
            drop(slot.take());
        }
        self.0.close(id);
    }
}

static WAVES: Readers<Wave<File>> = Readers::new();

#[unsafe(no_mangle)]
pub extern "C" fn mpx_queue_create() -> u64 {
    QUEUES.insert(Queue::default())
}
#[unsafe(no_mangle)]
pub extern "C" fn mpx_queue_destroy(q: u64) {
    QUEUES.close(q)
}
#[unsafe(no_mangle)]
pub extern "C" fn mpx_queue_without_copy(q: u64, track: u64, track_count: u64) -> u64 {
    let candidate = QUEUES.with(q, |v| v.without_copy(Id::new(track)?, track_count));
    // with() releases the table lock before we register the independent snapshot.
    candidate.flatten().map_or(0, |queue| QUEUES.insert(queue))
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
pub extern "C" fn mpx_track_at(q: u64, index: u64) -> u64 {
    let Ok(index) = usize::try_from(index) else {
        return 0;
    };
    QUEUES
        .with(q, |v| v.entries().get(index).map_or(0, |e| e.track.get()))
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

#[repr(C)]
#[derive(Default)]
pub struct CoverSpan {
    offset: u32,
    length: u32,
}

/// # Safety
/// A non-null tag must be readable and immutable for length bytes for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mpx_wave_front_cover(tag: *const u8, length: u32) -> CoverSpan {
    if tag.is_null() || !(10..=crate::cover::MAX_TAG).contains(&(length as usize)) {
        return CoverSpan::default();
    }
    // SAFETY: the native caller lends one complete, bounded metadata chunk.
    let bytes = unsafe { std::slice::from_raw_parts(tag, length as usize) };
    match crate::cover::front(bytes) {
        Some(range) => CoverSpan {
            offset: range.start as u32,
            length: range.len() as u32,
        },
        None => CoverSpan::default(),
    }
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

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{Cursor, Read, Seek, SeekFrom};
    use std::sync::mpsc;
    use std::time::Duration;

    #[test]
    fn missing_or_empty_picture_input_returns_an_empty_range() {
        let tag = [0; 10];
        for (ptr, size) in [
            (std::ptr::null(), 10),
            (tag.as_ptr(), 0),
            (tag.as_ptr(), 10),
        ] {
            // SAFETY: immutable buffers live through the call. Null means absent.
            let cover = unsafe { mpx_wave_front_cover(ptr, size) };
            assert_eq!((cover.offset, cover.length), (0, 0));
        }
    }

    #[test]
    fn an_independent_reader_can_finish_while_the_first_is_blocked() {
        let readers = Readers::new();
        let first = readers.insert(Cursor::new([1, 2]));
        let second = readers.insert(Cursor::new([3, 4]));
        let (entered, busy) = mpsc::channel();
        let (release, resume) = mpsc::channel();
        let (done, result) = mpsc::channel();
        let timeout = Duration::from_secs(3);
        std::thread::scope(|scope| {
            let readers = &readers;
            scope.spawn(move || {
                readers
                    .with(first, |cursor| {
                        entered.send(()).unwrap();
                        resume.recv_timeout(timeout * 2).unwrap();
                        assert_eq!(cursor.position(), 0);
                    })
                    .unwrap();
            });
            busy.recv_timeout(timeout).unwrap();
            scope.spawn(move || {
                let byte = readers.with(second, |cursor| {
                    cursor.seek(SeekFrom::Start(1)).unwrap();
                    let mut buf = [0];
                    cursor.read_exact(&mut buf).unwrap();
                    buf[0]
                });
                readers.close(second);
                let third = readers.insert(Cursor::new([5, 6]));
                readers.close(third);
                done.send((byte, third)).ok();
            });
            // Always release the blocked operation, even on a regression.
            let observed = result.recv_timeout(timeout);
            release.send(()).unwrap();
            let (byte, third) = observed.expect("second reader blocked on the first");
            assert_eq!(byte, Some(4));
            assert!(third > second);
        });
        assert_eq!(readers.with(second, |_| ()), None);
        assert_eq!(readers.with(first, |cursor| cursor.position()), Some(0));
        readers.close(first);
    }

    #[test]
    fn close_retires_pending_lookups_without_reusing_handles() {
        let readers = Readers::new();
        let handles: Vec<_> = (0..32).map(|i| readers.insert(i)).collect();
        assert!(handles.iter().all(|id| *id != 0));
        assert_eq!(readers.insert(32), 0);
        let id = handles[3];
        let pending = readers.lookup(id).unwrap();
        readers
            .with(id, |value| {
                assert!(matches!(
                    pending.try_lock(),
                    Err(std::sync::TryLockError::WouldBlock)
                ));
                *value += 1;
            })
            .unwrap();
        readers.close(id);
        let fresh = readers.insert(99);
        assert!(fresh > handles[31]);
        readers.close(id);
        assert!(pending.lock().unwrap().is_none());
        assert!(readers.with(id, |_| ()).is_none());
        assert_eq!(readers.with(fresh, |value| *value), Some(99));
    }
}
