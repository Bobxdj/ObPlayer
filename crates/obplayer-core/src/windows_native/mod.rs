#[cfg(target_os = "windows")]
mod win_impl {
    use crate::audio::engine::{AudioEngineHandle, HostCommand};
    use crate::health::DebugLogger;
    use serde::{Deserialize, Serialize};
    use std::collections::VecDeque;
    use std::ffi::OsStr;
    use std::io::{BufRead, BufReader, Write};
    use std::os::windows::ffi::OsStrExt;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::{Arc, Mutex};
    use std::thread::{self, JoinHandle};
    use windows::core::{w, HSTRING, PCWSTR};
    use windows::Foundation::TypedEventHandler;
    use windows::Media::Playback::MediaPlayer;
    use windows::Media::{
        MediaPlaybackStatus, MediaPlaybackType, SystemMediaTransportControls,
        SystemMediaTransportControlsButton, SystemMediaTransportControlsButtonPressedEventArgs,
    };
    use windows::Win32::Foundation::{HWND, LPARAM, LRESULT, RECT, WPARAM};
    use windows::Win32::Graphics::Gdi::{GetMonitorInfoW, MonitorFromWindow, MONITORINFO, MONITOR_DEFAULTTONEAREST};
    use windows::Win32::System::Com::{CoCreateInstance, CoInitializeEx, CoUninitialize, CLSCTX_ALL, COINIT_APARTMENTTHREADED};
    use windows::Win32::Storage::FileSystem::PIPE_ACCESS_INBOUND;
    use windows::Win32::System::Pipes::{
        ConnectNamedPipe, CreateNamedPipeW, DisconnectNamedPipe,
        PIPE_READMODE_BYTE, PIPE_TYPE_BYTE, PIPE_WAIT,
    };
    use windows::Win32::System::Registry::{
        RegCloseKey, RegCreateKeyExW, RegDeleteValueW, RegSetValueExW, HKEY, HKEY_CURRENT_USER,
        KEY_WRITE, REG_OPTION_NON_VOLATILE, REG_SZ,
    };
    use windows::Win32::System::RemoteDesktop::{
        WTSRegisterSessionNotification, NOTIFY_FOR_THIS_SESSION,
    };
    use windows::Win32::UI::Input::KeyboardAndMouse::{
        RegisterHotKey, UnregisterHotKey, MOD_ALT, MOD_CONTROL,
    };
    use windows::Win32::UI::Shell::{
        ICustomDestinationList, ITaskbarList3, Shell_NotifyIconW, TaskbarList,
        NIF_ICON, NIF_INFO, NIF_MESSAGE, NIF_TIP, NIM_ADD, NIM_DELETE, NIM_MODIFY,
        NOTIFYICONDATAW, TBPF_NORMAL, TBPF_NOPROGRESS, TBPF_PAUSED, THBF_ENABLED,
        THUMBBUTTON, THB_FLAGS, THB_TOOLTIP,
    };
    use windows::Win32::UI::WindowsAndMessaging::{
        AppendMenuW, CreatePopupMenu, CreateWindowExW, DefWindowProcW, DestroyMenu,
        DestroyWindow, DispatchMessageW, FindWindowW, GetCursorPos, GetMessageW,
        LoadIconW, PostMessageW, PostQuitMessage, RegisterClassW, SetForegroundWindow,
        SetWindowPos, ShowWindow, TrackPopupMenu, TranslateMessage, HWND_NOTOPMOST,
        HWND_TOPMOST, IDI_APPLICATION, MF_STRING, MSG, PBT_APMSUSPEND, SWP_FRAMECHANGED,
        SWP_NOACTIVATE, SW_HIDE, SW_RESTORE, SW_SHOW, TPM_BOTTOMALIGN, TPM_LEFTALIGN,
        WM_APP, WM_CLOSE, WM_COMMAND, WM_DESTROY, WM_HOTKEY, WM_POWERBROADCAST,
        WM_RBUTTONUP, WM_LBUTTONDBLCLK, WM_WTSSESSION_CHANGE, WNDCLASSW, WTS_SESSION_LOCK,
    };

    const WM_TRAY_ICON: u32 = WM_APP + 42;
    const CMD_PLAY_PAUSE: usize = 1001;
    const CMD_NEXT: usize = 1002;
    const CMD_PREV: usize = 1003;
    const CMD_TOGGLE_MINI: usize = 1004;
    const CMD_SHOW_WINDOW: usize = 1005;
    const CMD_QUIT: usize = 1006;

