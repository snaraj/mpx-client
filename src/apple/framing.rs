//! Borrow an authenticated input for exactly one response. The owner handles
//! timeouts, cancellation, shutdown and all semantic checks.
use crate::framing::{CATALOG_BYTES, Framer, PROBE_BYTES, Reply};
use std::ffi::c_void;

type Receive = unsafe extern "C" fn(*mut c_void, *mut u8, u32) -> i32;

/// # Safety
/// Supply capacity initialized, exclusive bytes at frame. The callback and
/// context must stay live for this call. Each callback borrows only chunk.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mpx_stream_receive(
    context: *mut c_void,
    receive: Option<Receive>,
    expected_audio: u32,
    frame: *mut u8,
    capacity: u32,
) -> i32 {
    let Some(receive) = receive else {
        return -1;
    };
    let capacity = capacity as usize;
    let valid = match expected_audio {
        0 => matches!(capacity, PROBE_BYTES | CATALOG_BYTES),
        1..=131_072 => capacity == expected_audio as usize + 520,
        _ => false,
    };
    if !valid || context.is_null() || frame.is_null() {
        return -1;
    }
    // SAFETY: the C caller guarantees exclusive, initialized storage for
    // this call. The callback sees only the separate stack buffer.
    let output = unsafe { std::slice::from_raw_parts_mut(frame, capacity) };
    let result = match (expected_audio, capacity) {
        (0, PROBE_BYTES) => Framer::new(Reply::Probe, output),
        (0, CATALOG_BYTES) => Framer::new(Reply::Catalog, output),
        _ => Framer::native_audio(expected_audio, output),
    };
    let Ok(mut framer) = result else {
        return -1;
    };

    let mut chunk = [0; 32_768];
    loop {
        let limit = chunk.len().min(framer.remaining());
        // SAFETY: the synchronous callback borrows at most limit writable
        // bytes and cannot retain their pointer or access the output frame.
        let n = unsafe { receive(context, chunk.as_mut_ptr(), limit as u32) };
        if n <= 0 || n as usize > limit {
            return -1;
        }
        match framer.push(&chunk[..n as usize], false) {
            Ok(Some(reply)) => return reply.len() as i32,
            Ok(None) => continue,
            Err(_) => return -1,
        }
    }
}
