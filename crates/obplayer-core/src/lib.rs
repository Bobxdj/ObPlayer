pub mod audio;
pub mod db;
pub mod error;
pub mod scanner;

use audio::engine::{AudioEngineHandle, HostCommand};
use audio::{AudioDeviceInfo, EqConfig, OutputMode, PlaybackStateDto, QueuedTrack, ReplayGainMode, SleepTimerMode, TELEMETRY_LEN};
use db::{LibraryDb, LibraryFolderDto, SessionSnapshot, TrackDto};
use error::Result;
use scanner::ScanReport;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

pub struct ObPlayerCore {
    pub data_dir: PathBuf,
    pub db: Mutex<LibraryDb>,
    pub engine: AudioEngineHandle,
}

impl ObPlayerCore {
    pub fn init(data_dir: Option<PathBuf>) -> Result<Self> {
        let dir = data_dir.unwrap_or_else(|| {
            dirs::data_local_dir()
                .unwrap_or_else(|| PathBuf::from("."))
                .join("ObPlayer")
        });
        std::fs::create_dir_all(&dir)?;
        let db_path = dir.join("obplayer.db");
        let db = LibraryDb::open(&db_path)?;
        let engine = AudioEngineHandle::spawn();

        // Restore previous session if available
        if let Ok(Some(snap)) = db.load_session() {
            engine.send(HostCommand::SetOutputMode(snap.output_mode));
            engine.send(HostCommand::SetOutputDevice(snap.selected_device.clone()));
            engine.send(HostCommand::SetReplayGain {
                mode: snap.replay_gain_mode,
                preamp_db: snap.replay_gain_preamp_db,
            });
            engine.send(HostCommand::SetCrossfade {
                secs: snap.crossfade_secs,
                smart: snap.smart_crossfade,
            });
            engine.send(HostCommand::SetEq(snap.eq.clone()));
            if !snap.queue.is_empty() {
                engine.send(HostCommand::RestoreSession {
                    queue: snap.queue,
                    queue_index: snap.queue_index,
                    position_secs: snap.position_secs,
                    volume: snap.volume,
                });
            } else {
                engine.send(HostCommand::SetVolume(snap.volume));
            }
        }

        Ok(Self {
            data_dir: dir,
            db: Mutex::new(db),
            engine,
        })
    }

    pub fn scan_folder(&self, folder: &str) -> Result<ScanReport> {
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        scanner::scan_folder(&db, Path::new(folder))
    }

    pub fn list_folders(&self) -> Result<Vec<LibraryFolderDto>> {
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        db.list_folders()
    }

    pub fn remove_folder(&self, folder: &str) -> Result<()> {
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        db.remove_folder(folder)
    }

    pub fn query_tracks(&self, search: &str, limit: i64, offset: i64) -> Result<Vec<TrackDto>> {
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        db.query_tracks(search, limit, offset)
    }

    pub fn track_count(&self) -> Result<i64> {
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        db.track_count()
    }

    pub fn list_output_devices(&self) -> Vec<AudioDeviceInfo> {
        AudioEngineHandle::list_output_devices()
    }

    pub fn get_state(&self) -> PlaybackStateDto {
        self.engine.get_state()
    }

    pub fn poll_telemetry(&self, out: &mut [f32; TELEMETRY_LEN]) {
        self.engine.poll_telemetry(out);
    }

    pub fn save_session_now(&self) -> Result<()> {
        let st = self.engine.get_state();
        let snap = SessionSnapshot {
            queue: st.queue,
            queue_index: st.queue_index,
            position_secs: st.position_secs,
            volume: st.volume,
            output_mode: st.output_mode,
            selected_device: st.selected_device,
            replay_gain_mode: st.replay_gain_mode,
            replay_gain_preamp_db: st.replay_gain_preamp_db,
            crossfade_secs: st.crossfade_secs,
            smart_crossfade: st.smart_crossfade,
            eq: st.eq,
        };
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        db.save_session(&snap)
    }

    pub fn save_device_eq_preset(&self, device: &str, eq: &EqConfig) -> Result<()> {
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        db.save_eq_preset(device, eq)
    }

    pub fn load_device_eq_preset(&self, device: &str) -> Result<Option<EqConfig>> {
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        db.load_eq_preset(device)
    }

    pub fn send_command(&self, cmd: HostCommand) {
        self.engine.send(cmd);
    }

    pub fn play_track(&self, track: QueuedTrack, queue: Option<Vec<QueuedTrack>>, queue_index: Option<usize>) {
        self.engine.send(HostCommand::PlayTrack {
            track,
            queue,
            queue_index,
        });
    }

    pub fn set_output_mode(&self, mode: OutputMode) {
        self.engine.send(HostCommand::SetOutputMode(mode));
    }

    pub fn set_replay_gain(&self, mode: ReplayGainMode, preamp_db: f32) {
        self.engine.send(HostCommand::SetReplayGain { mode, preamp_db });
    }

    pub fn set_sleep_timer(&self, mode: SleepTimerMode) {
        self.engine.send(HostCommand::SetSleepTimer(mode));
    }
}