    const HK_PLAY_PAUSE: i32 = 1;
    const HK_NEXT: i32 = 2;
    const HK_PREV: i32 = 3;
    const HK_RATE_5: i32 = 4;
    const HK_MINI: i32 = 5;

    #[derive(Debug, Clone, Serialize, Deserialize)]
    pub struct NativeEventDto {
        pub kind: String, // "toggle_mini" | "rate_5" | "open_files" | "enqueue_files" | "quit"
        pub paths: Vec<String>,
    }

    pub struct WindowsShellHost {
        msg_hwnd: Arc<Mutex<isize>>,
        events: Arc<Mutex<VecDeque<NativeEventDto>>>,
        auto_pause_lock: Arc<AtomicBool>,
        smtc: Mutex<Option<SmtcHandle>>,
        taskbar: Mutex<Option<TaskbarWrap>>,
        saved_normal_rect: Mutex<Option<(i32, i32, i32, i32)>>,
        thumbbar_added: AtomicBool,
        threads: Vec<JoinHandle<()>>,
        quit_flag: Arc<AtomicBool>,
    }

    struct SmtcHandle {
        _player: MediaPlayer,
        smtc: SystemMediaTransportControls,
    }
    unsafe impl Send for SmtcHandle {}

    struct TaskbarWrap(ITaskbarList3);
    unsafe impl Send for TaskbarWrap {}

    static GLOBAL_SHELL_CTX: Mutex<Option<ShellCallbackCtx>> = Mutex::new(None);

    #[derive(Clone)]
    struct ShellCallbackCtx {
        engine: Arc<AudioEngineHandlePtr>,
        events: Arc<Mutex<VecDeque<NativeEventDto>>>,
        auto_pause_lock: Arc<AtomicBool>,
        logger: Arc<DebugLogger>,
    }

    struct AudioEngineHandlePtr(*const AudioEngineHandle);
    unsafe impl Send for AudioEngineHandlePtr {}
    unsafe impl Sync for AudioEngineHandlePtr {}

    impl WindowsShellHost {
        pub fn start(
            engine: &AudioEngineHandle,
            logger: &DebugLogger,
            auto_pause_on_lock: bool,
        ) -> Self {
            let msg_hwnd = Arc::new(Mutex::new(0isize));
            let events = Arc::new(Mutex::new(VecDeque::new()));
            let auto_pause_lock = Arc::new(AtomicBool::new(auto_pause_on_lock));
            let quit_flag = Arc::new(AtomicBool::new(false));
            let logger_arc = Arc::new(DebugLogger::default());
            let _ = logger;

            // Initialize SMTC via hidden MediaPlayer
            let smtc_opt = init_smtc(engine, &events);
            let taskbar_opt = unsafe {
                let _ = CoInitializeEx(None, COINIT_APARTMENTTHREADED);
                CoCreateInstance::<_, ITaskbarList3>(&TaskbarList, None, CLSCTX_ALL)
                    .ok()
                    .map(TaskbarWrap)
            };

            *GLOBAL_SHELL_CTX.lock().unwrap_or_else(|e| e.into_inner()) = Some(ShellCallbackCtx {
                engine: Arc::new(AudioEngineHandlePtr(engine as *const AudioEngineHandle)),
                events: Arc::clone(&events),
                auto_pause_lock: Arc::clone(&auto_pause_lock),
                logger: logger_arc,
            });

            // Thread 1: Win32 Tray + Global Hotkeys + Session Lock Watcher
            let hwnd_ref = Arc::clone(&msg_hwnd);
            let t_win32 = thread::Builder::new()
                .name("obplayer-win32-shell".into())
                .spawn(move || run_win32_message_loop(hwnd_ref))
                .expect("win32 shell thread");

            // Thread 2: Single-Instance Named Pipe IPC Server
            let ev_pipe = Arc::clone(&events);
            let q_pipe = Arc::clone(&quit_flag);
            let t_pipe = thread::Builder::new()
                .name("obplayer-ipc-pipe".into())
                .spawn(move || run_ipc_pipe_server(ev_pipe, q_pipe))
                .expect("ipc pipe thread");

            let _ = publish_jump_list();

            Self {
                msg_hwnd,
                events,
                auto_pause_lock,
                smtc: Mutex::new(smtc_opt),
                taskbar: Mutex::new(taskbar_opt),
                saved_normal_rect: Mutex::new(None),
                thumbbar_added: AtomicBool::new(false),
                threads: vec![t_win32, t_pipe],
                quit_flag,
            }
        }

