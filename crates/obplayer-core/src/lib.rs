pub mod audio;
pub mod db;
pub mod error;
pub mod online;
pub mod scanner;

use audio::engine::{AudioEngineHandle, HostCommand};
use audio::{
    AudioDeviceInfo, EqConfig, OutputMode, PlaybackStateDto, QueuedTrack, ReplayGainMode,
    SleepTimerMode, TELEMETRY_LEN,
};
use db::{
    AudioMatchOverrideDto, HifiInstanceDto, LibraryDb, LibraryFolderDto, OnlineSettingsDto,
    PlaylistDto, SessionSnapshot, SmartPlaylistDto, TrackDto,
};
use error::Result;
use online::cache::DiskAudioCache;
use online::hifi::{HifiClient, HifiTrackMatch};
use online::resolver::{export_playlist_file, resolve_track_for_playback, ResolvedPlayback};
use online::spotify::{SpotifyClient, SpotifySyncReport};
use online::ytmusic::{YtMusicClient, YtTrackMatch};
use scanner::ScanReport;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

pub struct ObPlayerCore {
    pub data_dir: PathBuf,
    pub db: Mutex<LibraryDb>,
    pub engine: AudioEngineHandle,
    pub cache: DiskAudioCache,
    pub hifi: HifiClient,
    pub ytm: YtMusicClient,
    pub spotify: SpotifyClient,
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
        let cache = DiskAudioCache::new(&dir);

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
            cache,
            hifi: HifiClient::new(),
            ytm: YtMusicClient::new(),
            spotify: SpotifyClient::new(),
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

    // --- Milestone 2: Hybrid Waterfall, Sources, Cache, Overrides, Playlists ---
    pub fn resolve_and_play(
        &self,
        mut track: QueuedTrack,
        queue: Option<Vec<QueuedTrack>>,
        queue_index: Option<usize>,
    ) -> Result<ResolvedPlayback> {
        let resolved = {
            let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
            resolve_track_for_playback(&db, &self.cache, &self.hifi, &self.ytm, &track)?
        };
        track.path = resolved.local_path.clone();
        self.engine.send(HostCommand::PlayTrack {
            track,
            queue,
            queue_index,
        });
        Ok(resolved)
    }

    pub fn search_ytm(&self, query: &str) -> Result<Vec<YtTrackMatch>> {
        self.ytm.search(query)
    }

    pub fn search_hifi(&self, query: &str) -> Result<Vec<HifiTrackMatch>> {
        let instances: Vec<String> = {
            let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
            db.list_hifi_instances()?
                .into_iter()
                .filter(|i| i.enabled)
                .map(|i| i.url)
                .collect()
        };
        self.hifi.search_with_failover(&instances, query)
    }

    pub fn import_ytm_search_to_library(&self, query: &str) -> Result<usize> {
        let items = self.ytm.search(query)?;
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        let mut count = 0usize;
        for m in items {
            let dto = TrackDto {
                id: 0,
                path: format!("ytm://{}", m.video_id),
                title: m.title,
                artist: m.artist.clone(),
                album: m.album,
                album_artist: m.artist,
                genre: String::new(),
                year: None,
                track_number: None,
                disc_number: None,
                duration_secs: m.duration_secs,
                sample_rate: None,
                bit_depth: None,
                bitrate_kbps: None,
                format: "OPUS".into(),
                replay_gain: audio::ReplayGainInfo {
                    track_gain_db: None,
                    album_gain_db: None,
                    track_peak: None,
                    album_peak: None,
                },
                play_count: 0,
                rating: 0,
                source: "ytmusic".into(),
                source_id: Some(m.video_id.clone()),
                isrc: None,
                spotify_uri: None,
                yt_video_id: Some(m.video_id),
                cover_url: m.thumbnail_url,
                bpm: None,
                is_podcast: false,
                resume_secs: 0.0,
                cached_locally: false,
            };
            if db.upsert_track(&dto, 0).is_ok() {
                count += 1;
            }
        }
        Ok(count)
    }

