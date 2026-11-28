#![allow(clippy::not_unsafe_ptr_arg_deref)]

use obplayer_core::audio::engine::HostCommand;
use obplayer_core::audio::{
    EqConfig, OutputMode, QueuedTrack, ReplayGainMode, SleepTimerMode, TELEMETRY_LEN,
};
use obplayer_core::scanner::load_local_thumbnail;
use obplayer_core::ObPlayerCore;
use serde::Deserialize;
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::path::{Path, PathBuf};
use std::ptr;

pub struct ObPlayerHandle {
    core: ObPlayerCore,
}

fn cstr_to_str<'a>(ptr: *const c_char) -> Option<&'a str> {
    if ptr.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(ptr) }.to_str().ok()
}

fn to_c_string<T: serde::Serialize>(val: &T) -> *mut c_char {
    match serde_json::to_string(val) {
        Ok(s) => match CString::new(s) {
            Ok(cs) => cs.into_raw(),
            Err(_) => ptr::null_mut(),
        },
        Err(_) => ptr::null_mut(),
    }
}

#[no_mangle]
pub extern "C" fn obplayer_init(data_dir_utf8: *const c_char) -> *mut ObPlayerHandle {
    let dir = cstr_to_str(data_dir_utf8)
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from);
    match ObPlayerCore::init(dir) {
        Ok(core) => Box::into_raw(Box::new(ObPlayerHandle { core })),
        Err(_) => ptr::null_mut(),
    }
}

#[no_mangle]
pub extern "C" fn obplayer_shutdown(handle: *mut ObPlayerHandle) {
    if handle.is_null() {
        return;
    }
    let boxed = unsafe { Box::from_raw(handle) };
    let _ = boxed.core.save_session_now();
    drop(boxed);
}

#[no_mangle]
pub extern "C" fn obplayer_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        unsafe {
            let _ = CString::from_raw(ptr);
        }
    }
}

#[no_mangle]
pub extern "C" fn obplayer_free_bytes(ptr: *mut u8, len: usize) {
    if !ptr.is_null() && len > 0 {
        unsafe {
            let _ = Vec::from_raw_parts(ptr, len, len);
        }
    }
}

#[no_mangle]
pub extern "C" fn obplayer_poll_telemetry(handle: *mut ObPlayerHandle, out_ptr: *mut f32) {
    if handle.is_null() || out_ptr.is_null() {
        return;
    }
    let h = unsafe { &*handle };
    let slice = unsafe { std::slice::from_raw_parts_mut(out_ptr, TELEMETRY_LEN) };
    let arr: &mut [f32; TELEMETRY_LEN] = slice.try_into().expect("telemetry slice len");
    h.core.poll_telemetry(arr);
}

#[no_mangle]
pub extern "C" fn obplayer_get_state_json(handle: *mut ObPlayerHandle) -> *mut c_char {
    if handle.is_null() {
        return ptr::null_mut();
    }
    let h = unsafe { &*handle };
    to_c_string(&h.core.get_state())
}

#[no_mangle]
pub extern "C" fn obplayer_list_devices_json(handle: *mut ObPlayerHandle) -> *mut c_char {
    if handle.is_null() {
        return ptr::null_mut();
    }
    let h = unsafe { &*handle };
    to_c_string(&h.core.list_output_devices())
}

#[no_mangle]
pub extern "C" fn obplayer_scan_folder(
    handle: *mut ObPlayerHandle,
    folder_utf8: *const c_char,
) -> *mut c_char {
    if handle.is_null() {
        return ptr::null_mut();
    }
    let Some(folder) = cstr_to_str(folder_utf8) else {
        return ptr::null_mut();
    };
    let h = unsafe { &*handle };
    match h.core.scan_folder(folder) {
        Ok(report) => to_c_string(&report),
        Err(e) => to_c_string(&serde_json::json!({ "error": e.to_string() })),
    }
}

#[no_mangle]
pub extern "C" fn obplayer_list_folders_json(handle: *mut ObPlayerHandle) -> *mut c_char {
    if handle.is_null() {
        return ptr::null_mut();
    }
    let h = unsafe { &*handle };
    match h.core.list_folders() {
        Ok(folders) => to_c_string(&folders),
        Err(_) => ptr::null_mut(),
    }
}

#[no_mangle]
pub extern "C" fn obplayer_query_tracks_json(
    handle: *mut ObPlayerHandle,
    search_utf8: *const c_char,
    limit: i64,
    offset: i64,
) -> *mut c_char {
    if handle.is_null() {
        return ptr::null_mut();
    }
    let search = cstr_to_str(search_utf8).unwrap_or("");
    let h = unsafe { &*handle };
    match h.core.query_tracks(search, limit.max(1), offset.max(0)) {
        Ok(tracks) => to_c_string(&tracks),
        Err(_) => ptr::null_mut(),
    }
}

#[no_mangle]
pub extern "C" fn obplayer_track_count(handle: *mut ObPlayerHandle) -> i64 {
    if handle.is_null() {
        return 0;
    }
    let h = unsafe { &*handle };
    h.core.track_count().unwrap_or(0)
}

#[no_mangle]
pub extern "C" fn obplayer_load_thumbnail(
    path_utf8: *const c_char,
    max_dim: u32,
    out_len: *mut usize,
) -> *mut u8 {
    if out_len.is_null() {
        return ptr::null_mut();
    }
    unsafe { *out_len = 0 };
    let Some(path) = cstr_to_str(path_utf8) else {
        return ptr::null_mut();
    };
    let Some(mut bytes) = load_local_thumbnail(Path::new(path), max_dim.max(32)) else {
        return ptr::null_mut();
    };
    bytes.shrink_to_fit();
    let len = bytes.len();
    let ptr = bytes.as_mut_ptr();
    std::mem::forget(bytes);
    unsafe { *out_len = len };
    ptr
}

