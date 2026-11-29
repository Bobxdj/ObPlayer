#![allow(clippy::not_unsafe_ptr_arg_deref)]

use obplayer_core::audio::engine::HostCommand;
use obplayer_core::audio::{
    EqConfig, OutputMode, QueuedTrack, RepeatMode, ReplayGainMode, SleepTimerMode, TELEMETRY_LEN,
};
use obplayer_core::db::{
    AudioMatchOverrideDto, DesktopSettingsDto, MediaVisualSettingsDto, OnlineSettingsDto,
    SmartPlaylistDto,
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
pub extern "C" fn obplayer_get_state_summary_json(handle: *mut ObPlayerHandle) -> *mut c_char {
    if handle.is_null() {
        return ptr::null_mut();
    }
    let h = unsafe { &*handle };
    to_c_string(&h.core.get_state_summary())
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
    SetPlaybackSpeed {
        speed: f32,
    },
    SetRepeat {
        mode: RepeatMode,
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
        FfiCommand::SetPlaybackSpeed { speed } => HostCommand::SetPlaybackSpeed(speed),
        FfiCommand::SetRepeat { mode } => HostCommand::SetRepeat(mode),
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

// --- Milestone 2 FFI Endpoints ---

#[no_mangle]
pub extern "C" fn obplayer_resolve_and_play_json(
    handle: *mut ObPlayerHandle,
    payload_json_utf8: *const c_char,
) -> *mut c_char {
    if handle.is_null() {
        return ptr::null_mut();
    }
    let Some(json) = cstr_to_str(payload_json_utf8) else {
        return ptr::null_mut();
    };
    #[derive(Deserialize)]
    struct Req {
        track: QueuedTrack,
        queue: Option<Vec<QueuedTrack>>,
        queue_index: Option<usize>,
    }
    let Ok(req) = serde_json::from_str::<Req>(json) else {
        return ptr::null_mut();
    };
    let h = unsafe { &*handle };
    match h.core.resolve_and_play(req.track, req.queue, req.queue_index) {
        Ok(res) => to_c_string(&res),
        Err(e) => to_c_string(&serde_json::json!({ "error": e.to_string() })),
    }
}

#[no_mangle]
pub extern "C" fn obplayer_search_hifi_json(
    handle: *mut ObPlayerHandle,
    query_utf8: *const c_char,
) -> *mut c_char {
    if handle.is_null() {
        return ptr::null_mut();
    }
    let q = cstr_to_str(query_utf8).unwrap_or("");
    let h = unsafe { &*handle };
    match h.core.search_hifi(q) {
        Ok(list) => to_c_string(&list),
        Err(_) => to_c_string(&Vec::<serde_json::Value>::new()),
    }
}

#[no_mangle]
pub extern "C" fn obplayer_search_ytm_json(
    handle: *mut ObPlayerHandle,
    query_utf8: *const c_char,
) -> *mut c_char {
    if handle.is_null() {
        return ptr::null_mut();
    }
    let q = cstr_to_str(query_utf8).unwrap_or("");
    let h = unsafe { &*handle };
    match h.core.search_ytm(q) {
        Ok(list) => to_c_string(&list),
        Err(_) => to_c_string(&Vec::<serde_json::Value>::new()),
    }
}

#[no_mangle]
pub extern "C" fn obplayer_import_ytm_query(
    handle: *mut ObPlayerHandle,
    query_utf8: *const c_char,
) -> i32 {
    if handle.is_null() {
        return -1;
    }
    let q = cstr_to_str(query_utf8).unwrap_or("");
    let h = unsafe { &*handle };
    h.core.import_ytm_search_to_library(q).map(|c| c as i32).unwrap_or(-1)
}

#[no_mangle]
pub extern "C" fn obplayer_download_hifi_flac(
    handle: *mut ObPlayerHandle,
    payload_json_utf8: *const c_char,
) -> *mut c_char {
    if handle.is_null() {
        return ptr::null_mut();
    }
    let Some(json) = cstr_to_str(payload_json_utf8) else {
        return ptr::null_mut();
    };
    #[derive(Deserialize)]
    struct Req {
        track_id: String,
        title: String,
        artist: String,
        album: String,
        cover_url: Option<String>,
    }
    let Ok(req) = serde_json::from_str::<Req>(json) else {
        return ptr::null_mut();
    };
    let h = unsafe { &*handle };
    match h.core.download_hifi_flac(
        &req.track_id,
        &req.title,
        &req.artist,
        &req.album,
        req.cover_url.as_deref(),
    ) {
        Ok(path) => to_c_string(&serde_json::json!({ "path": path })),
        Err(e) => to_c_string(&serde_json::json!({ "error": e.to_string() })),
    }
}

#[no_mangle]
pub extern "C" fn obplayer_spotify_connect(
    handle: *mut ObPlayerHandle,
    client_id_utf8: *const c_char,
    redirect_uri_utf8: *const c_char,
) -> *mut c_char {
    if handle.is_null() {
        return ptr::null_mut();
    }
    let cid = cstr_to_str(client_id_utf8).unwrap_or("");
    let uri = cstr_to_str(redirect_uri_utf8).unwrap_or("http://127.0.0.1:43821/callback");
    let h = unsafe { &*handle };
    match h.core.spotify_connect_pkce(cid, uri) {
        Ok(msg) => to_c_string(&serde_json::json!({ "status": msg })),
        Err(e) => to_c_string(&serde_json::json!({ "error": e.to_string() })),
    }
}

#[no_mangle]
pub extern "C" fn obplayer_spotify_sync(handle: *mut ObPlayerHandle) -> *mut c_char {
    if handle.is_null() {
        return ptr::null_mut();
    }
    let h = unsafe { &*handle };
    match h.core.spotify_sync() {
        Ok(rep) => to_c_string(&rep),
        Err(e) => to_c_string(&serde_json::json!({ "error": e.to_string() })),
    }
}

#[no_mangle]
pub extern "C" fn obplayer_spotify_import_url(
    handle: *mut ObPlayerHandle,
    url_utf8: *const c_char,
) -> *mut c_char {
    if handle.is_null() {
        return ptr::null_mut();
    }
    let url = cstr_to_str(url_utf8).unwrap_or("");
    let h = unsafe { &*handle };
    match h.core.spotify_import_playlist_url(url) {
        Ok(count) => to_c_string(&serde_json::json!({ "imported": count })),
        Err(e) => to_c_string(&serde_json::json!({ "error": e.to_string() })),
    }
}

#[no_mangle]
pub extern "C" fn obplayer_save_override_json(
    handle: *mut ObPlayerHandle,
    ov_json_utf8: *const c_char,
) -> i32 {
    if handle.is_null() {
        return -1;
    }
    let Some(json) = cstr_to_str(ov_json_utf8) else {
        return -2;
    };
    let Ok(ov) = serde_json::from_str::<AudioMatchOverrideDto>(json) else {
        return -3;
    };
    let h = unsafe { &*handle };
    if h.core.save_audio_match_override(&ov).is_ok() {
        0
    } else {
        -4
    }
}

#[no_mangle]
pub extern "C" fn obplayer_hifi_instances_json(handle: *mut ObPlayerHandle) -> *mut c_char {
    if handle.is_null() {
        return ptr::null_mut();
    }
    let h = unsafe { &*handle };
    match h.core.list_hifi_instances() {
        Ok(list) => to_c_string(&list),
        Err(_) => ptr::null_mut(),
    }
}

#[no_mangle]
pub extern "C" fn obplayer_upsert_hifi_instance(
    handle: *mut ObPlayerHandle,
    url_utf8: *const c_char,
    priority: i32,
    enabled: bool,
) -> i32 {
    if handle.is_null() {
        return -1;
    }
    let Some(url) = cstr_to_str(url_utf8) else {
        return -2;
    };
    let h = unsafe { &*handle };
    if h.core.upsert_hifi_instance(url, priority, enabled).is_ok() {
        0
    } else {
        -3
    }
}

#[no_mangle]
pub extern "C" fn obplayer_remove_hifi_instance(
    handle: *mut ObPlayerHandle,
    url_utf8: *const c_char,
) -> i32 {
    if handle.is_null() {
        return -1;
    }
    let Some(url) = cstr_to_str(url_utf8) else {
        return -2;
    };
    let h = unsafe { &*handle };
    if h.core.remove_hifi_instance(url).is_ok() {
        0
    } else {
        -3
    }
}

#[no_mangle]
pub extern "C" fn obplayer_get_online_settings_json(handle: *mut ObPlayerHandle) -> *mut c_char {
    if handle.is_null() {
        return ptr::null_mut();
    }
    let h = unsafe { &*handle };
    match h.core.load_online_settings() {
        Ok(s) => to_c_string(&s),
        Err(_) => ptr::null_mut(),
    }
}

#[no_mangle]
pub extern "C" fn obplayer_save_online_settings_json(
    handle: *mut ObPlayerHandle,
    json_utf8: *const c_char,
) -> i32 {
    if handle.is_null() {
        return -1;
    }
    let Some(json) = cstr_to_str(json_utf8) else {
        return -2;
    };
    let Ok(s) = serde_json::from_str::<OnlineSettingsDto>(json) else {
        return -3;
    };
    let h = unsafe { &*handle };
    if h.core.save_online_settings(&s).is_ok() {
        0
    } else {
        -4
    }
}

#[no_mangle]
pub extern "C" fn obplayer_cache_bytes(handle: *mut ObPlayerHandle) -> i64 {
    if handle.is_null() {
        return 0;
    }
    let h = unsafe { &*handle };
    h.core.total_cache_bytes().unwrap_or(0)
}

#[no_mangle]
pub extern "C" fn obplayer_clear_cache(handle: *mut ObPlayerHandle) -> i32 {
    if handle.is_null() {
        return -1;
    }
    let h = unsafe { &*handle };
    if h.core.clear_audio_cache().is_ok() {
        0
    } else {
        -2
    }
}

#[no_mangle]
pub extern "C" fn obplayer_list_playlists_json(handle: *mut ObPlayerHandle) -> *mut c_char {
    if handle.is_null() {
        return ptr::null_mut();
    }
    let h = unsafe { &*handle };
    match h.core.list_playlists() {
        Ok(list) => to_c_string(&list),
        Err(_) => ptr::null_mut(),
    }
}

#[no_mangle]
pub extern "C" fn obplayer_list_smart_playlists_json(handle: *mut ObPlayerHandle) -> *mut c_char {
    if handle.is_null() {
        return ptr::null_mut();
    }
    let h = unsafe { &*handle };
    match h.core.list_smart_playlists() {
        Ok(list) => to_c_string(&list),
        Err(_) => ptr::null_mut(),
    }
}

#[no_mangle]
pub extern "C" fn obplayer_save_smart_playlist_json(
    handle: *mut ObPlayerHandle,
    json_utf8: *const c_char,
) -> i32 {
    if handle.is_null() {
        return -1;
    }
    let Some(json) = cstr_to_str(json_utf8) else {
        return -2;
    };
    let Ok(sp) = serde_json::from_str::<SmartPlaylistDto>(json) else {
        return -3;
    };
    let h = unsafe { &*handle };
    if h.core.save_smart_playlist(&sp).is_ok() {
        0
    } else {
        -4
    }
}

#[no_mangle]
pub extern "C" fn obplayer_eval_smart_playlist_json(
    handle: *mut ObPlayerHandle,
    json_utf8: *const c_char,
) -> *mut c_char {
    if handle.is_null() {
        return ptr::null_mut();
    }
    let Some(json) = cstr_to_str(json_utf8) else {
        return ptr::null_mut();
    };
    let Ok(sp) = serde_json::from_str::<SmartPlaylistDto>(json) else {
        return ptr::null_mut();
    };
    let h = unsafe { &*handle };
    match h.core.evaluate_smart_playlist(&sp) {
        Ok(tracks) => to_c_string(&tracks),
        Err(_) => ptr::null_mut(),
    }
}

// --- Milestone 3 FFI Endpoints ---

#[no_mangle]
pub extern "C" fn obplayer_fetch_lyrics_json(
    handle: *mut ObPlayerHandle,
    payload_json_utf8: *const c_char,
) -> *mut c_char {
    if handle.is_null() {
        return ptr::null_mut();
    }
    let Some(json) = cstr_to_str(payload_json_utf8) else {
        return ptr::null_mut();
    };
    #[derive(Deserialize)]
    struct Req {
        track_key: String,
        title: String,
        artist: String,
        album: String,
        duration_secs: f64,
        yt_video_id: Option<String>,
    }
    let Ok(req) = serde_json::from_str::<Req>(json) else {
        return ptr::null_mut();
    };
    let h = unsafe { &*handle };
    match h.core.fetch_lyrics(
        &req.track_key,
        &req.title,
        &req.artist,
        &req.album,
        req.duration_secs,
        req.yt_video_id.as_deref(),
    ) {
        Some(doc) => to_c_string(&doc),
        None => ptr::null_mut(),
    }
}

#[no_mangle]
pub extern "C" fn obplayer_resolve_artwork_json(
    handle: *mut ObPlayerHandle,
    payload_json_utf8: *const c_char,
) -> *mut c_char {
    if handle.is_null() {
        return ptr::null_mut();
    }
    let Some(json) = cstr_to_str(payload_json_utf8) else {
        return ptr::null_mut();
    };
    #[derive(Deserialize)]
    struct Req {
        track_key: String,
        title: String,
        artist: String,
        album: String,
        spotify_uri: Option<String>,
        fallback_cover_url: Option<String>,
    }
    let Ok(req) = serde_json::from_str::<Req>(json) else {
        return ptr::null_mut();
    };
    let h = unsafe { &*handle };
    let res = h.core.resolve_artwork(
        &req.track_key,
        &req.title,
        &req.artist,
        &req.album,
        req.spotify_uri.as_deref(),
        req.fallback_cover_url.as_deref(),
    );
    to_c_string(&res)
}

#[no_mangle]
pub extern "C" fn obplayer_poll_animated_cover_frame(
    handle: *mut ObPlayerHandle,
    out_len: *mut usize,
) -> *mut u8 {
    if out_len.is_null() {
        return ptr::null_mut();
    }
    unsafe { *out_len = 0 };
    if handle.is_null() {
        return ptr::null_mut();
    }
    let h = unsafe { &*handle };
    let Some(mut bytes) = h.core.poll_animated_cover_frame() else {
        return ptr::null_mut();
    };
    bytes.shrink_to_fit();
    let len = bytes.len();
    let ptr = bytes.as_mut_ptr();
    std::mem::forget(bytes);
    unsafe { *out_len = len };
    ptr
}

#[no_mangle]
pub extern "C" fn obplayer_set_animated_cover_paused(
    handle: *mut ObPlayerHandle,
    paused: bool,
) -> i32 {
    if handle.is_null() {
        return -1;
    }
    let h = unsafe { &*handle };
    h.core.set_animated_cover_paused(paused);
    0
}

#[no_mangle]
pub extern "C" fn obplayer_get_visual_settings_json(handle: *mut ObPlayerHandle) -> *mut c_char {
    if handle.is_null() {
        return ptr::null_mut();
    }
    let h = unsafe { &*handle };
    match h.core.load_visual_settings() {
        Ok(s) => to_c_string(&s),
        Err(_) => ptr::null_mut(),
    }
}

#[no_mangle]
pub extern "C" fn obplayer_save_visual_settings_json(
    handle: *mut ObPlayerHandle,
    json_utf8: *const c_char,
) -> i32 {
    if handle.is_null() {
        return -1;
    }
    let Some(json) = cstr_to_str(json_utf8) else {
        return -2;
    };
    let Ok(s) = serde_json::from_str::<MediaVisualSettingsDto>(json) else {
        return -3;
    };
    let h = unsafe { &*handle };
    if h.core.save_visual_settings(&s).is_ok() {
        0
    } else {
        -4
    }
}

#[no_mangle]
pub extern "C" fn obplayer_check_api_health_json(handle: *mut ObPlayerHandle) -> *mut c_char {
    if handle.is_null() {
        return ptr::null_mut();
    }
    let h = unsafe { &*handle };
    to_c_string(&h.core.check_api_health())
}

#[no_mangle]
pub extern "C" fn obplayer_get_debug_logs_json(handle: *mut ObPlayerHandle) -> *mut c_char {
    if handle.is_null() {
        return ptr::null_mut();
    }
    let h = unsafe { &*handle };
    to_c_string(&h.core.get_debug_logs())
}

#[no_mangle]
pub extern "C" fn obplayer_clear_debug_logs(handle: *mut ObPlayerHandle) -> i32 {
    if handle.is_null() {
        return -1;
    }
    let h = unsafe { &*handle };
    h.core.clear_debug_logs();
    0
}

// --- Milestone 4 FFI Endpoints ---

#[no_mangle]
pub extern "C" fn obplayer_get_desktop_settings_json(handle: *mut ObPlayerHandle) -> *mut c_char {
    if handle.is_null() {
        return ptr::null_mut();
    }
    let h = unsafe { &*handle };
    match h.core.load_desktop_settings() {
        Ok(s) => to_c_string(&s),
        Err(_) => ptr::null_mut(),
    }
}

#[no_mangle]
pub extern "C" fn obplayer_save_desktop_settings_json(
    handle: *mut ObPlayerHandle,
    json_utf8: *const c_char,
) -> i32 {
    if handle.is_null() {
        return -1;
    }
    let Some(json) = cstr_to_str(json_utf8) else {
        return -2;
    };
    let Ok(s) = serde_json::from_str::<DesktopSettingsDto>(json) else {
        return -3;
    };
    let h = unsafe { &*handle };
    if h.core.save_desktop_settings(&s).is_ok() {
        0
    } else {
        -4
    }
}

#[no_mangle]
pub extern "C" fn obplayer_notify_playback_status(
    handle: *mut ObPlayerHandle,
    show_toast: bool,
) -> i32 {
    if handle.is_null() {
        return -1;
    }
    let h = unsafe { &*handle };
    h.core.notify_playback_status(show_toast);
    0
}

#[no_mangle]
pub extern "C" fn obplayer_scrobble_current(handle: *mut ObPlayerHandle) -> i32 {
    if handle.is_null() {
        return -1;
    }
    let h = unsafe { &*handle };
    h.core.scrobble_current();
    0
}

#[no_mangle]
pub extern "C" fn obplayer_rate_track(
    handle: *mut ObPlayerHandle,
    track_id: i64,
    rating: i32,
) -> i32 {
    if handle.is_null() {
        return -1;
    }
    let h = unsafe { &*handle };
    if h.core.rate_track(track_id, rating).is_ok() {
        0
    } else {
        -2
    }
}

#[no_mangle]
pub extern "C" fn obplayer_open_local_files_json(
    handle: *mut ObPlayerHandle,
    paths_json_utf8: *const c_char,
    enqueue_only: bool,
) -> i32 {
    if handle.is_null() {
        return -1;
    }
    let Some(json) = cstr_to_str(paths_json_utf8) else {
        return -2;
    };
    let Ok(paths) = serde_json::from_str::<Vec<String>>(json) else {
        return -3;
    };
    let h = unsafe { &*handle };
    h.core
        .open_local_files(&paths, enqueue_only)
        .map(|c| c as i32)
        .unwrap_or(-4)
}

#[no_mangle]
pub extern "C" fn obplayer_register_windows_associations(
    handle: *mut ObPlayerHandle,
) -> *mut c_char {
    if handle.is_null() {
        return ptr::null_mut();
    }
    let h = unsafe { &*handle };
    match h.core.register_windows_associations() {
        Ok(_) => to_c_string(&serde_json::json!({ "ok": true })),
        Err(e) => to_c_string(&serde_json::json!({ "error": e })),
    }
}

#[no_mangle]
pub extern "C" fn obplayer_poll_native_events_json(handle: *mut ObPlayerHandle) -> *mut c_char {
    if handle.is_null() {
        return ptr::null_mut();
    }
    let h = unsafe { &*handle };
    to_c_string(&h.core.poll_native_events())
}

#[no_mangle]
pub extern "C" fn obplayer_set_mini_player(handle: *mut ObPlayerHandle, mini: bool) -> i32 {
    if handle.is_null() {
        return -1;
    }
    let h = unsafe { &*handle };
    h.core.set_mini_player(mini);
    0
}

#[no_mangle]
pub extern "C" fn obplayer_hide_to_tray(handle: *mut ObPlayerHandle) -> i32 {
    if handle.is_null() {
        return -1;
    }
    let h = unsafe { &*handle };
    h.core.hide_to_tray();
    0
}

#[no_mangle]
pub extern "C" fn obplayer_show_main_window(handle: *mut ObPlayerHandle) -> i32 {
    if handle.is_null() {
        return -1;
    }
    let h = unsafe { &*handle };
    h.core.show_main_window();
    0
}

// --- Release Polish FFI Endpoints ---

#[no_mangle]
pub extern "C" fn obplayer_export_playlist_json(
    handle: *mut ObPlayerHandle,
    payload_json_utf8: *const c_char,
) -> *mut c_char {
    if handle.is_null() {
        return ptr::null_mut();
    }
    let Some(json) = cstr_to_str(payload_json_utf8) else {
        return ptr::null_mut();
    };
    #[derive(Deserialize)]
    struct Req {
        playlist_id: i64,
        name: String,
        format: String, // "m3u8" | "json"
    }
    let Ok(req) = serde_json::from_str::<Req>(json) else {
        return ptr::null_mut();
    };
    let Some(out_path) = rfd::FileDialog::new()
        .set_file_name(format!("{}.{}", req.name, req.format))
        .save_file()
    else {
        return to_c_string(&serde_json::json!({ "cancelled": true }));
    };
    let h = unsafe { &*handle };
    match h
        .core
        .export_playlist(req.playlist_id, &req.name, &out_path.to_string_lossy(), &req.format)
    {
        Ok(_) => to_c_string(&serde_json::json!({ "path": out_path.to_string_lossy() })),
        Err(e) => to_c_string(&serde_json::json!({ "error": e.to_string() })),
    }
}

#[no_mangle]
pub extern "C" fn obplayer_auto_tag_json(
    handle: *mut ObPlayerHandle,
    payload_json_utf8: *const c_char,
) -> *mut c_char {
    if handle.is_null() {
        return ptr::null_mut();
    }
    let Some(json) = cstr_to_str(payload_json_utf8) else {
        return ptr::null_mut();
    };
    #[derive(Deserialize)]
    struct Req {
        path: String,
        artist: String,
        title: String,
    }
    let Ok(req) = serde_json::from_str::<Req>(json) else {
        return ptr::null_mut();
    };
    let h = unsafe { &*handle };
    match h.core.auto_tag_via_deezer(&req.path, &req.artist, &req.title) {
        Ok(Some((album, bpm))) => to_c_string(&serde_json::json!({ "album": album, "bpm": bpm })),
        Ok(None) => to_c_string(&serde_json::json!({ "error": "No Deezer match found" })),
        Err(e) => to_c_string(&serde_json::json!({ "error": e.to_string() })),
    }
}

#[no_mangle]
pub extern "C" fn obplayer_start_auto_dj(
    handle: *mut ObPlayerHandle,
    video_id_utf8: *const c_char,
) -> i32 {
    if handle.is_null() {
        return -1;
    }
    let Some(vid) = cstr_to_str(video_id_utf8) else {
        return -2;
    };
    let h = unsafe { &*handle };
    h.core.start_auto_dj_radio(vid).map(|c| c as i32).unwrap_or(-3)
}

#[no_mangle]
pub extern "C" fn obplayer_update_podcast_resume(
    handle: *mut ObPlayerHandle,
    track_id: i64,
    secs: f64,
) -> i32 {
    if handle.is_null() {
        return -1;
    }
    let h = unsafe { &*handle };
    if h.core.update_podcast_resume(track_id, secs).is_ok() {
        0
    } else {
        -2
    }
}

#[no_mangle]
pub extern "C" fn obplayer_update_tags_json(
    handle: *mut ObPlayerHandle,
    payload_json_utf8: *const c_char,
) -> i32 {
    if handle.is_null() {
        return -1;
    }
    let Some(json) = cstr_to_str(payload_json_utf8) else {
        return -2;
    };
    #[derive(Deserialize)]
    struct Req {
        path: String,
        title: String,
        artist: String,
        album: String,
        genre: String,
        year: Option<u32>,
        track_number: Option<u32>,
    }
    let Ok(r) = serde_json::from_str::<Req>(json) else {
        return -3;
    };
    let h = unsafe { &*handle };
    if h.core
        .update_track_tags(&r.path, &r.title, &r.artist, &r.album, &r.genre, r.year, r.track_number)
        .is_ok()
    {
        0
    } else {
        -4
    }
}

#[no_mangle]
pub extern "C" fn obplayer_organize_track_json(
    handle: *mut ObPlayerHandle,
    payload_json_utf8: *const c_char,
) -> *mut c_char {
    if handle.is_null() {
        return ptr::null_mut();
    }
    let Some(json) = cstr_to_str(payload_json_utf8) else {
        return ptr::null_mut();
    };
    #[derive(Deserialize)]
    struct Req {
        old_path: String,
        base_dir: String,
        artist: String,
        album: String,
        track_number: Option<u32>,
        title: String,
    }
    let Ok(r) = serde_json::from_str::<Req>(json) else {
        return ptr::null_mut();
    };
    let h = unsafe { &*handle };
    match h.core.organize_track(
        &r.old_path,
        &r.base_dir,
        &r.artist,
        &r.album,
        r.track_number,
        &r.title,
    ) {
        Ok(p) => to_c_string(&serde_json::json!({ "path": p })),
        Err(e) => to_c_string(&serde_json::json!({ "error": e.to_string() })),
    }
}

#[no_mangle]
pub extern "C" fn obplayer_import_ytm_home(handle: *mut ObPlayerHandle) -> i32 {
    if handle.is_null() {
        return -1;
    }
    let h = unsafe { &*handle };
    h.core.import_ytm_home_to_library().map(|c| c as i32).unwrap_or(-2)
}

#[no_mangle]
pub extern "C" fn obplayer_set_track_podcast(
    handle: *mut ObPlayerHandle,
    track_id: i64,
    is_podcast: bool,
) -> i32 {
    if handle.is_null() {
        return -1;
    }
    let h = unsafe { &*handle };
    if h.core.set_track_podcast(track_id, is_podcast).is_ok() {
        0
    } else {
        -2
    }
}
