pub mod artwork;
pub mod audio;
pub mod db;
pub mod error;
pub mod health;
pub mod integrations;
pub mod lyrics;
pub mod online;
pub mod scanner;
pub mod windows_native;

use artwork::{AnimatedCoverDecoder, AnimatedFrameFeed, ArtworkResolver, ResolvedArtworkDto};
use audio::engine::{AudioEngineHandle, HostCommand};
use audio::{
    AudioDeviceInfo, EqConfig, OutputMode, PlaybackStateDto, QueuedTrack, ReplayGainMode,
    SleepTimerMode, TELEMETRY_LEN,
};
use db::{
    AudioMatchOverrideDto, DesktopSettingsDto, HifiInstanceDto, LibraryDb, LibraryFolderDto,
    MediaVisualSettingsDto, OnlineSettingsDto, PlaylistDto, SessionSnapshot, SmartPlaylistDto,
    TrackDto,
};
use error::Result;
use health::{check_all_apis, ApiHealthItem, DebugLogEntry, DebugLogger};
use integrations::SocialIntegrations;
use lyrics::{LyricsDocument, LyricsWaterfall};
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
    pub lyrics: LyricsWaterfall,
    pub artwork: ArtworkResolver,
    pub video_decoder: Mutex<AnimatedCoverDecoder>,
    pub anim_feed: AnimatedFrameFeed,
    pub logger: DebugLogger,
    pub social: SocialIntegrations,
    #[cfg(target_os = "windows")]
    pub win_shell: windows_native::WindowsShellHost,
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

        let logger = DebugLogger::default();
        let desktop_cfg = db.load_desktop_settings().unwrap_or_default();
        #[cfg(target_os = "windows")]
        let win_shell = windows_native::WindowsShellHost::start(
            &engine,
            &logger,
            desktop_cfg.auto_pause_on_lock,
        );
        let decoder = AnimatedCoverDecoder::new();
        let anim_feed = decoder.frame_feed();

        Ok(Self {
            data_dir: dir,
            db: Mutex::new(db),
            engine,
            cache,
            hifi: HifiClient::new(),
            ytm: YtMusicClient::new(),
            spotify: SpotifyClient::new(),
            lyrics: LyricsWaterfall::new(),
            artwork: ArtworkResolver::new(),
            video_decoder: Mutex::new(decoder),
            anim_feed,
            logger,
            social: SocialIntegrations::new(),
            #[cfg(target_os = "windows")]
            win_shell,
        })
    }

    pub fn scan_folder(&self, folder: &str) -> Result<ScanReport> {
        scanner::scan_folder(&self.db, Path::new(folder))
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

    pub fn get_state_summary(&self) -> PlaybackStateDto {
        self.engine.get_state_summary()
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
        let sponsor_enabled = {
            let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
            db.load_online_settings()
                .unwrap_or_default()
                .sponsorblock_enabled
        };
        let resolved =
            resolve_track_for_playback(&self.db, &self.cache, &self.hifi, &self.ytm, &track)?;
        let yt_vid = track.yt_video_id.clone();
        track.path = resolved.local_path.clone();
        self.engine.send(HostCommand::PlayTrack {
            track,
            queue,
            queue_index,
        });
        if sponsor_enabled {
            if let Some(vid) = yt_vid.filter(|v| !v.is_empty()) {
                let segs: Vec<(f64, f64)> = self
                    .ytm
                    .fetch_sponsorblock_segments(&vid)
                    .into_iter()
                    .map(|s| (s.start_secs, s.end_secs))
                    .collect();
                if !segs.is_empty() {
                    self.engine.send(HostCommand::SetSponsorSegments(segs));
                }
            }
        }
        Ok(resolved)
    }

    pub fn start_auto_dj_radio(&self, video_id: &str) -> Result<usize> {
        let items = self.ytm.fetch_radio_next(video_id)?;
        let count = items.len();
        for m in items {
            let q = QueuedTrack {
                id: 0,
                path: format!("ytm://{}", m.video_id),
                title: m.title,
                artist: m.artist.clone(),
                album: m.album,
                album_artist: m.artist,
                track_number: None,
                disc_number: None,
                duration_secs: m.duration_secs,
                replay_gain: audio::ReplayGainInfo {
                    track_gain_db: None,
                    album_gain_db: None,
                    track_peak: None,
                    album_peak: None,
                },
                source: "ytmusic".into(),
                isrc: None,
                spotify_uri: None,
                yt_video_id: Some(m.video_id),
                is_podcast: false,
            };
            self.engine.send(HostCommand::EnqueueEnd(q));
        }
        Ok(count)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn update_track_tags(
        &self,
        path: &str,
        title: &str,
        artist: &str,
        album: &str,
        genre: &str,
        year: Option<u32>,
        track_number: Option<u32>,
    ) -> Result<()> {
        scanner::write_track_tags(Path::new(path), title, artist, album, genre, year, track_number)?;
        if let Some(ext) = Path::new(path).extension().and_then(|e| e.to_str()) {
            if let Ok(dto) = scanner::extract_track_metadata(Path::new(path), ext) {
                let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
                let _ = db.upsert_track(&dto, 0);
            }
        }
        Ok(())
    }

    pub fn auto_tag_via_deezer(&self, path: &str, artist: &str, title: &str) -> Result<Option<(String, String)>> {
        if let Some((album, bpm, _cover)) = online::resolver::fetch_deezer_metadata(artist, title) {
            let _ = scanner::write_track_tags(Path::new(path), title, artist, &album, "", None, None);
            if let Some(ext) = Path::new(path).extension().and_then(|e| e.to_str()) {
                if let Ok(dto) = scanner::extract_track_metadata(Path::new(path), ext) {
                    let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
                    let _ = db.upsert_track(&dto, 0);
                }
            }
            return Ok(Some((album, bpm)));
        }
        if let Some((album, year, _cover)) = online::resolver::fetch_musicbrainz_metadata(artist, title) {
            let _ = scanner::write_track_tags(Path::new(path), title, artist, &album, "", year, None);
            if let Some(ext) = Path::new(path).extension().and_then(|e| e.to_str()) {
                if let Ok(dto) = scanner::extract_track_metadata(Path::new(path), ext) {
                    let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
                    let _ = db.upsert_track(&dto, 0);
                }
            }
            return Ok(Some((album, year.map(|y| y.to_string()).unwrap_or_default())));
        }
        Ok(None)
    }

    pub fn organize_track(
        &self,
        old_path: &str,
        base_dir: &str,
        artist: &str,
        album: &str,
        track_number: Option<u32>,
        title: &str,
    ) -> Result<String> {
        let new_path = scanner::organize_track_file(
            Path::new(old_path),
            Path::new(base_dir),
            artist,
            album,
            track_number,
            title,
        )?;
        let new_str = new_path.to_string_lossy().to_string();
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        db.update_track_path(old_path, &new_str)?;
        Ok(new_str)
    }

    pub fn set_track_podcast(&self, track_id: i64, is_podcast: bool) -> Result<()> {
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        db.set_track_podcast(track_id, is_podcast)
    }

    pub fn import_ytm_home_to_library(&self) -> Result<usize> {
        let items = self.ytm.fetch_home_feed()?;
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

    pub fn update_podcast_resume(&self, track_id: i64, secs: f64) -> Result<()> {
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        db.update_podcast_resume(track_id, secs)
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
        let _ = scanner::scan_folder(&self.db, &target);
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

    // --- Milestone 3: Lyrics, Animated Artwork, Low-GPU, API Health ---
    #[allow(clippy::too_many_arguments)]
    pub fn fetch_lyrics(
        &self,
        track_key: &str,
        title: &str,
        artist: &str,
        album: &str,
        duration_secs: f64,
        yt_video_id: Option<&str>,
    ) -> Option<LyricsDocument> {
        self.lyrics.fetch_or_cached(
            &self.db,
            &self.logger,
            track_key,
            title,
            artist,
            album,
            duration_secs,
            yt_video_id,
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub fn resolve_artwork(
        &self,
        track_key: &str,
        title: &str,
        artist: &str,
        album: &str,
        spotify_uri: Option<&str>,
        fallback_cover_url: Option<&str>,
    ) -> ResolvedArtworkDto {
        let (priority, low_gpu, cover_quality) = {
            let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
            let vs = db.load_visual_settings().unwrap_or_default();
            (vs.artwork_priority, vs.low_gpu_mode, vs.cover_quality)
        };
        let res = self.artwork.resolve_or_cached(
            &self.db,
            &self.logger,
            track_key,
            title,
            artist,
            album,
            spotify_uri,
            fallback_cover_url,
            &priority,
        );

        let mut dec = self.video_decoder.lock().unwrap_or_else(|e| e.into_inner());
        if low_gpu {
            dec.stop();
        } else if let Some(ref vid_url) = res.active_video_url {
            dec.start(vid_url, &cover_quality, &self.logger);
        } else {
            dec.stop();
        }
        res
    }

    pub fn poll_animated_cover_frame(&self) -> Option<Vec<u8>> {
        self.anim_feed.poll()
    }

    pub fn set_animated_cover_paused(&self, paused: bool) {
        if paused {
            let mut dec = self.video_decoder.lock().unwrap_or_else(|e| e.into_inner());
            dec.pause();
        } else {
            let (low_gpu, cover_quality) = {
                let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
                let vs = db.load_visual_settings().unwrap_or_default();
                (vs.low_gpu_mode, vs.cover_quality)
            };
            if !low_gpu {
                let mut dec = self.video_decoder.lock().unwrap_or_else(|e| e.into_inner());
                dec.resume(&cover_quality, &self.logger);
            }
        }
    }

    pub fn load_visual_settings(&self) -> Result<MediaVisualSettingsDto> {
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        db.load_visual_settings()
    }

    pub fn save_visual_settings(&self, s: &MediaVisualSettingsDto) -> Result<()> {
        let prev = {
            let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
            let prev = db.load_visual_settings().unwrap_or_default();
            db.save_visual_settings(s)?;
            prev
        };
        let mut dec = self.video_decoder.lock().unwrap_or_else(|e| e.into_inner());
        if s.low_gpu_mode {
            dec.stop();
        } else if prev.cover_quality != s.cover_quality {
            if let Some(url) = dec.active_url() {
                dec.start(&url, &s.cover_quality, &self.logger);
            }
        }
        Ok(())
    }

    pub fn check_api_health(&self) -> Vec<ApiHealthItem> {
        let hifi_urls: Vec<String> = {
            let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
            db.list_hifi_instances()
                .unwrap_or_default()
                .into_iter()
                .map(|i| i.url)
                .collect()
        };
        let items = check_all_apis(&hifi_urls);
        self.logger.log(
            "INFO",
            "health",
            format!("Checked {} API endpoints", items.len()),
        );
        items
    }

    pub fn get_debug_logs(&self) -> Vec<DebugLogEntry> {
        self.logger.snapshot()
    }

    pub fn clear_debug_logs(&self) {
        self.logger.clear();
    }

    // --- Milestone 4: Desktop Integrations, Scrobbling, File Opening ---
    pub fn load_desktop_settings(&self) -> Result<DesktopSettingsDto> {
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        db.load_desktop_settings()
    }

    pub fn save_desktop_settings(&self, s: &DesktopSettingsDto) -> Result<()> {
        #[cfg(target_os = "windows")]
        {
            self.win_shell.set_auto_pause_on_lock(s.auto_pause_on_lock);
            if let Ok(exe) = std::env::current_exe() {
                let _ = windows_native::set_start_with_windows(
                    &exe.to_string_lossy(),
                    s.start_with_windows,
                );
            }
        }
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        db.save_desktop_settings(s)
    }

    pub fn notify_playback_status(&self, show_toast: bool) {
        let st = self.engine.get_state();
        let Some(ref tr) = st.current_track else {
            return;
        };
        #[cfg(target_os = "windows")]
        self.win_shell.update_now_playing_ui(
            &tr.title,
            &tr.artist,
            &tr.album,
            st.is_playing,
            st.position_secs,
            st.duration_secs,
            show_toast,
        );

        let cfg = self.load_desktop_settings().unwrap_or_default();
        self.social.update_now_playing(
            &cfg,
            &self.logger,
            &tr.title,
            &tr.artist,
            &tr.album,
            st.duration_secs,
            st.is_playing,
        );
    }

    pub fn scrobble_current(&self) {
        let st = self.engine.get_state();
        let Some(ref tr) = st.current_track else {
            return;
        };
        let cfg = self.load_desktop_settings().unwrap_or_default();
        self.social
            .scrobble_track(&cfg, &self.logger, &tr.title, &tr.artist, &tr.album);
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        let _ = db.increment_play_count(tr.id);
    }

    pub fn rate_track(&self, track_id: i64, rating: i32) -> Result<()> {
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        db.rate_track(track_id, rating)
    }

    pub fn open_local_files(&self, paths: &[String], enqueue_only: bool) -> Result<usize> {
        let mut tracks = Vec::new();
        {
            let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
            for p in paths {
                let path = Path::new(p);
                let Some(ext) = path.extension().and_then(|e| e.to_str()) else {
                    continue;
                };
                if let Ok(mut dto) = scanner::extract_track_metadata(path, ext) {
                    if let Ok(id) = db.upsert_track(&dto, 0) {
                        dto.id = id;
                    }
                    tracks.push(QueuedTrack::from(&dto));
                }
            }
        }
        let count = tracks.len();
        if count == 0 {
            return Ok(0);
        }
        if enqueue_only {
            for t in tracks {
                self.engine.send(HostCommand::EnqueueEnd(t));
            }
        } else {
            let first = tracks[0].clone();
            self.engine.send(HostCommand::PlayTrack {
                track: first,
                queue: Some(tracks),
                queue_index: Some(0),
            });
        }
        Ok(count)
    }

    pub fn register_windows_associations(&self) -> std::result::Result<(), String> {
        #[cfg(target_os = "windows")]
        {
            let exe = std::env::current_exe().map_err(|e| e.to_string())?;
            windows_native::register_file_associations(&exe.to_string_lossy())
        }
        #[cfg(not(target_os = "windows"))]
        Ok(())
    }

    pub fn poll_native_events(&self) -> Vec<serde_json::Value> {
        #[cfg(target_os = "windows")]
        {
            self.win_shell
                .poll_events()
                .into_iter()
                .filter_map(|e| serde_json::to_value(e).ok())
                .collect()
        }
        #[cfg(not(target_os = "windows"))]
        Vec::new()
    }

    pub fn set_mini_player(&self, mini: bool) {
        #[cfg(target_os = "windows")]
        self.win_shell.set_mini_player_mode(mini);
    }

    pub fn hide_to_tray(&self) {
        #[cfg(target_os = "windows")]
        self.win_shell.hide_to_tray();
    }

    pub fn show_main_window(&self) {
        #[cfg(target_os = "windows")]
        self.win_shell.show_main_window();
    }
}

#[cfg(test)]
mod integration_tests {
    use super::*;
    use std::io::Write;

    fn write_test_wav(path: &Path) {
        let sr: u32 = 44100;
        let ch: u16 = 2;
        let samples: u32 = 4410; // 0.1s
        let data_bytes = samples * ch as u32 * 2;
        let mut f = std::fs::File::create(path).unwrap();
        f.write_all(b"RIFF").unwrap();
        f.write_all(&(36 + data_bytes).to_le_bytes()).unwrap();
        f.write_all(b"WAVEfmt ").unwrap();
        f.write_all(&16u32.to_le_bytes()).unwrap();
        f.write_all(&1u16.to_le_bytes()).unwrap();
        f.write_all(&ch.to_le_bytes()).unwrap();
        f.write_all(&sr.to_le_bytes()).unwrap();
        f.write_all(&(sr * ch as u32 * 2).to_le_bytes()).unwrap();
        f.write_all(&(ch * 2).to_le_bytes()).unwrap();
        f.write_all(&16u16.to_le_bytes()).unwrap();
        f.write_all(b"data").unwrap();
        f.write_all(&data_bytes.to_le_bytes()).unwrap();
        let silence = vec![0u8; data_bytes as usize];
        f.write_all(&silence).unwrap();
    }

    #[test]
    fn e2e_core_scan_decode_and_telemetry_smoke() {
        let base = std::env::temp_dir().join("obplayer_e2e_smoke");
        let _ = std::fs::remove_dir_all(&base);
        let music_dir = base.join("music");
        std::fs::create_dir_all(&music_dir).unwrap();
        let wav_path = music_dir.join("tone.wav");
        write_test_wav(&wav_path);

        // Verify AudioDecoder decodes generated WAV
        let mut dec = audio::decoder::AudioDecoder::open(&wav_path).unwrap();
        assert_eq!(dec.sample_rate, 44100);
        let mut buf = Vec::new();
        assert!(dec.next_packet(&mut buf).unwrap());
        assert!(!buf.is_empty());

        // Verify ObPlayerCore scan, query, telemetry, and session save
        let core = ObPlayerCore::init(Some(base.join("data"))).unwrap();
        let rep = core.scan_folder(&music_dir.to_string_lossy()).unwrap();
        assert_eq!(rep.updated_tracks, 1);
        let tracks = core.query_tracks("tone", 10, 0).unwrap();
        assert_eq!(tracks.len(), 1);
        assert_eq!(tracks[0].format, "WAV");

        let mut tel = [0.0_f32; TELEMETRY_LEN];
        core.poll_telemetry(&mut tel);
        core.save_session_now().unwrap();
        drop(core);

        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn poll_frame_lock_free_and_pause_resume_target() {
        let base = std::env::temp_dir().join("obplayer_perf_test_1");
        let _ = std::fs::remove_dir_all(&base);
        let core = ObPlayerCore::init(Some(base.join("data"))).unwrap();

        // Holding video_decoder lock must NOT block poll_animated_cover_frame.
        {
            let _guard = core.video_decoder.lock().unwrap();
            let t0 = std::time::Instant::now();
            assert!(core.poll_animated_cover_frame().is_none());
            assert!(
                t0.elapsed() < std::time::Duration::from_millis(50),
                "poll_animated_cover_frame blocked on video_decoder lock"
            );
        }

        // pause() remembers active URL so resume() can pick it back up.
        // Use a local nonexistent path so ffmpeg fails fast with no network wait.
        {
            let fake_local = base.join("data").join("fake.mp4")
                .to_string_lossy().to_string();
            let mut dec = core.video_decoder.lock().unwrap();
            dec.start(&fake_local, "medium", &core.logger);
            assert_eq!(dec.active_url().as_deref(), Some(fake_local.as_str()));
            // pause() must snapshot active_url into paused_target, then stop worker
            dec.pause();
            assert!(dec.active_url().is_none());
            // resume() must restart with the saved URL (and new quality)
            dec.resume("high", &core.logger);
            assert_eq!(dec.active_url().as_deref(), Some(fake_local.as_str()));
            dec.stop();
        }

        drop(core);
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn state_summary_omits_queue_and_tracks_queue_version() {
        let base = std::env::temp_dir().join("obplayer_perf_test_2");
        let _ = std::fs::remove_dir_all(&base);
        let core = ObPlayerCore::init(Some(base.join("data"))).unwrap();

        let v0 = core.get_state_summary().queue_version;
        let tracks = vec![audio::QueuedTrack {
            id: 1,
            path: "a.flac".into(),
            title: "Song A".into(),
            artist: "Artist".into(),
            album: "Album".into(),
            album_artist: "Artist".into(),
            track_number: Some(1),
            disc_number: Some(1),
            duration_secs: 180.0,
            replay_gain: audio::ReplayGainInfo {
                track_gain_db: None,
                album_gain_db: None,
                track_peak: None,
                album_peak: None,
            },
            source: "local".into(),
            isrc: None,
            spotify_uri: None,
            yt_video_id: None,
            is_podcast: false,
        }];
        core.send_command(HostCommand::SetQueue {
            queue: tracks,
            queue_index: Some(0),
        });
        // Give audio host thread a brief moment to apply command.
        std::thread::sleep(std::time::Duration::from_millis(40));
        let full = core.get_state();
        let summary = core.get_state_summary();
        assert_eq!(full.queue.len(), 1);
        assert!(summary.queue.is_empty());
        assert_eq!(full.queue_version, summary.queue_version);
        assert!(summary.queue_version > v0);

        drop(core);
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn scan_folder_does_not_hold_lock_across_files() {
        // Verify scanner::scan_folder uses per-file locking (not one lock for the whole scan).
        // We call it directly (no ObPlayerCore audio engine) to avoid CPAL/audio thread
        // interactions. The key invariant: query_tracks can acquire the db lock between files.
        use std::sync::{Arc, Mutex};
        use crate::db::LibraryDb;

        let base = std::env::temp_dir().join("obplayer_scan_lock_test");
        let _ = std::fs::remove_dir_all(&base);
        let data_dir = base.join("data");
        let music_dir = base.join("music");
        std::fs::create_dir_all(&music_dir).unwrap();
        std::fs::create_dir_all(&data_dir).unwrap();

        for i in 0..20 {
            write_test_wav(&music_dir.join(format!("track_{i:02}.wav")));
        }

        let db = Arc::new(Mutex::new(
            LibraryDb::open(&data_dir.join("library.db")).unwrap(),
        ));

        // Run scanner in background thread
        let db_bg = Arc::clone(&db);
        let music_dir_clone = music_dir.clone();
        let scanner_join = std::thread::spawn(move || {
            crate::scanner::scan_folder(&db_bg, &music_dir_clone).unwrap()
        });

        // Meanwhile, query_tracks must not block for more than 50ms at a time
        let mut max_wait = std::time::Duration::ZERO;
        for _ in 0..30 {
            let t0 = std::time::Instant::now();
            {
                let guard = db.lock().unwrap();
                let _ = guard.query_tracks("", 50, 0);
            }
            let elapsed = t0.elapsed();
            if elapsed > max_wait {
                max_wait = elapsed;
            }
            std::thread::sleep(std::time::Duration::from_millis(5));
        }

        let rep = scanner_join.join().unwrap();
        assert_eq!(rep.updated_tracks, 20, "scanner should have found 20 tracks");
        assert!(
            max_wait < std::time::Duration::from_millis(100),
            "db lock was held too long during scan: {max_wait:?}"
        );

        let _ = std::fs::remove_dir_all(&base);
    }
}