        pub fn set_auto_pause_on_lock(&self, enabled: bool) {
            self.auto_pause_lock.store(enabled, Ordering::Relaxed);
        }

        pub fn poll_events(&self) -> Vec<NativeEventDto> {
            let mut g = self.events.lock().unwrap_or_else(|e| e.into_inner());
            g.drain(..).collect()
        }

        #[allow(clippy::too_many_arguments)]
        pub fn update_now_playing_ui(
            &self,
            title: &str,
            artist: &str,
            album: &str,
            is_playing: bool,
            position_secs: f64,
            duration_secs: f64,
            show_toast: bool,
        ) {
            // 1. Update Windows SMTC
            if let Some(ref handle) = *self.smtc.lock().unwrap_or_else(|e| e.into_inner()) {
                let _ = handle.smtc.SetPlaybackStatus(if is_playing {
                    MediaPlaybackStatus::Playing
                } else {
                    MediaPlaybackStatus::Paused
                });
                if let Ok(updater) = handle.smtc.DisplayUpdater() {
                    let _ = updater.SetType(MediaPlaybackType::Music);
                    if let Ok(props) = updater.MusicProperties() {
                        let _ = props.SetTitle(&HSTRING::from(title));
                        let _ = props.SetArtist(&HSTRING::from(artist));
                        let _ = props.SetAlbumTitle(&HSTRING::from(album));
                    }
                    let _ = updater.Update();
                }
            }

            // 2. Update Taskbar Progress & Thumbnail Toolbar Buttons
            if let Some(app_hwnd) = find_obplayer_hwnd() {
                if let Some(ref tb) = *self.taskbar.lock().unwrap_or_else(|e| e.into_inner()) {
                    unsafe {
                        if !self.thumbbar_added.swap(true, Ordering::SeqCst) {
                            let mut btns = [
                                THUMBBUTTON {
                                    dwMask: THB_TOOLTIP | THB_FLAGS,
                                    iId: CMD_PREV as u32,
                                    dwFlags: THBF_ENABLED,
                                    ..Default::default()
                                },
                                THUMBBUTTON {
                                    dwMask: THB_TOOLTIP | THB_FLAGS,
                                    iId: CMD_PLAY_PAUSE as u32,
                                    dwFlags: THBF_ENABLED,
                                    ..Default::default()
                                },
                                THUMBBUTTON {
                                    dwMask: THB_TOOLTIP | THB_FLAGS,
                                    iId: CMD_NEXT as u32,
                                    dwFlags: THBF_ENABLED,
                                    ..Default::default()
                                },
                            ];
                            copy_wide("Previous", &mut btns[0].szTip);
                            copy_wide("Play / Pause", &mut btns[1].szTip);
                            copy_wide("Next", &mut btns[2].szTip);
                            let _ = tb.0.ThumbBarAddButtons(app_hwnd, &btns);
                        }
                        if duration_secs > 0.0 {
                            let cur = (position_secs.max(0.0) * 1000.0) as u64;
                            let tot = (duration_secs.max(1.0) * 1000.0) as u64;
                            let _ = tb.0.SetProgressState(
                                app_hwnd,
                                if is_playing { TBPF_NORMAL } else { TBPF_PAUSED },
                            );
                            let _ = tb.0.SetProgressValue(app_hwnd, cur, tot);
                        } else {
                            let _ = tb.0.SetProgressState(app_hwnd, TBPF_NOPROGRESS);
                        }
                    }
                }
            }

            // 3. Optional Tray Balloon Notification
            if show_toast {
                let hwnd_val = *self.msg_hwnd.lock().unwrap_or_else(|e| e.into_inner());
                if hwnd_val != 0 {
                    show_tray_balloon(HWND(hwnd_val), title, artist);
                }
            }
        }

