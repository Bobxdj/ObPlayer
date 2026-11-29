use super::decoder::AudioDecoder;
use super::eq::ParametricEq;
use super::fft::{SpectrumAnalyzer, SPECTRUM_BANDS};
use super::{
    AudioDeviceInfo, EqConfig, OutputMode, PlaybackStateDto, QueuedTrack, ReplayGainMode,
    RepeatMode, SleepTimerMode, TELEMETRY_LEN,
};
use crate::error::{ObError, Result};
use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use cpal::{Device, SampleRate, Stream, StreamConfig};
use ringbuf::traits::{Consumer, Observer, Producer, Split};
use ringbuf::{HeapProd, HeapRb};
use std::collections::VecDeque;
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

#[derive(Debug)]
pub enum HostCommand {
    PlayTrack {
        track: QueuedTrack,
        queue: Option<Vec<QueuedTrack>>,
        queue_index: Option<usize>,
    },
    SetQueue {
        queue: Vec<QueuedTrack>,
        queue_index: Option<usize>,
    },
    EnqueueNext(QueuedTrack),
    EnqueueEnd(QueuedTrack),
    Play,
    Pause,
    TogglePlayPause,
    Stop,
    Next,
    Prev,
    Seek(f64),
    SetVolume(f32),
    SetMuted(bool),
    SetOutputMode(OutputMode),
    SetOutputDevice(Option<String>),
    SetReplayGain {
        mode: ReplayGainMode,
        preamp_db: f32,
    },
    SetEq(EqConfig),
    SetCrossfade {
        secs: f32,
        smart: bool,
    },
    SetSleepTimer(SleepTimerMode),
    SetPlaybackSpeed(f32),
    SetRepeat(RepeatMode),
    SetSponsorSegments(Vec<(f64, f64)>),
    RestoreSession {
        queue: Vec<QueuedTrack>,
        queue_index: Option<usize>,
        position_secs: f64,
        volume: f32,
    },
    Shutdown,
}

pub struct SharedTelemetry {
    pub position_secs: AtomicU32,
    pub duration_secs: AtomicU32,
    pub is_playing: AtomicBool,
    pub bass_energy: AtomicU32,
    pub spectrum: [AtomicU32; SPECTRUM_BANDS],
}

impl SharedTelemetry {
    pub fn new() -> Self {
        Self {
            position_secs: AtomicU32::new(0.0_f32.to_bits()),
            duration_secs: AtomicU32::new(0.0_f32.to_bits()),
            is_playing: AtomicBool::new(false),
            bass_energy: AtomicU32::new(0.0_f32.to_bits()),
            spectrum: std::array::from_fn(|_| AtomicU32::new(0.0_f32.to_bits())),
        }
    }

    pub fn write_into(&self, out: &mut [f32; TELEMETRY_LEN]) {
        out[0] = f32::from_bits(self.position_secs.load(Ordering::Relaxed));
        out[1] = f32::from_bits(self.duration_secs.load(Ordering::Relaxed));
        out[2] = if self.is_playing.load(Ordering::Relaxed) {
            1.0
        } else {
            0.0
        };
        out[3] = f32::from_bits(self.bass_energy.load(Ordering::Relaxed));
        for i in 0..SPECTRUM_BANDS {
            out[4 + i] = f32::from_bits(self.spectrum[i].load(Ordering::Relaxed));
        }
    }
}

impl Default for SharedTelemetry {
    fn default() -> Self {
        Self::new()
    }
}

pub struct AudioEngineHandle {
    tx: mpsc::Sender<HostCommand>,
    state: Arc<Mutex<PlaybackStateDto>>,
    telemetry: Arc<SharedTelemetry>,
    join: Option<JoinHandle<()>>,
}

impl AudioEngineHandle {
    pub fn spawn() -> Self {
        let (tx, rx) = mpsc::channel::<HostCommand>();
        let state = Arc::new(Mutex::new(PlaybackStateDto {
            volume: 0.85,
            smart_crossfade: true,
            replay_gain_mode: ReplayGainMode::Track,
            playback_speed: 1.0,
            ..Default::default()
        }));
        let telemetry = Arc::new(SharedTelemetry::new());

        let state_clone = Arc::clone(&state);
        let tel_clone = Arc::clone(&telemetry);

        let join = thread::Builder::new()
            .name("obplayer-audio-host".to_string())
            .spawn(move || {
                let mut host = AudioHost::new(rx, state_clone, tel_clone);
                host.run();
            })
            .expect("failed to spawn obplayer-audio-host thread");

        Self {
            tx,
            state,
            telemetry,
            join: Some(join),
        }
    }

    pub fn send(&self, cmd: HostCommand) {
        let _ = self.tx.send(cmd);
    }

    pub fn get_state(&self) -> PlaybackStateDto {
        self.state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
    }

