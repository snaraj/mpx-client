//! One explicit Explorer drop or a single file chosen in the system dialog.
//! The audio producer never dispatches UI messages or touches a window handle.
use mpx_client::renderer::{diagnose_while, play_while};
use std::ffi::{OsString, c_void};
use std::os::windows::ffi::{OsStrExt, OsStringExt};
use std::path::{Path, PathBuf};
use std::ptr::{null, null_mut};
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;
use std::time::Duration;

type Handle = *mut c_void;
type Result<T> = std::result::Result<T, &'static str>;
type Wide = *const u16;

#[repr(C)]
#[cfg_attr(target_pointer_width = "32", repr(packed))]
struct OpenFileName {
    size: u32,
    owner: Handle,
    instance: Handle,
    filter: Wide,
    custom_filter: *mut u16,
    custom_capacity: u32,
    filter_index: u32,
    file: *mut u16,
    capacity: u32,
    file_title: *mut u16,
    title_capacity: u32,
    directory: Wide,
    title: Wide,
    flags: u32,
    offset: u16,
    extension: u16,
    default_extension: Wide,
    data: isize,
    hook: Handle,
    template: Wide,
    reserved: Handle,
    unused: u32,
    extra: u32,
}

#[repr(C)]
struct WindowClass {
    style: u32,
    procedure: unsafe extern "system" fn(Handle, u32, usize, isize) -> isize,
    extra_class: i32,
    extra_window: i32,
    instance: Handle,
    icon: Handle,
    cursor: Handle,
    background: Handle,
    menu: Wide,
    name: Wide,
}

#[repr(C)]
struct Message {
    window: Handle,
    message: u32,
    w: usize,
    l: isize,
    time: u32,
    point: [i32; 2],
    private: u32,
}

#[cfg(target_pointer_width = "64")]
const _: () = {
    assert!(size_of::<OpenFileName>() == 152);
    assert!(size_of::<WindowClass>() == 72);
    assert!(size_of::<Message>() == 48);
};

#[link(name = "comdlg32")]
unsafe extern "system" {
    fn GetOpenFileNameW(info: *mut OpenFileName) -> i32;
    fn CommDlgExtendedError() -> u32;
}

#[link(name = "kernel32")]
unsafe extern "system" {
    fn GetModuleHandleW(name: Wide) -> Handle;
}

#[link(name = "user32")]
unsafe extern "system" {
    fn MessageBoxW(window: Handle, text: Wide, title: Wide, style: u32) -> i32;
    fn LoadCursorW(instance: Handle, name: Wide) -> Handle;
    fn RegisterClassW(class: *const WindowClass) -> u16;
    fn CreateWindowExW(
        ex: u32,
        class: Wide,
        title: Wide,
        style: u32,
        x: i32,
        y: i32,
        width: i32,
        height: i32,
        parent: Handle,
        menu: Handle,
        instance: Handle,
        param: Handle,
    ) -> Handle;
    fn DefWindowProcW(window: Handle, message: u32, w: usize, l: isize) -> isize;
    fn IsWindow(window: Handle) -> i32;
    fn DestroyWindow(window: Handle) -> i32;
    fn SetFocus(window: Handle) -> Handle;
    fn PeekMessageW(msg: *mut Message, window: Handle, first: u32, last: u32, remove: u32) -> i32;
    fn TranslateMessage(msg: *const Message) -> i32;
    fn DispatchMessageW(msg: *const Message) -> isize;
}

fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain([0]).collect()
}

pub fn error(message: &str) {
    // SAFETY: both wide strings outlive this synchronous call.
    unsafe {
        MessageBoxW(
            null_mut(),
            wide(message).as_ptr(),
            wide("MPX").as_ptr(),
            0x10,
        );
    }
}

fn choose() -> Result<Option<PathBuf>> {
    let mut buffer = vec![0; 32768];
    let filter = wide("PCM WAV files\0*.wav\0");
    let title = wide("Choose a WAV to play in MPX");
    // SAFETY: optional fields consist only of nullable pointers or integers.
    let mut dialog: OpenFileName = unsafe { std::mem::zeroed() };
    dialog.size = size_of::<OpenFileName>() as u32;
    dialog.filter = filter.as_ptr();
    dialog.file = buffer.as_mut_ptr();
    dialog.capacity = buffer.len() as u32;
    dialog.title = title.as_ptr();
    // Hide read-only, keep cwd, require an existing path and file, hide Network,
    // use Explorer, do not dereference shortcuts or add the path to Recent.
    dialog.flags = 4 | 8 | 0x1000 | 0x800 | 0x20000 | 0x80000 | 0x100000 | 0x2000000;
    // SAFETY: a single selection writes into the live, bounded UTF-16 buffer.
    if unsafe { GetOpenFileNameW(&mut dialog) } == 0 {
        // SAFETY: the dialog has just returned. Zero means user cancellation.
        if unsafe { CommDlgExtendedError() } == 0 {
            return Ok(None);
        }
        return Err("The file picker could not open. Drop one local WAV onto MPX instead.");
    }
    let n = buffer
        .iter()
        .position(|&c| c == 0)
        .ok_or("File name too long.")?;
    Ok(Some(OsString::from_wide(&buffer[..n]).into()))
}