        pub fn set_mini_player_mode(&self, mini: bool) {
            let Some(hwnd) = find_obplayer_hwnd() else {
                return;
            };
            unsafe {
                if mini {
                    let mut rc = RECT::default();
                    if windows::Win32::UI::WindowsAndMessaging::GetWindowRect(hwnd, &mut rc).is_ok() {
                        let mut saved = self.saved_normal_rect.lock().unwrap_or_else(|e| e.into_inner());
                        if saved.is_none() {
                            *saved = Some((rc.left, rc.top, rc.right - rc.left, rc.bottom - rc.top));
                        }
                    }
                    let mut mi = MONITORINFO {
                        cbSize: std::mem::size_of::<MONITORINFO>() as u32,
                        ..Default::default()
                    };
                    let mon = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
                    let (x, y) = if GetMonitorInfoW(mon, &mut mi).as_bool() {
                        (mi.rcWork.right - 376, mi.rcWork.bottom - 124)
                    } else {
                        (40, 40)
                    };
                    let _ = SetWindowPos(
                        hwnd,
                        HWND_TOPMOST,
                        x,
                        y,
                        360,
                        108,
                        SWP_FRAMECHANGED | SWP_NOACTIVATE,
                    );
                } else {
                    let saved = self.saved_normal_rect.lock().unwrap_or_else(|e| e.into_inner()).take();
                    let (x, y, w, h) = saved.unwrap_or((80, 60, 1360, 840));
                    let _ = SetWindowPos(
                        hwnd,
                        HWND_NOTOPMOST,
                        x,
                        y,
                        w,
                        h,
                        SWP_FRAMECHANGED,
                    );
                }
            }
        }

        pub fn hide_to_tray(&self) {
            if let Some(hwnd) = find_obplayer_hwnd() {
                unsafe {
                    let _ = ShowWindow(hwnd, SW_HIDE);
                }
            }
        }

        pub fn show_main_window(&self) {
            if let Some(hwnd) = find_obplayer_hwnd() {
                unsafe {
                    let _ = ShowWindow(hwnd, SW_RESTORE);
                    let _ = ShowWindow(hwnd, SW_SHOW);
                    let _ = SetForegroundWindow(hwnd);
                }
            }
        }
    }

    impl Drop for WindowsShellHost {
        fn drop(&mut self) {
            self.quit_flag.store(true, Ordering::SeqCst);
            let hwnd_val = *self.msg_hwnd.lock().unwrap_or_else(|e| e.into_inner());
            if hwnd_val != 0 {
                unsafe {
                    let _ = PostMessageW(HWND(hwnd_val), WM_CLOSE, WPARAM(0), LPARAM(0));
                }
            }
            // Unblock ConnectNamedPipe in run_ipc_pipe_server
            let _ = std::fs::OpenOptions::new()
                .write(true)
                .open(r"\\.\pipe\obplayer_ipc");
            for t in self.threads.drain(..) {
                let _ = t.join();
            }
        }
    }

    fn init_smtc(
        engine: &AudioEngineHandle,
        _events: &Arc<Mutex<VecDeque<NativeEventDto>>>,
    ) -> Option<SmtcHandle> {
        let player = MediaPlayer::new().ok()?;
        let smtc = player.SystemMediaTransportControls().ok()?;
        let _ = smtc.SetIsEnabled(true);
        let _ = smtc.SetIsPlayEnabled(true);
        let _ = smtc.SetIsPauseEnabled(true);
        let _ = smtc.SetIsNextEnabled(true);
        let _ = smtc.SetIsPreviousEnabled(true);
        let _ = smtc.SetIsStopEnabled(true);

        let eng_addr = engine as *const AudioEngineHandle as usize;
        let handler = TypedEventHandler::<
            SystemMediaTransportControls,
            SystemMediaTransportControlsButtonPressedEventArgs,
        >::new(move |_, args| {
            if let Some(a) = args {
                if let Ok(btn) = a.Button() {
                    let eng = unsafe { &*(eng_addr as *const AudioEngineHandle) };
                    match btn {
                        SystemMediaTransportControlsButton::Play => eng.send(HostCommand::Play),
                        SystemMediaTransportControlsButton::Pause => eng.send(HostCommand::Pause),
                        SystemMediaTransportControlsButton::Next => eng.send(HostCommand::Next),
                        SystemMediaTransportControlsButton::Previous => eng.send(HostCommand::Prev),
                        SystemMediaTransportControlsButton::Stop => eng.send(HostCommand::Stop),
                        _ => {}
                    }
                }
            }
            Ok(())
        });
        let _ = smtc.ButtonPressed(&handler);

        Some(SmtcHandle {
            _player: player,
            smtc,
        })
    }

    fn find_obplayer_hwnd() -> Option<HWND> {
        unsafe {
            let hwnd = FindWindowW(None, w!("ObPlayer"));
            if hwnd.0 != 0 {
                Some(hwnd)
            } else {
                None
            }
        }
    }