    pub fn get_state_summary(&self) -> PlaybackStateDto {
        let mut st = self
            .state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        st.queue.clear();
        st
    }

    pub fn poll_telemetry(&self, out: &mut [f32; TELEMETRY_LEN]) {
        self.telemetry.write_into(out);
    }

    pub fn list_output_devices() -> Vec<AudioDeviceInfo> {
        let host = cpal::default_host();
        let default_name = host
            .default_output_device()
            .and_then(|d| d.name().ok());
        let mut out = Vec::new();
        if let Ok(devices) = host.output_devices() {
            for d in devices {
                if let Ok(name) = d.name() {
                    let is_default = default_name.as_deref() == Some(name.as_str());
                    out.push(AudioDeviceInfo {
                        id: name.clone(),
                        name,
                        is_default,
                    });
                }
            }
        }
        out
    }
}

impl Drop for AudioEngineHandle {
    fn drop(&mut self) {
        let _ = self.tx.send(HostCommand::Shutdown);
        if let Some(j) = self.join.take() {
            let _ = j.join();
        }
    }
}

enum OutputStreamBackend {
    Cpal(#[allow(dead_code)] Stream),
    #[cfg(target_os = "windows")]
    WasapiExclusive(#[allow(dead_code)] super::wasapi_exclusive::WasapiExclusiveStream),
}

struct ActiveStream {
    _backend: OutputStreamBackend,
    producer: HeapProd<f32>,
    sample_rate: u32,
    channels: usize,
    consumed_frames: Arc<AtomicU64>,
    gain_bits: Arc<AtomicU32>,
    device_error: Arc<AtomicBool>,
    playing_flag: Arc<AtomicBool>,
}

struct AudioHost {
    rx: mpsc::Receiver<HostCommand>,
    state: Arc<Mutex<PlaybackStateDto>>,
    telemetry: Arc<SharedTelemetry>,

    stream: Option<ActiveStream>,
    decoder: Option<AudioDecoder>,
    next_decoder: Option<(usize, AudioDecoder)>,
    pending_samples: VecDeque<f32>,

    eq: ParametricEq,
    spectrum: SpectrumAnalyzer,
    sleep_timer: SleepTimerMode,
    last_tick: Instant,
    seek_base_frames: u64,
    track_start_consumed_frames: u64,

    // Crossfade & SponsorBlock state
    crossfade_tail: Vec<f32>,
    crossfade_pos: usize,
    sponsor_segments: Vec<(f64, f64)>,
    playback_speed: f32,
}

impl AudioHost {
    fn new(
        rx: mpsc::Receiver<HostCommand>,
        state: Arc<Mutex<PlaybackStateDto>>,
        telemetry: Arc<SharedTelemetry>,
    ) -> Self {
        Self {
            rx,
            state,
            telemetry,
            stream: None,
            decoder: None,
            next_decoder: None,
            pending_samples: VecDeque::with_capacity(16384),
            eq: ParametricEq::new(48000, 2, EqConfig::default()),
            spectrum: SpectrumAnalyzer::new(),
            sleep_timer: SleepTimerMode::Off,
            last_tick: Instant::now(),
            seek_base_frames: 0,
            track_start_consumed_frames: 0,
            crossfade_tail: Vec::new(),
            crossfade_pos: 0,
            sponsor_segments: Vec::new(),
            playback_speed: 1.0,
        }
    }

    fn run(&mut self) {
        let mut decode_buf = Vec::with_capacity(8192);

        loop {
            // Drain all pending commands
            while let Ok(cmd) = self.rx.try_recv() {
                if matches!(cmd, HostCommand::Shutdown) {
                    self.stream = None;
                    return;
                }
                self.handle_command(cmd);
            }

            let now = Instant::now();
            let dt = now.duration_since(self.last_tick).as_secs_f64();
            self.last_tick = now;

            // Check device disconnect -> Auto-Pause
            if let Some(ref st) = self.stream {
                if st.device_error.swap(false, Ordering::SeqCst) {
                    self.pause_internal(Some(
                        "Output device disconnected — playback paused".to_string(),
                    ));
                }
            }

            // Update sleep timer
            self.update_sleep_timer(dt);

            // Feed audio ring buffer if playing
            let is_playing = {
                let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
                st.is_playing
            };

            if is_playing {
                self.pump_audio(&mut decode_buf);
            } else {
                let (bass, bands) = self.spectrum.decay();
                self.telemetry
                    .bass_energy
                    .store(bass.to_bits(), Ordering::Relaxed);
                for (i, v) in bands.iter().enumerate() {
                    self.telemetry.spectrum[i].store(v.to_bits(), Ordering::Relaxed);
                }
            }

            self.sync_position_and_telemetry();

            if is_playing {
                thread::sleep(Duration::from_millis(5));
            } else {
                // Sleep a bit longer when idle, or wait for command
                match self.rx.recv_timeout(Duration::from_millis(30)) {
                    Ok(cmd) => {
                        if matches!(cmd, HostCommand::Shutdown) {
                            self.stream = None;
                            return;
                        }
                        self.handle_command(cmd);
                    }
                    Err(mpsc::RecvTimeoutError::Timeout) => {}
                    Err(mpsc::RecvTimeoutError::Disconnected) => return,
                }
            }
        }
    }

    fn handle_command(&mut self, cmd: HostCommand) {
        match cmd {
            HostCommand::PlayTrack {
                track,
                queue,
                queue_index,
            } => {
                {
                    let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
                    if let Some(q) = queue {
                        st.queue = q;
                        st.queue_version = st.queue_version.wrapping_add(1);
                    }
                    if let Some(idx) = queue_index {
                        st.queue_index = Some(idx);
                    } else if st.queue.is_empty() {
                        st.queue = vec![track.clone()];
                        st.queue_index = Some(0);
                        st.queue_version = st.queue_version.wrapping_add(1);
                    }
                    st.status_message = None;
                }
                if let Err(e) = self.load_and_play(&track, 0.0, true) {
                    self.set_status(Some(format!("Playback error: {e}")));
                }
            }
            HostCommand::SetQueue { queue, queue_index } => {
                let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
                st.queue = queue;
                st.queue_index = queue_index;
                st.queue_version = st.queue_version.wrapping_add(1);
                self.next_decoder = None;
            }
            HostCommand::EnqueueNext(track) => {
                let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
                let insert_at = st.queue_index.map(|i| (i + 1).min(st.queue.len())).unwrap_or(0);
                st.queue.insert(insert_at, track);
                st.queue_version = st.queue_version.wrapping_add(1);
                self.next_decoder = None;
            }
            HostCommand::EnqueueEnd(track) => {
                let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
                st.queue.push(track);
                st.queue_version = st.queue_version.wrapping_add(1);
                self.next_decoder = None;
            }
            HostCommand::Play => {
                let has_decoder = self.decoder.is_some();
                if has_decoder {
                    self.set_playing(true);
                } else {
                    let current = {
                        let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
                        st.current_track.clone().or_else(|| {
                            st.queue_index
                                .and_then(|i| st.queue.get(i).cloned())
                                .or_else(|| st.queue.first().cloned())
                        })
                    };
                    if let Some(t) = current {
                        let pos = self.state.lock().unwrap_or_else(|e| e.into_inner()).position_secs;
                        let _ = self.load_and_play(&t, pos, true);
                    }
                }
            }
            HostCommand::Pause => {
                self.pause_internal(None);
            }
            HostCommand::TogglePlayPause => {
                let playing = self.state.lock().unwrap_or_else(|e| e.into_inner()).is_playing;
                if playing {
                    self.pause_internal(None);
                } else {
                    self.handle_command(HostCommand::Play);
                }
            }
            HostCommand::Stop => {
                self.pause_internal(None);
                self.decoder = None;
                self.next_decoder = None;
                self.pending_samples.clear();
                self.seek_base_frames = 0;
                let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
                st.position_secs = 0.0;
            }
            HostCommand::Next => {
                self.advance_track(1);
            }
            HostCommand::Prev => {
                let pos = self.state.lock().unwrap_or_else(|e| e.into_inner()).position_secs;
                if pos > 3.0 {
                    self.seek_internal(0.0);
                } else {
                    self.advance_track(-1);
                }
            }
            HostCommand::Seek(secs) => {
                self.seek_internal(secs);
            }
            HostCommand::SetVolume(v) => {
                {
                    let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
                    st.volume = v.clamp(0.0, 1.0);
                }
                self.update_output_gain();
            }
            HostCommand::SetMuted(m) => {
                {
                    let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
                    st.muted = m;
                }
                self.update_output_gain();
            }
            HostCommand::SetOutputMode(mode) => {
                {
                    let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
                    st.output_mode = mode;
                }
                self.rebuild_stream_if_needed(true);
            }
            HostCommand::SetOutputDevice(dev) => {
                {
                    let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
                    st.selected_device = dev;
                }
                self.rebuild_stream_if_needed(true);
            }
            HostCommand::SetReplayGain { mode, preamp_db } => {
                let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
                st.replay_gain_mode = mode;
                st.replay_gain_preamp_db = preamp_db.clamp(-15.0, 15.0);
            }
            HostCommand::SetEq(cfg) => {
                {
                    let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
                    st.eq = cfg.clone();
                }
                self.eq.update_config(cfg);
            }
            HostCommand::SetCrossfade { secs, smart } => {
                let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
                st.crossfade_secs = secs.clamp(0.0, 12.0);
                st.smart_crossfade = smart;
            }
            HostCommand::SetRepeat(mode) => {
                let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
                st.repeat_mode = mode;
            }
            HostCommand::SetSleepTimer(mode) => {
                self.sleep_timer = mode.clone();
                let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
                match mode {
                    SleepTimerMode::Off => {
                        st.sleep_timer_active = false;
                        st.sleep_timer_remaining_secs = None;
                        st.sleep_timer_end_of_track = false;
                    }
                    SleepTimerMode::Duration { remaining_secs } => {
                        st.sleep_timer_active = true;
                        st.sleep_timer_remaining_secs = Some(remaining_secs.max(1.0));
                        st.sleep_timer_end_of_track = false;
                    }
                    SleepTimerMode::EndOfTrack => {
                        st.sleep_timer_active = true;
                        st.sleep_timer_remaining_secs = None;
                        st.sleep_timer_end_of_track = true;
                    }
                }
                drop(st);
                self.update_output_gain();
            }
            HostCommand::SetPlaybackSpeed(speed) => {
                let clamped = speed.clamp(0.75, 2.5);
                self.playback_speed = clamped;
                let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
                st.playback_speed = clamped;
            }
            HostCommand::SetSponsorSegments(segs) => {
                self.sponsor_segments = segs;
            }
            HostCommand::RestoreSession {
                queue,
                queue_index,
                position_secs,
                volume,
            } => {
                let track = queue_index
                    .and_then(|i| queue.get(i).cloned())
                    .or_else(|| queue.first().cloned());
                {
                    let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
                    st.queue = queue;
                    st.queue_index = queue_index;
                    st.queue_version = st.queue_version.wrapping_add(1);
                    st.volume = volume.clamp(0.0, 1.0);
                    st.position_secs = position_secs;
                    st.current_track = track.clone();
                }
                if let Some(t) = track {
                    let _ = self.load_and_play(&t, position_secs, false);
                }
            }
            HostCommand::Shutdown => {}
        }
    }

    fn set_status(&self, msg: Option<String>) {
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        st.status_message = msg;
    }

    fn set_playing(&mut self, playing: bool) {
        {
            let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            st.is_playing = playing;
            if playing {
                st.status_message = None;
            }
        }
        if let Some(ref st) = self.stream {
            st.playing_flag.store(playing, Ordering::SeqCst);
        }
        self.telemetry.is_playing.store(playing, Ordering::Relaxed);
    }

    fn pause_internal(&mut self, reason: Option<String>) {
        {
            let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            st.is_playing = false;
            if reason.is_some() {
                st.status_message = reason;
            }
        }
        if let Some(ref st) = self.stream {
            st.playing_flag.store(false, Ordering::SeqCst);
        }
        self.telemetry.is_playing.store(false, Ordering::Relaxed);
    }

    fn load_and_play(&mut self, track: &QueuedTrack, seek_secs: f64, autoplay: bool) -> Result<()> {
        let mut dec = AudioDecoder::open(Path::new(&track.path))?;
        if seek_secs > 0.05 {
            let _ = dec.seek(seek_secs);
        }

        let sr = dec.sample_rate;
        let ch = dec.channels;
        let dur = if dec.duration_secs > 0.0 {
            dec.duration_secs
        } else {
            track.duration_secs
        };

        self.ensure_stream(sr, ch)?;

        let stream_sr = self.stream.as_ref().map(|s| s.sample_rate).unwrap_or(sr);
        let stream_ch = self.stream.as_ref().map(|s| s.channels).unwrap_or(ch);
        let consumed_now = self
            .stream
            .as_ref()
            .map(|s| s.consumed_frames.load(Ordering::Relaxed))
            .unwrap_or(0);

        self.eq.set_format(stream_sr, stream_ch);
        self.eq.reset_state();
        self.pending_samples.clear();
        self.crossfade_tail.clear();
        self.crossfade_pos = 0;
        self.sponsor_segments.clear();
        self.next_decoder = None;
        self.decoder = Some(dec);
        self.seek_base_frames = (seek_secs * stream_sr as f64) as u64;
        self.track_start_consumed_frames = consumed_now;

        {
            let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            st.current_track = Some(track.clone());
            st.duration_secs = dur;
            st.position_secs = seek_secs;
            st.sample_rate = sr;
            st.channels = ch as u16;
        }
        self.telemetry
            .duration_secs
            .store((dur as f32).to_bits(), Ordering::Relaxed);

        self.set_playing(autoplay);
        self.update_output_gain();
        Ok(())
    }

    fn seek_internal(&mut self, secs: f64) {
        let secs = secs.max(0.0);
        if let Some(ref mut dec) = self.decoder {
            if dec.seek(secs).is_ok() {
                self.pending_samples.clear();
                self.eq.reset_state();
                if let Some(ref st) = self.stream {
                    let sr = st.sample_rate;
                    self.seek_base_frames = (secs * sr as f64) as u64;
                    self.track_start_consumed_frames = st.consumed_frames.load(Ordering::Relaxed);
                }
                let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
                st.position_secs = secs;
                self.telemetry
                    .position_secs
                    .store((secs as f32).to_bits(), Ordering::Relaxed);
            }
        }
    }

    fn advance_track(&mut self, delta: isize) {
        let next = {
            let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            if st.queue.is_empty() {
                None
            } else {
                let cur = st.queue_index.unwrap_or(0) as isize;
                let len = st.queue.len() as isize;
                let mut target = cur + delta;
                // Repeat All wraps the queue in both directions instead of stopping at the ends.
                if st.repeat_mode == RepeatMode::All {
                    if len == 1 {
                        target = 0;
                    } else if target >= len {
                        target = if delta > 0 { 0 } else { len - 1 };
                    } else if target < 0 {
                        target = if delta < 0 { len - 1 } else { 0 };
                    }
                }
                if target >= 0 && target < len {
                    st.queue_index = Some(target as usize);
                    Some(st.queue[target as usize].clone())
                } else {
                    None
                }
            }
        };

        if let Some(t) = next {
            if let Err(e) = self.load_and_play(&t, 0.0, true) {
                self.set_status(Some(format!("Playback error: {e}")));
            }
        } else {
            self.pause_internal(None);
        }
    }

    fn rebuild_stream_if_needed(&mut self, force: bool) {
        if !force && self.stream.is_some() {
            return;
        }
        let (sr, ch) = self
            .decoder
            .as_ref()
            .map(|d| (d.sample_rate, d.channels))
            .unwrap_or((48000, 2));
        self.stream = None;
        if let Err(e) = self.ensure_stream(sr, ch) {
            self.set_status(Some(format!("Audio device error: {e}")));
            self.pause_internal(None);
        }
    }

    fn ensure_stream(&mut self, desired_sr: u32, desired_ch: usize) -> Result<()> {
        let (mode, selected_dev) = {
            let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            (st.output_mode, st.selected_device.clone())
        };

        if let Some(ref existing) = self.stream {
            if mode == OutputMode::Shared {
                return Ok(());
            }
            if existing.sample_rate == desired_sr && existing.channels == desired_ch {
                return Ok(());
            }
        }

        let host = cpal::default_host();
        let device: Device = if let Some(ref name) = selected_dev {
            host.output_devices()
                .ok()
                .and_then(|mut ds| ds.find(|d| d.name().ok().as_deref() == Some(name.as_str())))
                .or_else(|| host.default_output_device())
                .ok_or_else(|| ObError::AudioDevice("No output device available".into()))?
        } else {
            host.default_output_device()
                .ok_or_else(|| ObError::AudioDevice("No default output device".into()))?
        };

        let config = if mode == OutputMode::WasapiExclusive {
            // Try matching exact track sample rate & channels
            StreamConfig {
                channels: desired_ch.min(2) as u16,
                sample_rate: SampleRate(desired_sr),
                buffer_size: cpal::BufferSize::Default,
            }
        } else {
            let def = device
                .default_output_config()
                .map_err(|e| ObError::AudioDevice(format!("Default config failed: {e}")))?;
            def.config()
        };

        let stream_sr = config.sample_rate.0;
        let stream_ch = config.channels as usize;

        #[cfg(target_os = "windows")]
        if mode == OutputMode::WasapiExclusive {
            let rb_cap = (stream_sr as usize * stream_ch * 3) / 2;
            let rb = HeapRb::<f32>::new(rb_cap.max(16384));
            let (producer, consumer) = rb.split();
            let consumed_frames = Arc::new(AtomicU64::new(0));
            let gain_bits = Arc::new(AtomicU32::new(0.85_f32.to_bits()));
            let device_error = Arc::new(AtomicBool::new(false));
            let playing_flag = Arc::new(AtomicBool::new(false));
            match super::wasapi_exclusive::spawn_wasapi_exclusive(
                selected_dev.clone(),
                desired_sr,
                desired_ch.min(2),
                consumer,
                Arc::clone(&consumed_frames),
                Arc::clone(&gain_bits),
                Arc::clone(&device_error),
                Arc::clone(&playing_flag),
            ) {
                Ok(ex_stream) => {
                    self.stream = Some(ActiveStream {
                        _backend: OutputStreamBackend::WasapiExclusive(ex_stream),
                        producer,
                        sample_rate: desired_sr,
                        channels: desired_ch.min(2),
                        consumed_frames,
                        gain_bits,
                        device_error,
                        playing_flag,
                    });
                    self.update_output_gain();
                    return Ok(());
                }
                Err(e) => {
                    self.set_status(Some(format!(
                        "WASAPI Exclusive fallback to Shared: {e}"
                    )));
                    let def = device
                        .default_output_config()
                        .map_err(|er| ObError::AudioDevice(format!("Fallback config: {er}")))?;
                    let fb_cfg = def.config();
                    return self.start_cpal_stream(&device, &fb_cfg);
                }
            }
        }

        self.start_cpal_stream(&device, &config)
    }

    fn start_cpal_stream(&mut self, device: &Device, config: &StreamConfig) -> Result<()> {
        let sr = config.sample_rate.0;
        let ch = config.channels as usize;
        let rb = HeapRb::<f32>::new(((sr as usize * ch * 3) / 2).max(16384));
        let (producer, mut consumer) = rb.split();

        let consumed_frames = Arc::new(AtomicU64::new(0));
        let gain_bits = Arc::new(AtomicU32::new(0.85_f32.to_bits()));
        let device_error = Arc::new(AtomicBool::new(false));
        let playing_flag = Arc::new(AtomicBool::new(false));

        let c_frames = Arc::clone(&consumed_frames);
        let c_gain = Arc::clone(&gain_bits);
        let c_err = Arc::clone(&device_error);
        let c_play = Arc::clone(&playing_flag);

        let stream = device
            .build_output_stream(
                config,
                move |data: &mut [f32], _: &cpal::OutputCallbackInfo| {
                    if !c_play.load(Ordering::Relaxed) {
                        data.fill(0.0);
                        return;
                    }
                    let gain = f32::from_bits(c_gain.load(Ordering::Relaxed));
                    let popped = consumer.pop_slice(data);
                    for s in &mut data[..popped] {
                        *s = (*s * gain).clamp(-1.0, 1.0);
                    }
                    if popped < data.len() {
                        data[popped..].fill(0.0);
                    }
                    c_frames.fetch_add((popped / ch) as u64, Ordering::Relaxed);
                },
                move |_err| {
                    c_err.store(true, Ordering::SeqCst);
                },
                None,
            )
            .map_err(|e| ObError::AudioDevice(format!("Output stream failed: {e}")))?;

        stream
            .play()
            .map_err(|e| ObError::AudioDevice(format!("Stream play failed: {e}")))?;

        self.stream = Some(ActiveStream {
            _backend: OutputStreamBackend::Cpal(stream),
            producer,
            sample_rate: sr,
            channels: ch,
            consumed_frames,
            gain_bits,
            device_error,
            playing_flag,
        });

        self.update_output_gain();
        Ok(())
    }

    fn pump_audio(&mut self, decode_buf: &mut Vec<f32>) {
        let (stream_sr, stream_ch, vacant) = match self.stream {
            Some(ref s) => (s.sample_rate, s.channels, s.producer.vacant_len()),
            None => return,
        };

        if vacant < 1024 {
            return;
        }

        // Fill pending_samples up to vacant
        while self.pending_samples.len() < vacant {
            let Some(ref mut dec) = self.decoder else {
                break;
            };
            let src_sr = dec.sample_rate;
            let src_ch = dec.channels;

            match dec.next_packet(decode_buf) {
                Ok(true) => {
                    if decode_buf.is_empty() {
                        continue;
                    }
                    let rg_gain = self.current_replay_gain();
                    if (rg_gain - 1.0).abs() > 0.001 {
                        for s in decode_buf.iter_mut() {
                            *s *= rg_gain;
                        }
                    }
                    let adapted = adapt_audio(
                        decode_buf,
                        src_sr,
                        src_ch,
                        stream_sr,
                        stream_ch,
                        self.playback_speed,
                    );
                    self.pending_samples.extend(adapted);
                }
                Ok(false) => {
                    // Track EOF! Handle SleepTimer EndOfTrack or Gapless transition
                    if matches!(self.sleep_timer, SleepTimerMode::EndOfTrack) {
                        self.sleep_timer = SleepTimerMode::Off;
                        {
                            let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
                            st.sleep_timer_active = false;
                            st.sleep_timer_end_of_track = false;
                        }
                        self.pause_internal(Some("Sleep timer: paused at end of track".into()));
                        break;
                    }

                    if !self.transition_gapless() {
                        // End of queue
                        self.decoder = None;
                        if self.pending_samples.is_empty() {
                            self.pause_internal(None);
                        }
                        break;
                    }
                }
                Err(e) => {
                    self.pause_internal(Some(format!("Decode error: {e}")));
                    break;
                }
            }
        }

        // Pull chunk from pending_samples, run EQ + FFT, push to ringbuf
        let to_push = vacant.min(self.pending_samples.len());
        if to_push == 0 {
            return;
        }

        let mut chunk: Vec<f32> = self.pending_samples.drain(..to_push).collect();
        if self.crossfade_pos < self.crossfade_tail.len() {
            let total = self.crossfade_tail.len().max(1);
            for s in chunk.iter_mut() {
                if self.crossfade_pos >= total {
                    break;
                }
                let t = self.crossfade_pos as f32 / total as f32;
                *s = *s * t + self.crossfade_tail[self.crossfade_pos] * (1.0 - t);
                self.crossfade_pos += 1;
            }
            if self.crossfade_pos >= total {
                self.crossfade_tail.clear();
                self.crossfade_pos = 0;
            }
        }
        self.eq.process_interleaved(&mut chunk);
        self.spectrum.push_interleaved(&chunk, stream_ch);
        let (bass, bands) = self.spectrum.compute(stream_sr);

        self.telemetry
            .bass_energy
            .store(bass.to_bits(), Ordering::Relaxed);
        for (i, v) in bands.iter().enumerate() {
            self.telemetry.spectrum[i].store(v.to_bits(), Ordering::Relaxed);
        }

        if let Some(ref mut s) = self.stream {
            s.producer.push_slice(&chunk);
        }
    }

    fn transition_gapless(&mut self) -> bool {
        let (next_info, prev_track, cf_secs, smart_cf, repeat) = {
            let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            let prev = st.current_track.clone();
            let cf = st.crossfade_secs;
            let smart = st.smart_crossfade;
            let rep = st.repeat_mode;
            let next_idx = st.queue_index.map(|i| i + 1).unwrap_or(0);
            // Repeat All wraps from the last track back to the first.
            let next_idx = if next_idx < st.queue.len() {
                Some(next_idx)
            } else {
                (rep == RepeatMode::All && !st.queue.is_empty()).then_some(0)
            };
            let next = match next_idx {
                Some(idx) => {
                    st.queue_index = Some(idx);
                    Some(st.queue[idx].clone())
                }
                None => None,
            };
            (next, prev, cf, smart, rep)
        };

        // Repeat One: replay the same track from the beginning.
        if repeat == RepeatMode::One {
            let Some(cur) = prev_track else {
                return false;
            };
            if let Err(e) = self.load_and_play(&cur, 0.0, true) {
                self.set_status(Some(format!("Playback error: {e}")));
            }
            return true;
        }

        let Some(next_track) = next_info else {
            return false;
        };

        let Ok(dec) = AudioDecoder::open(Path::new(&next_track.path)) else {
            return false;
        };

        // Smart Crossfade: skip crossfade during sequential album playback
        let apply_cf = cf_secs > 0.1
            && !prev_track
                .as_ref()
                .is_some_and(|p| smart_cf && is_same_album_sequential(p, &next_track));
        if apply_cf && !self.pending_samples.is_empty() {
            let max_len = self
                .stream
                .as_ref()
                .map(|s| (s.sample_rate as f32 * s.channels as f32 * cf_secs) as usize)
                .unwrap_or(0);
            self.crossfade_tail = self
                .pending_samples
                .drain(..self.pending_samples.len().min(max_len))
                .collect();
            self.crossfade_pos = 0;
        } else {
            self.crossfade_tail.clear();
            self.crossfade_pos = 0;
        }
        self.sponsor_segments.clear();

        let dur = if dec.duration_secs > 0.0 {
            dec.duration_secs
        } else {
            next_track.duration_secs
        };
        let sr = dec.sample_rate;
        let ch = dec.channels as u16;
        self.decoder = Some(dec);

        if let Some(ref s) = self.stream {
            self.seek_base_frames = 0;
            self.track_start_consumed_frames = s.consumed_frames.load(Ordering::Relaxed);
        }

        {
            let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            st.current_track = Some(next_track);
            st.duration_secs = dur;
            st.position_secs = 0.0;
            st.sample_rate = sr;
            st.channels = ch;
        }
        self.telemetry
            .duration_secs
            .store((dur as f32).to_bits(), Ordering::Relaxed);
        true
    }

    fn current_replay_gain(&self) -> f32 {
        let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let Some(ref track) = st.current_track else {
            return 1.0;
        };
        let (gain_db, peak) = match st.replay_gain_mode {
            ReplayGainMode::Off => return 1.0,
            ReplayGainMode::Track => (
                track.replay_gain.track_gain_db.or(track.replay_gain.album_gain_db),
                track.replay_gain.track_peak.or(track.replay_gain.album_peak),
            ),
            ReplayGainMode::Album => (
                track.replay_gain.album_gain_db.or(track.replay_gain.track_gain_db),
                track.replay_gain.album_peak.or(track.replay_gain.track_peak),
            ),
        };
        let total_db = gain_db.unwrap_or(0.0) + st.replay_gain_preamp_db;
        let mut linear = 10.0_f32.powf(total_db / 20.0);
        if let Some(p) = peak {
            if p > 0.0 && linear * p > 1.0 {
                linear = 1.0 / p;
            }
        }
        linear.clamp(0.05, 4.0)
    }

    fn update_sleep_timer(&mut self, dt: f64) {
        let mut finished = false;
        let mut needs_gain_update = false;
        if let SleepTimerMode::Duration { ref mut remaining_secs } = self.sleep_timer {
            let is_playing = self.state.lock().unwrap_or_else(|e| e.into_inner()).is_playing;
            if is_playing {
                *remaining_secs -= dt;
                if *remaining_secs <= 5.0 {
                    needs_gain_update = true;
                }
                if *remaining_secs <= 0.0 {
                    finished = true;
                } else {
                    let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
                    st.sleep_timer_remaining_secs = Some(*remaining_secs);
                }
            }
        }
        if finished {
            self.sleep_timer = SleepTimerMode::Off;
            {
                let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
                st.sleep_timer_active = false;
                st.sleep_timer_remaining_secs = None;
            }
            self.pause_internal(Some("Sleep timer finished".into()));
            self.update_output_gain();
        } else if needs_gain_update {
            self.update_output_gain();
        }
    }

    fn update_output_gain(&self) {
        let (vol, muted) = {
            let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            (st.volume, st.muted)
        };
        let sleep_fade = match self.sleep_timer {
            SleepTimerMode::Duration { remaining_secs } if remaining_secs < 5.0 => {
                (remaining_secs / 5.0).clamp(0.0, 1.0) as f32
            }
            _ => 1.0,
        };
        let final_gain = if muted { 0.0 } else { vol * sleep_fade };
        if let Some(ref s) = self.stream {
            s.gain_bits.store(final_gain.to_bits(), Ordering::Relaxed);
        }
    }

    fn sync_position_and_telemetry(&mut self) {
        let Some(ref s) = self.stream else {
            return;
        };
        let consumed = s.consumed_frames.load(Ordering::Relaxed);
        let frames_played = consumed.saturating_sub(self.track_start_consumed_frames);
        let total_frames =
            self.seek_base_frames + ((frames_played as f64) * self.playback_speed as f64) as u64;
        let pos = total_frames as f64 / s.sample_rate.max(1) as f64;

        // SponsorBlock auto-skip
        if let Some(&(_, end)) = self
            .sponsor_segments
            .iter()
            .find(|&&(start, end)| pos >= start && pos < end - 0.5)
        {
            self.seek_internal(end);
            return;
        }

        self.telemetry
            .position_secs
            .store((pos as f32).to_bits(), Ordering::Relaxed);

        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        st.position_secs = pos;
    }
}

/// Convert channel count, sample rate, and playback speed cleanly.
fn adapt_audio(
    input: &[f32],
    src_sr: u32,
    src_ch: usize,
    dst_sr: u32,
    dst_ch: usize,
    playback_speed: f32,
) -> Vec<f32> {
    if src_sr == dst_sr && src_ch == dst_ch && (playback_speed - 1.0).abs() < 0.005 {
        return input.to_vec();
    }

    let src_frames = input.len() / src_ch.max(1);
    if src_frames == 0 {
        return Vec::new();
    }

    // Channel conversion first
    let mut ch_buf = Vec::with_capacity(src_frames * dst_ch);
    if src_ch == dst_ch {
        ch_buf.extend_from_slice(input);
    } else if src_ch == 1 && dst_ch == 2 {
        for &s in input {
            ch_buf.push(s);
            ch_buf.push(s);
        }
    } else {
        for frame in input.chunks(src_ch) {
            for c in 0..dst_ch {
                ch_buf.push(frame[c.min(frame.len() - 1)]);
            }
        }
    }

    if src_sr == dst_sr && (playback_speed - 1.0).abs() < 0.005 {
        return ch_buf;
    }

    // Linear interpolation resampling for rate / speed adaptation
    let ratio = (src_sr as f64 / dst_sr as f64) * (playback_speed.clamp(0.75, 2.5) as f64);
    let dst_frames = ((src_frames as f64) / ratio).ceil() as usize;
    let mut out = Vec::with_capacity(dst_frames * dst_ch);

    for i in 0..dst_frames {
        let src_pos = i as f64 * ratio;
        let idx0 = (src_pos.floor() as usize).min(src_frames - 1);
        let idx1 = (idx0 + 1).min(src_frames - 1);
        let frac = (src_pos - idx0 as f64) as f32;
        for c in 0..dst_ch {
            let s0 = ch_buf[idx0 * dst_ch + c];
            let s1 = ch_buf[idx1 * dst_ch + c];
            out.push(s0 + (s1 - s0) * frac);
        }
    }
    out
}

fn is_same_album_sequential(a: &QueuedTrack, b: &QueuedTrack) -> bool {
    if a.album.is_empty() || a.album != b.album {
        return false;
    }
    let same_artist = (!a.album_artist.is_empty() && a.album_artist == b.album_artist)
        || a.artist == b.artist;
    if !same_artist {
        return false;
    }
    match (a.track_number, b.track_number) {
        (Some(ta), Some(tb)) => {
            a.disc_number == b.disc_number && tb == ta + 1
        }
        _ => true,
    }
}
