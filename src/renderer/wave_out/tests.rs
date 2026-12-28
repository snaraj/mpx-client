// The real producer runs against a deterministic device during unit tests.
// Integration builds link WinMM on Windows, including the ignored drain test.
#![allow(non_snake_case)]
use super::*;
use std::cell::RefCell;
use std::io::Cursor;

#[derive(Default)]
struct Device {
    pending: Vec<*mut Header>,
    bytes: Vec<u8>,
    attempts: usize,
    resets: usize,
    closes: usize,
    fail_write: bool,
    fail_close: bool,
}

thread_local! {static DEVICE: RefCell<Device> = RefCell::default();}

pub(super) unsafe fn waveOutOpen(
    handle: *mut Handle,
    id: u32,
    spec: *const WaveFormat,
    callback: usize,
    user: usize,
    flags: u32,
) -> u32 {
    assert_eq!((id, callback, user, flags), (u32::MAX, 0, 0, 0));
    // SAFETY: producer supplies a valid initialized format and writable output.
    unsafe {
        let fmt = *spec;
        assert_eq!(
            (
                fmt.tag,
                fmt.rate,
                fmt.channels,
                fmt.bits,
                fmt.bytes_sec,
                fmt.align,
                fmt.extra
            ),
            (0xfffe, 48_000, 2, 24, 288_000, 6, 22)
        );
        assert_eq!((fmt.valid, fmt.speakers), (24, 3));
        *handle = std::ptr::dangling_mut();
    }
    0
}

pub(super) unsafe fn waveOutPrepareHeader(_: Handle, block: *mut Header, size: u32) -> u32 {
    assert_eq!(size, HEADER_BYTES);
    DEVICE.with_borrow_mut(|d| {
        assert!(d.pending.len() < SLOTS && !d.pending.contains(&block));
        d.pending.push(block);
    });
    0
}

pub(super) unsafe fn waveOutWrite(_: Handle, block: *mut Header, _: u32) -> u32 {
    DEVICE.with_borrow_mut(|d| {
        assert!(d.pending.contains(&block));
        if d.fail_write {
            return 1;
        }
        // SAFETY: the prepared block owns initialized samples until reclaimed.
        unsafe {
            let bytes = (*block).length as usize;
            assert!(bytes != 0 && bytes <= FRAMES * 6 && bytes.is_multiple_of(6));
            d.bytes
                .extend_from_slice(std::slice::from_raw_parts((*block).data, bytes));
        }
        0
    })
}

pub(super) unsafe fn waveOutUnprepareHeader(_: Handle, block: *mut Header, _: u32) -> u32 {
    DEVICE.with_borrow_mut(|d| {
        let position = d.pending.iter().position(|&p| p == block).unwrap();
        d.attempts += 1;
        if d.attempts == 1 && d.resets == 0 {
            return STILL_PLAYING;
        }
        d.pending.remove(position);
        0
    })
}

pub(super) unsafe fn waveOutReset(_: Handle) -> u32 {
    DEVICE.with_borrow_mut(|d| d.resets += 1);
    0
}

pub(super) unsafe fn waveOutClose(_: Handle) -> u32 {
    DEVICE.with_borrow_mut(|d| {
        assert!(d.pending.is_empty());
        d.closes += 1;
        if d.fail_close { 1 } else { 0 }
    })
}

fn track(data: Vec<u8>) -> Wave<Cursor<Vec<u8>>> {
    Wave {
        frames: (data.len() / 6) as u64,
        source: Cursor::new(data),
        format: Format {
            channels: 2,
            sample_rate: 48_000,
            bits: 24,
        },
        data_start: 0,
        next: Some(0),
    }
}

#[test]
fn partial_and_reused_blocks_preserve_audio_until_drain() {
    for count in [1, FRAMES, FRAMES * 7 + 3] {
        DEVICE.replace(Device::default());
        let bytes: Vec<_> = (0..count * 6).map(|i| i as u8).collect();
        assert_eq!(
            output(track(bytes.clone()), || true, None).unwrap(),
            count as u64
        );
        DEVICE.with_borrow(|d| {
            assert_eq!(d.bytes, bytes);
            assert_eq!(
                (d.resets, d.closes, d.attempts),
                (0, 1, count.div_ceil(FRAMES) + 1)
            );
        });
    }
}

#[test]
fn stop_while_waiting_and_output_errors_never_report_drain() {
    for mode in ["stop", "write", "close", "read"] {
        DEVICE.replace(Device {
            fail_write: mode == "write",
            fail_close: mode == "close",
            ..Device::default()
        });
        let mut wave = track(vec![1; FRAMES * 6 * 4]);
        if mode == "read" {
            wave.frames += 1;
        }
        let mut trace = Trace::new();
        let err = output(
            wave,
            || mode != "stop" || DEVICE.with_borrow(|d| d.attempts == 0),
            Some(&mut trace),
        )
        .unwrap_err();
        let expected = match mode {
            "write" => "output.write",
            "close" => "output.close",
            "read" => "input.read",
            _ => "cancelled",
        };
        let text = trace.finish(&Err(err.kind().into()));
        assert!(text.contains(expected) && !text.contains("output.drain"));
        if mode == "stop" {
            assert_eq!(err.kind(), io::ErrorKind::Interrupted);
        }
        DEVICE.with_borrow(|d| {
            assert!(d.pending.is_empty());
            assert_eq!(d.resets, 1);
            assert_eq!(d.closes, if mode == "close" { 2 } else { 1 });
        });
    }
}

#[test]
fn local_paths_preserve_wide_names_and_refuse_special_targets() {
    let valid = |s: &str| local_path(&s.encode_utf16().collect::<Vec<_>>());
    assert!(valid(r"c:\演奏\track one.wav"));
    let mut unusual = r"C:\x".encode_utf16().collect::<Vec<_>>();
    unusual.push(0xd800);
    assert!(local_path(&unusual));
    unusual.resize(32763, 70);
    assert!(!local_path(&unusual));
    for path in [
        r"C:\",
        r"C:track.wav",
        r"\\server\share\a.wav",
        r"\\.\pipe\audio",
        r"\\?\C:\x",
        r"C:\.\x",
        r"C:\..\x",
        r"C:\x:stream",
        r"C:\x. ",
        r"C:\\x",
        r"C:\a/b",
        "C:\\a\0b",
    ] {
        assert!(!valid(path));
    }
}