    fn run_win32_message_loop(msg_hwnd: Arc<Mutex<isize>>) {
        unsafe {
            let class_name = w!("ObPlayerNativeMsgWindow");
            let wc = WNDCLASSW {
                lpfnWndProc: Some(wnd_proc),
                lpszClassName: class_name,
                ..Default::default()
            };
            RegisterClassW(&wc);

            let hwnd = CreateWindowExW(
                Default::default(),
                class_name,
                w!("ObPlayerTray"),
                Default::default(),
                0,
                0,
                0,
                0,
                None,
                None,
                None,
                None,
            );
            if hwnd.0 == 0 {
                return;
            }
            *msg_hwnd.lock().unwrap_or_else(|e| e.into_inner()) = hwnd.0;

            // Tray icon
            let mut nid = NOTIFYICONDATAW {
                cbSize: std::mem::size_of::<NOTIFYICONDATAW>() as u32,
                hWnd: hwnd,
                uID: 1,
                uFlags: NIF_ICON | NIF_MESSAGE | NIF_TIP,
                uCallbackMessage: WM_TRAY_ICON,
                hIcon: LoadIconW(None, IDI_APPLICATION).unwrap_or_default(),
                ..Default::default()
            };
            copy_wide("ObPlayer", &mut nid.szTip);
            let _ = Shell_NotifyIconW(NIM_ADD, &nid);

            // Global Hotkeys (Ctrl+Alt+Space / Right / Left / 5 / M)
            let _ = RegisterHotKey(hwnd, HK_PLAY_PAUSE, MOD_CONTROL | MOD_ALT, 0x20);
            let _ = RegisterHotKey(hwnd, HK_NEXT, MOD_CONTROL | MOD_ALT, 0x27);
            let _ = RegisterHotKey(hwnd, HK_PREV, MOD_CONTROL | MOD_ALT, 0x25);
            let _ = RegisterHotKey(hwnd, HK_RATE_5, MOD_CONTROL | MOD_ALT, 0x35);
            let _ = RegisterHotKey(hwnd, HK_MINI, MOD_CONTROL | MOD_ALT, 0x4D);

            // Lock screen notifications
            let _ = WTSRegisterSessionNotification(hwnd, NOTIFY_FOR_THIS_SESSION);

            let mut msg = MSG::default();
            while GetMessageW(&mut msg, None, 0, 0).as_bool() {
                let _ = TranslateMessage(&msg);
                DispatchMessageW(&msg);
            }

            let _ = UnregisterHotKey(hwnd, HK_PLAY_PAUSE);
            let _ = UnregisterHotKey(hwnd, HK_NEXT);
            let _ = UnregisterHotKey(hwnd, HK_PREV);
            let _ = UnregisterHotKey(hwnd, HK_RATE_5);
            let _ = UnregisterHotKey(hwnd, HK_MINI);
            let _ = Shell_NotifyIconW(NIM_DELETE, &nid);
            let _ = DestroyWindow(hwnd);
        }
    }