    pub fn download_hifi_flac(
        &self,
        track_id: &str,
        title: &str,
        artist: &str,
        album: &str,
        cover_url: Option<&str>,
    ) -> Result<String> {
        let instances: Vec<String> = {
            let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
            db.list_hifi_instances()?
                .into_iter()
                .filter(|i| i.enabled)
                .map(|i| i.url)
                .collect()
        };
        let target = dirs::audio_dir()
            .unwrap_or_else(|| self.data_dir.join("downloads"))
            .join("ObPlayer");
        let saved = self.hifi.download_flac_to_library(
            &instances,
            track_id,
            title,
            artist,
            album,
            cover_url,
            &target,
        )?;
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        let _ = scanner::scan_folder(&db, &target);
        Ok(saved.to_string_lossy().to_string())
    }

    pub fn spotify_connect_pkce(&self, client_id: &str, redirect_uri: &str) -> Result<String> {
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        self.spotify.start_pkce_auth(&db, client_id, redirect_uri)
    }

    pub fn spotify_sync(&self) -> Result<SpotifySyncReport> {
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        self.spotify.sync_library(&db)
    }

    pub fn spotify_import_playlist_url(&self, url: &str) -> Result<usize> {
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        self.spotify.import_public_playlist_url(&db, url)
    }

    pub fn save_audio_match_override(&self, ov: &AudioMatchOverrideDto) -> Result<()> {
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        db.save_override(ov)
    }

    pub fn list_hifi_instances(&self) -> Result<Vec<HifiInstanceDto>> {
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        db.list_hifi_instances()
    }

    pub fn upsert_hifi_instance(&self, url: &str, priority: i32, enabled: bool) -> Result<()> {
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        db.upsert_hifi_instance(url, priority, enabled)
    }

    pub fn remove_hifi_instance(&self, url: &str) -> Result<()> {
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        db.remove_hifi_instance(url)
    }

    pub fn load_online_settings(&self) -> Result<OnlineSettingsDto> {
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        db.load_online_settings()
    }

    pub fn save_online_settings(&self, s: &OnlineSettingsDto) -> Result<()> {
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        db.save_online_settings(s)
    }

    pub fn total_cache_bytes(&self) -> Result<i64> {
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        db.total_cache_bytes()
    }

    pub fn clear_audio_cache(&self) -> Result<()> {
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        self.cache.clear_cache(&db)
    }

    pub fn list_playlists(&self) -> Result<Vec<PlaylistDto>> {
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        db.list_playlists()
    }

    pub fn get_playlist_tracks(&self, playlist_id: i64) -> Result<Vec<TrackDto>> {
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        db.get_playlist_tracks(playlist_id)
    }

    pub fn export_playlist(&self, playlist_id: i64, name: &str, out_path: &str, fmt: &str) -> Result<()> {
        let tracks = {
            let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
            db.get_playlist_tracks(playlist_id)?
        };
        export_playlist_file(name, &tracks, Path::new(out_path), fmt)
    }

    pub fn save_smart_playlist(&self, sp: &SmartPlaylistDto) -> Result<()> {
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        db.save_smart_playlist(sp)
    }

    pub fn list_smart_playlists(&self) -> Result<Vec<SmartPlaylistDto>> {
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        db.list_smart_playlists()
    }

    pub fn evaluate_smart_playlist(&self, sp: &SmartPlaylistDto) -> Result<Vec<TrackDto>> {
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        db.evaluate_smart_playlist(sp)
    }

    pub fn play_track(
        &self,
        track: QueuedTrack,
        queue: Option<Vec<QueuedTrack>>,
        queue_index: Option<usize>,
    ) {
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
        self.engine
            .send(HostCommand::SetReplayGain { mode, preamp_db });
    }

    pub fn set_sleep_timer(&self, mode: SleepTimerMode) {
        self.engine.send(HostCommand::SetSleepTimer(mode));
    }
}