#[derive(Deserialize)]
#[serde(tag = "cmd", rename_all = "snake_case")]
enum FfiCommand {
    PlayTrack {
        track: QueuedTrack,
        queue: Option<Vec<QueuedTrack>>,
        queue_index: Option<usize>,
    },
    SetQueue {
        queue: Vec<QueuedTrack>,
        queue_index: Option<usize>,
    },
    EnqueueNext {
        track: QueuedTrack,
    },
    EnqueueEnd {
        track: QueuedTrack,
    },
    Play,
    Pause,
    TogglePlayPause,
    Stop,
    Next,
    Prev,
    Seek {
        secs: f64,
    },
    SetVolume {
        volume: f32,
    },
    SetMuted {
        muted: bool,
    },
    SetOutputMode {
        mode: OutputMode,
    },
    SetOutputDevice {
        device: Option<String>,
    },
    SetReplayGain {
        mode: ReplayGainMode,
        preamp_db: f32,
    },
    SetEq {
        eq: EqConfig,
    },
    SetCrossfade {
        secs: f32,
        smart: bool,
    },
    SetSleepTimer {
        mode: SleepTimerMode,
    },
}

#[no_mangle]
pub extern "C" fn obplayer_command_json(
    handle: *mut ObPlayerHandle,
    cmd_json_utf8: *const c_char,
) -> i32 {
    if handle.is_null() {
        return -1;
    }
    let Some(json) = cstr_to_str(cmd_json_utf8) else {
        return -2;
    };
    let Ok(cmd) = serde_json::from_str::<FfiCommand>(json) else {
        return -3;
    };
    let h = unsafe { &*handle };
    let host_cmd = match cmd {
        FfiCommand::PlayTrack {
            track,
            queue,
            queue_index,
        } => HostCommand::PlayTrack {
            track,
            queue,
            queue_index,
        },
        FfiCommand::SetQueue { queue, queue_index } => HostCommand::SetQueue { queue, queue_index },
        FfiCommand::EnqueueNext { track } => HostCommand::EnqueueNext(track),
        FfiCommand::EnqueueEnd { track } => HostCommand::EnqueueEnd(track),
        FfiCommand::Play => HostCommand::Play,
        FfiCommand::Pause => HostCommand::Pause,
        FfiCommand::TogglePlayPause => HostCommand::TogglePlayPause,
        FfiCommand::Stop => HostCommand::Stop,
        FfiCommand::Next => HostCommand::Next,
        FfiCommand::Prev => HostCommand::Prev,
        FfiCommand::Seek { secs } => HostCommand::Seek(secs),
        FfiCommand::SetVolume { volume } => HostCommand::SetVolume(volume),
        FfiCommand::SetMuted { muted } => HostCommand::SetMuted(muted),
        FfiCommand::SetOutputMode { mode } => HostCommand::SetOutputMode(mode),
        FfiCommand::SetOutputDevice { device } => HostCommand::SetOutputDevice(device),
        FfiCommand::SetReplayGain { mode, preamp_db } => {
            HostCommand::SetReplayGain { mode, preamp_db }
        }
        FfiCommand::SetEq { eq } => HostCommand::SetEq(eq),
        FfiCommand::SetCrossfade { secs, smart } => HostCommand::SetCrossfade { secs, smart },
        FfiCommand::SetSleepTimer { mode } => HostCommand::SetSleepTimer(mode),
    };
    h.core.send_command(host_cmd);
    0
}

#[no_mangle]
pub extern "C" fn obplayer_save_session(handle: *mut ObPlayerHandle) -> i32 {
    if handle.is_null() {
        return -1;
    }
    let h = unsafe { &*handle };
    if h.core.save_session_now().is_ok() {
        0
    } else {
        -2
    }
}

#[no_mangle]
pub extern "C" fn obplayer_save_device_eq(
    handle: *mut ObPlayerHandle,
    device_utf8: *const c_char,
    eq_json_utf8: *const c_char,
) -> i32 {
    if handle.is_null() {
        return -1;
    }
    let Some(dev) = cstr_to_str(device_utf8) else {
        return -2;
    };
    let Some(eq_json) = cstr_to_str(eq_json_utf8) else {
        return -3;
    };
    let Ok(eq) = serde_json::from_str::<EqConfig>(eq_json) else {
        return -4;
    };
    let h = unsafe { &*handle };
    if h.core.save_device_eq_preset(dev, &eq).is_ok() {
        0
    } else {
        -5
    }
}

#[no_mangle]
pub extern "C" fn obplayer_load_device_eq(
    handle: *mut ObPlayerHandle,
    device_utf8: *const c_char,
) -> *mut c_char {
    if handle.is_null() {
        return ptr::null_mut();
    }
    let Some(dev) = cstr_to_str(device_utf8) else {
        return ptr::null_mut();
    };
    let h = unsafe { &*handle };
    match h.core.load_device_eq_preset(dev) {
        Ok(Some(eq)) => to_c_string(&eq),
        _ => ptr::null_mut(),
    }
}

#[no_mangle]
pub extern "C" fn obplayer_pick_folder() -> *mut c_char {
    let Some(path) = rfd::FileDialog::new()
        .set_title("Select Local Music Folder")
        .pick_folder()
    else {
        return ptr::null_mut();
    };
    let s = path.to_string_lossy().to_string();
    match CString::new(s) {
        Ok(cs) => cs.into_raw(),
        Err(_) => ptr::null_mut(),
    }
}