    unsafe extern "system" fn wnd_proc(
        hwnd: HWND,
        msg: u32,
        wparam: WPARAM,
        lparam: LPARAM,
    ) -> LRESULT {
        match msg {
            WM_TRAY_ICON => {
                let event = lparam.0 as u32;
                if event == WM_RBUTTONUP {
                    let menu = CreatePopupMenu().unwrap_or_default();
                    let _ = AppendMenuW(menu, MF_STRING, CMD_PLAY_PAUSE, w!("Play / Pause"));
                    let _ = AppendMenuW(menu, MF_STRING, CMD_NEXT, w!("Next Track"));
                    let _ = AppendMenuW(menu, MF_STRING, CMD_PREV, w!("Previous Track"));
                    let _ = AppendMenuW(menu, MF_STRING, CMD_TOGGLE_MINI, w!("Toggle Mini-Player"));
                    let _ = AppendMenuW(menu, MF_STRING, CMD_SHOW_WINDOW, w!("Show ObPlayer"));
                    let _ = AppendMenuW(menu, MF_STRING, CMD_QUIT, w!("Quit ObPlayer"));

                    let mut pt = std::mem::zeroed();
                    let _ = GetCursorPos(&mut pt);
                    let _ = SetForegroundWindow(hwnd);
                    let _ = TrackPopupMenu(
                        menu,
                        TPM_LEFTALIGN | TPM_BOTTOMALIGN,
                        pt.x,
                        pt.y,
                        0,
                        hwnd,
                        None,
                    );
                    let _ = DestroyMenu(menu);
                } else if event == WM_LBUTTONDBLCLK {
                    if let Some(app) = find_obplayer_hwnd() {
                        let _ = ShowWindow(app, SW_RESTORE);
                        let _ = SetForegroundWindow(app);
                    }
                }
                LRESULT(0)
            }
            WM_COMMAND => {
                let cmd = wparam.0 & 0xffff;
                if let Some(ref ctx) = *GLOBAL_SHELL_CTX.lock().unwrap_or_else(|e| e.into_inner()) {
                    let eng = &*ctx.engine.0;
                    match cmd {
                        CMD_PLAY_PAUSE => eng.send(HostCommand::TogglePlayPause),
                        CMD_NEXT => eng.send(HostCommand::Next),
                        CMD_PREV => eng.send(HostCommand::Prev),
                        CMD_TOGGLE_MINI => {
                            ctx.events.lock().unwrap_or_else(|e| e.into_inner()).push_back(
                                NativeEventDto {
                                    kind: "toggle_mini".into(),
                                    paths: vec![],
                                },
                            );
                        }
                        CMD_SHOW_WINDOW => {
                            if let Some(app) = find_obplayer_hwnd() {
                                let _ = ShowWindow(app, SW_RESTORE);
                                let _ = SetForegroundWindow(app);
                            }
                        }
                        CMD_QUIT => {
                            ctx.events.lock().unwrap_or_else(|e| e.into_inner()).push_back(
                                NativeEventDto {
                                    kind: "quit".into(),
                                    paths: vec![],
                                },
                            );
                        }
                        _ => {}
                    }
                }
                LRESULT(0)
            }
            WM_HOTKEY => {
                if let Some(ref ctx) = *GLOBAL_SHELL_CTX.lock().unwrap_or_else(|e| e.into_inner()) {
                    let eng = &*ctx.engine.0;
                    match wparam.0 as i32 {
                        HK_PLAY_PAUSE => eng.send(HostCommand::TogglePlayPause),
                        HK_NEXT => eng.send(HostCommand::Next),
                        HK_PREV => eng.send(HostCommand::Prev),
                        HK_RATE_5 => {
                            ctx.events.lock().unwrap_or_else(|e| e.into_inner()).push_back(
                                NativeEventDto {
                                    kind: "rate_5".into(),
                                    paths: vec![],
                                },
                            );
                        }
                        HK_MINI => {
                            ctx.events.lock().unwrap_or_else(|e| e.into_inner()).push_back(
                                NativeEventDto {
                                    kind: "toggle_mini".into(),
                                    paths: vec![],
                                },
                            );
                        }
                        _ => {}
                    }
                }
                LRESULT(0)
            }
            WM_WTSSESSION_CHANGE => {
                if wparam.0 as u32 == WTS_SESSION_LOCK {
                    if let Some(ref ctx) = *GLOBAL_SHELL_CTX.lock().unwrap_or_else(|e| e.into_inner()) {
                        if ctx.auto_pause_lock.load(Ordering::Relaxed) {
                            (&*ctx.engine.0).send(HostCommand::Pause);
                            ctx.logger.log("INFO", "power", "Auto-paused on Windows Lock");
                        }
                    }
                }
                LRESULT(0)
            }
            WM_POWERBROADCAST => {
                if wparam.0 as u32 == PBT_APMSUSPEND {
                    if let Some(ref ctx) = *GLOBAL_SHELL_CTX.lock().unwrap_or_else(|e| e.into_inner()) {
                        if ctx.auto_pause_lock.load(Ordering::Relaxed) {
                            (&*ctx.engine.0).send(HostCommand::Pause);
                        }
                    }
                }
                LRESULT(0)
            }
            WM_DESTROY => {
                PostQuitMessage(0);
                LRESULT(0)
            }
            _ => DefWindowProcW(hwnd, msg, wparam, lparam),
        }
    }