unsafe extern "system" fn procedure(window: Handle, message: u32, w: usize, l: isize) -> isize {
    if message == 0x111 && w == 1 {
        // WM_COMMAND, Stop button, BN_CLICKED
        // SAFETY: destroy the window on its owning thread.
        unsafe {
            DestroyWindow(window);
        }
        return 0;
    }
    // SAFETY: forward unhandled messages unchanged, including WM_CLOSE.
    unsafe { DefWindowProcW(window, message, w, l) }
}

struct Player(Handle);

impl Player {
    fn show(file: &Path) -> Result<Self> {
        let name = wide("MPX.Local.Player");
        let mut title = wide("MPX  —  ");
        title.pop();
        title.extend(
            file.file_name()
                .ok_or("Choose a local WAV file.")?
                .encode_wide(),
        );
        title.push(0);
        let failure = "The player window could not open.";
        // SAFETY: strings are NUL-terminated, all controls are created by this
        // thread, and the registered procedure remains valid for process life.
        unsafe {
            let instance = GetModuleHandleW(null());
            let class = WindowClass {
                style: 0,
                procedure,
                extra_class: 0,
                extra_window: 0,
                instance,
                icon: null_mut(),
                cursor: LoadCursorW(null_mut(), 32512 as Wide),
                background: 16 as Handle,
                menu: null(),
                name: name.as_ptr(),
            };
            if instance.is_null() || RegisterClassW(&class) == 0 {
                return Err(failure);
            }
            // Visible, caption, system menu and minimize box. Use desktop placement.
            let window = CreateWindowExW(
                0,
                name.as_ptr(),
                title.as_ptr(),
                0x10ca0000,
                i32::MIN,
                i32::MIN,
                360,
                126,
                null_mut(),
                null_mut(),
                instance,
                null_mut(),
            );
            if window.is_null() {
                return Err(failure);
            }
            let player = Self(window);
            let stop = CreateWindowExW(
                0,
                wide("BUTTON").as_ptr(),
                wide("Stop playback").as_ptr(),
                0x50010001,
                24,
                18,
                290,
                40,
                window,
                1 as Handle,
                instance,
                null_mut(),
            );
            if stop.is_null() {
                return Err(failure);
            }
            SetFocus(stop);
            Ok(player)
        }
    }

    fn active(&self) -> bool {
        // SAFETY: PeekMessage fills MSG on success. Only dispatch messages on
        // this GUI thread. Bound work per pump to recheck completion.
        unsafe {
            let mut msg: Message = std::mem::zeroed();
            for _ in 0..32 {
                if PeekMessageW(&mut msg, null_mut(), 0, 0, 1) == 0 {
                    break;
                }
                if msg.message == 0x12 || (msg.message == 0x100 && matches!(msg.w, 13 | 27)) {
                    return false;
                }
                TranslateMessage(&msg);
                DispatchMessageW(&msg);
            }
            IsWindow(self.0) != 0
        }
    }
}

impl Drop for Player {
    fn drop(&mut self) {
        // SAFETY: The Stop button or Close may already have destroyed it.
        unsafe {
            if IsWindow(self.0) != 0 {
                DestroyWindow(self.0);
            }
        }
    }
}

pub fn run() -> Result<()> {
    let mut args = std::env::args_os().skip(1);
    let (file, report) = match (args.next(), args.next(), args.next()) {
        (None, None, None) => match choose()? {
            None => return Ok(()),
            Some(file) => (file, false),
        },
        (Some(file), None, None) if !file.is_empty() => (PathBuf::from(file), false),
        (Some(flag), Some(file), None) if flag == "--diagnostics" && !file.is_empty() => {
            (PathBuf::from(file), true)
        }
        _ => return Err("Drop one local WAV at a time."),
    };
    let player = Player::show(&file)?;
    let active = AtomicBool::new(true);
    let (result, evidence) = thread::scope(|scope| {
        let audio = scope.spawn(|| {
            let running = || active.load(Ordering::Relaxed);
            if report {
                let (outcome, text) = diagnose_while(&file, running);
                (outcome, Some(text))
            } else {
                (play_while(&file, running), None)
            }
        });
        while !audio.is_finished() {
            if !player.active() {
                active.store(false, Ordering::Relaxed);
                break;
            }
            thread::sleep(Duration::from_millis(8));
        }
        audio
            .join()
            .map_err(|_| "The audio service stopped unexpectedly.")
    })?;
    drop(player);
    if let Some(text) = evidence {
        // SAFETY: only the bounded report and a fixed title are borrowed
        // throughout a synchronous call on the UI thread, after playback.
        unsafe {
            MessageBoxW(
                null_mut(),
                wide(&text).as_ptr(),
                wide("MPX diagnostics").as_ptr(),
                0x40,
            );
        }
    }
    match result {
        Ok(_) => Ok(()),
        Err(e) if e.kind() == std::io::ErrorKind::Interrupted => Ok(()),
        Err(e)
            if matches!(
                e.kind(),
                std::io::ErrorKind::InvalidData | std::io::ErrorKind::UnexpectedEof
            ) =>
        {
            Err("Choose an uncompressed mono or stereo PCM WAV with 16 or 24 bits per sample.")
        }
        Err(_) => Err(
            "MPX could not play this file. Check your audio output and choose a WAV stored on a local drive.",
        ),
    }
}