    fn show_tray_balloon(hwnd: HWND, title: &str, artist: &str) {
        unsafe {
            let mut nid = NOTIFYICONDATAW {
                cbSize: std::mem::size_of::<NOTIFYICONDATAW>() as u32,
                hWnd: hwnd,
                uID: 1,
                uFlags: NIF_INFO,
                ..Default::default()
            };
            copy_wide(&format!("Now Playing: {title}"), &mut nid.szInfoTitle);
            copy_wide(artist, &mut nid.szInfo);
            let _ = Shell_NotifyIconW(NIM_MODIFY, &nid);
        }
    }

    fn copy_wide(src: &str, dst: &mut [u16]) {
        let mut iter = OsStr::new(src).encode_wide();
        for slot in dst.iter_mut() {
            *slot = iter.next().unwrap_or(0);
        }
        if let Some(last) = dst.last_mut() {
            *last = 0;
        }
    }

    fn run_ipc_pipe_server(
        events: Arc<Mutex<VecDeque<NativeEventDto>>>,
        quit_flag: Arc<AtomicBool>,
    ) {
        use std::os::windows::io::FromRawHandle;
        while !quit_flag.load(Ordering::Relaxed) {
            unsafe {
                let pipe = CreateNamedPipeW(
                    w!(r"\\.\pipe\obplayer_ipc"),
                    PIPE_ACCESS_INBOUND,
                    PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT,
                    4,
                    4096,
                    4096,
                    0,
                    None,
                );
                if pipe.is_invalid() {
                    thread::sleep(std::time::Duration::from_millis(500));
                    continue;
                }
                let ok = ConnectNamedPipe(pipe, None).is_ok();
                if ok && !quit_flag.load(Ordering::Relaxed) {
                    let file = std::fs::File::from_raw_handle(pipe.0 as _);
                    let mut reader = BufReader::new(file);
                    let mut line = String::new();
                    if reader.read_line(&mut line).is_ok() {
                        if let Ok(ev) = serde_json::from_str::<NativeEventDto>(line.trim()) {
                            events.lock().unwrap_or_else(|e| e.into_inner()).push_back(ev);
                        }
                    }
                    // file drop closes handle; ensure disconnect handled gracefully
                } else {
                    let _ = DisconnectNamedPipe(pipe);
                    let _ = windows::Win32::Foundation::CloseHandle(pipe);
                }
            }
        }
    }

    /// Forward CLI file arguments to an already-running ObPlayer instance if one exists.
    pub fn try_forward_to_running_instance(args: &[String]) -> bool {
        let mut pipe = match std::fs::OpenOptions::new()
            .write(true)
            .open(r"\\.\pipe\obplayer_ipc")
        {
            Ok(f) => f,
            Err(_) => return false,
        };
        let enqueue = args.iter().any(|a| a == "--enqueue");
        let files: Vec<String> = args
            .iter()
            .skip(1)
            .filter(|a| !a.starts_with("--"))
            .cloned()
            .collect();
        let ev = NativeEventDto {
            kind: if enqueue {
                "enqueue_files".into()
            } else {
                "open_files".into()
            },
            paths: files,
        };
        if let Ok(json) = serde_json::to_string(&ev) {
            let _ = writeln!(pipe, "{json}");
        }
        if let Some(hwnd) = find_obplayer_hwnd() {
            unsafe {
                let _ = ShowWindow(hwnd, SW_RESTORE);
                let _ = SetForegroundWindow(hwnd);
            }
        }
        true
    }

    /// Registers user-space (HKCU) file associations and Explorer right-click menu entries.
    pub fn register_file_associations(exe_path: &str) -> std::result::Result<(), String> {
        let exts = [".flac", ".mp3", ".wav", ".m4a", ".ogg", ".opus"];
        let prog_id = "ObPlayer.AudioFile";

        set_hkcu_str(
            &format!(r"Software\Classes\{prog_id}\shell\open\command"),
            "",
            &format!("\"{exe_path}\" \"%1\""),
        )?;
        set_hkcu_str(
            &format!(r"Software\Classes\{prog_id}\shell\ObPlayerPlay"),
            "",
            "Play in ObPlayer",
        )?;
        set_hkcu_str(
            &format!(r"Software\Classes\{prog_id}\shell\ObPlayerPlay\command"),
            "",
            &format!("\"{exe_path}\" \"%1\""),
        )?;
        set_hkcu_str(
            &format!(r"Software\Classes\{prog_id}\shell\ObPlayerQueue"),
            "",
            "Add to ObPlayer Queue",
        )?;
        set_hkcu_str(
            &format!(r"Software\Classes\{prog_id}\shell\ObPlayerQueue\command"),
            "",
            &format!("\"{exe_path}\" --enqueue \"%1\""),
        )?;

        for ext in exts {
            set_hkcu_str(&format!(r"Software\Classes\{ext}"), "", prog_id)?;
            set_hkcu_str(
                &format!(r"Software\Classes\SystemFileAssociations\{ext}\shell\ObPlayerPlay"),
                "",
                "Play in ObPlayer",
            )?;
            set_hkcu_str(
                &format!(r"Software\Classes\SystemFileAssociations\{ext}\shell\ObPlayerPlay\command"),
                "",
                &format!("\"{exe_path}\" \"%1\""),
            )?;
            set_hkcu_str(
                &format!(r"Software\Classes\SystemFileAssociations\{ext}\shell\ObPlayerQueue"),
                "",
                "Add to ObPlayer Queue",
            )?;
            set_hkcu_str(
                &format!(r"Software\Classes\SystemFileAssociations\{ext}\shell\ObPlayerQueue\command"),
                "",
                &format!("\"{exe_path}\" --enqueue \"%1\""),
            )?;
        }
        Ok(())
    }

    pub fn set_start_with_windows(exe_path: &str, enabled: bool) -> std::result::Result<(), String> {
        if enabled {
            set_hkcu_str(
                r"Software\Microsoft\Windows\CurrentVersion\Run",
                "ObPlayer",
                &format!("\"{exe_path}\" --minimized"),
            )
        } else {
            let sub_w: Vec<u16> = OsStr::new(r"Software\Microsoft\Windows\CurrentVersion\Run")
                .encode_wide()
                .chain(std::iter::once(0))
                .collect();
            let val_w: Vec<u16> = OsStr::new("ObPlayer")
                .encode_wide()
                .chain(std::iter::once(0))
                .collect();
            unsafe {
                let mut hkey = HKEY::default();
                if RegCreateKeyExW(
                    HKEY_CURRENT_USER,
                    PCWSTR(sub_w.as_ptr()),
                    0,
                    None,
                    REG_OPTION_NON_VOLATILE,
                    KEY_WRITE,
                    None,
                    &mut hkey,
                    None,
                )
                .is_ok()
                {
                    let _ = RegDeleteValueW(hkey, PCWSTR(val_w.as_ptr()));
                    let _ = RegCloseKey(hkey);
                }
            }
            Ok(())
        }
    }

    fn set_hkcu_str(subkey: &str, name: &str, value: &str) -> std::result::Result<(), String> {
        let sub_w: Vec<u16> = OsStr::new(subkey)
            .encode_wide()
            .chain(std::iter::once(0))
            .collect();
        let name_w: Vec<u16> = OsStr::new(name)
            .encode_wide()
            .chain(std::iter::once(0))
            .collect();
        let val_w: Vec<u16> = OsStr::new(value)
            .encode_wide()
            .chain(std::iter::once(0))
            .collect();
        let byte_slice =
            unsafe { std::slice::from_raw_parts(val_w.as_ptr() as *const u8, val_w.len() * 2) };

        unsafe {
            let mut hkey = HKEY::default();
            RegCreateKeyExW(
                HKEY_CURRENT_USER,
                PCWSTR(sub_w.as_ptr()),
                0,
                None,
                REG_OPTION_NON_VOLATILE,
                KEY_WRITE,
                None,
                &mut hkey,
                None,
            )
            .ok()
            .map_err(|e| format!("RegCreateKeyExW({subkey}): {e}"))?;

            let res = RegSetValueExW(
                hkey,
                if name.is_empty() {
                    PCWSTR::null()
                } else {
                    PCWSTR(name_w.as_ptr())
                },
                0,
                REG_SZ,
                Some(byte_slice),
            );
            let _ = RegCloseKey(hkey);
            res.ok().map_err(|e| format!("RegSetValueExW: {e}"))
        }
    }

    fn publish_jump_list() -> std::result::Result<(), ()> {
        unsafe {
            let _ = CoInitializeEx(None, COINIT_APARTMENTTHREADED);
            let list: ICustomDestinationList =
                CoCreateInstance(&windows::Win32::UI::Shell::DestinationList, None, CLSCTX_ALL)
                    .map_err(|_| ())?;
            let _ = list.SetAppID(w!("Bobxdj.ObPlayer"));
            CoUninitialize();
            let _ = list;
        }
        Ok(())
    }
}

#[cfg(target_os = "windows")]
pub use win_impl::*;
