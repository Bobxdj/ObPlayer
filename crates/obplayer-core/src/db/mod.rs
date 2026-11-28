use crate::audio::{EqConfig, OutputMode, QueuedTrack, ReplayGainInfo, ReplayGainMode};
use crate::error::Result;
use rusqlite::{params, Connection, OptionalExtension};
use serde::{Deserialize, Serialize};
use std::path::Path;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum StreamQuality {
    #[default]
    HiResFlac,
    High,
    DataSaver,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TrackDto {
    pub id: i64,
    pub path: String,
    pub title: String,
    pub artist: String,
    pub album: String,
    pub album_artist: String,
    pub genre: String,
    pub year: Option<i32>,
    pub track_number: Option<u32>,
    pub disc_number: Option<u32>,
    pub duration_secs: f64,
    pub sample_rate: Option<u32>,
    pub bit_depth: Option<u32>,
    pub bitrate_kbps: Option<u32>,
    pub format: String,
    pub replay_gain: ReplayGainInfo,
    pub play_count: i64,
    pub rating: i32,
    #[serde(default = "default_source")]
    pub source: String,
    #[serde(default)]
    pub source_id: Option<String>,
    #[serde(default)]
    pub isrc: Option<String>,
    #[serde(default)]
    pub spotify_uri: Option<String>,
    #[serde(default)]
    pub yt_video_id: Option<String>,
    #[serde(default)]
    pub cover_url: Option<String>,
    #[serde(default)]
    pub bpm: Option<f32>,
    #[serde(default)]
    pub is_podcast: bool,
    #[serde(default)]
    pub resume_secs: f64,
    #[serde(default)]
    pub cached_locally: bool,
}

fn default_source() -> String {
    "local".to_string()
}

impl From<&TrackDto> for QueuedTrack {
    fn from(t: &TrackDto) -> Self {
        Self {
            id: t.id,
            path: t.path.clone(),
            title: t.title.clone(),
            artist: t.artist.clone(),
            album: t.album.clone(),
            album_artist: t.album_artist.clone(),
            track_number: t.track_number,
            disc_number: t.disc_number,
            duration_secs: t.duration_secs,
            replay_gain: t.replay_gain.clone(),
            source: t.source.clone(),
            isrc: t.isrc.clone(),
            spotify_uri: t.spotify_uri.clone(),
            yt_video_id: t.yt_video_id.clone(),
            is_podcast: t.is_podcast,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LibraryFolderDto {
    pub id: i64,
    pub path: String,
    pub last_scanned_at: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct SessionSnapshot {
    pub queue: Vec<QueuedTrack>,
    pub queue_index: Option<usize>,
    pub position_secs: f64,
    pub volume: f32,
    pub output_mode: OutputMode,
    pub selected_device: Option<String>,
    pub replay_gain_mode: ReplayGainMode,
    pub replay_gain_preamp_db: f32,
    pub crossfade_secs: f32,
    pub smart_crossfade: bool,
    pub eq: EqConfig,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HifiInstanceDto {
    pub id: i64,
    pub url: String,
    pub priority: i32,
    pub enabled: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AudioMatchOverrideDto {
    pub track_key: String,
    pub provider: String, // "hifi" | "ytmusic"
    pub stream_id: String,
    pub matched_title: String,
    pub matched_artist: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SmartPlaylistRule {
    pub field: String, // "genre" | "bpm" | "year" | "rating" | "play_count" | "bitrate" | "format" | "source"
    pub op: String,    // "equals" | "contains" | "gt" | "lt"
    pub value: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SmartPlaylistDto {
    pub id: i64,
    pub name: String,
    pub match_all: bool, // true = ALL, false = ANY
    pub rules: Vec<SmartPlaylistRule>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PlaylistDto {
    pub id: i64,
    pub name: String,
    pub source: String,
    pub external_id: Option<String>,
    pub track_count: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct OnlineSettingsDto {
    pub stream_quality: StreamQuality,
    pub cache_max_gb: f64,
    pub offline_mode: bool,
    pub sponsorblock_enabled: bool,
}

impl Default for OnlineSettingsDto {
    fn default() -> Self {
        Self {
            stream_quality: StreamQuality::HiResFlac,
            cache_max_gb: 5.0,
            offline_mode: false,
            sponsorblock_enabled: true,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MediaVisualSettingsDto {
    pub artwork_priority: String, // "spotify_canvas_first" | "apple_music_first"
    pub lyrics_offset_ms: i32,
    pub low_gpu_mode: bool,
    pub auto_pause_gpu_on_minimize: bool,
    #[serde(default = "default_lyrics_align")]
    pub lyrics_alignment: String, // "right" | "left" | "center"
    #[serde(default = "default_theater_viz")]
    pub theater_visualizer: String, // "off" | "milkdrop" | "spectrum"
    #[serde(default = "default_cover_quality")]
    pub cover_quality: String, // "low" | "medium" | "high"
}

fn default_lyrics_align() -> String {
    "right".to_string()
}

fn default_theater_viz() -> String {
    "off".to_string()
}

fn default_cover_quality() -> String {
    "medium".to_string()
}

impl Default for MediaVisualSettingsDto {
    fn default() -> Self {
        Self {
            artwork_priority: "spotify_canvas_first".to_string(),
            lyrics_offset_ms: 0,
            low_gpu_mode: false,
            auto_pause_gpu_on_minimize: true,
            lyrics_alignment: default_lyrics_align(),
            theater_visualizer: default_theater_viz(),
            cover_quality: default_cover_quality(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DesktopSettingsDto {
    pub minimize_to_tray: bool,
    pub auto_pause_on_lock: bool,
    pub track_change_toast: bool,
    pub start_with_windows: bool,
    pub global_hotkeys_enabled: bool,
    pub discord_rpc_enabled: bool,
    pub discord_app_id: String,
    pub listenbrainz_enabled: bool,
    pub listenbrainz_token: String,
    pub lastfm_enabled: bool,
    pub lastfm_api_key: String,
    pub lastfm_api_secret: String,
    pub lastfm_session_key: String,
}

impl Default for DesktopSettingsDto {
    fn default() -> Self {
        Self {
            minimize_to_tray: true,
            auto_pause_on_lock: true,
            track_change_toast: true,
            start_with_windows: false,
            global_hotkeys_enabled: true,
            discord_rpc_enabled: false,
            discord_app_id: "1300000000000000000".to_string(),
            listenbrainz_enabled: false,
            listenbrainz_token: String::new(),
            lastfm_enabled: false,
            lastfm_api_key: String::new(),
            lastfm_api_secret: String::new(),
            lastfm_session_key: String::new(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CachedArtworkDto {
    pub apple_animated_url: Option<String>,
    pub spotify_canvas_url: Option<String>,
    pub static_cover_url: Option<String>,
}

pub struct LibraryDb {
    conn: Connection,
}

impl LibraryDb {
    pub fn open(db_path: &Path) -> Result<Self> {
        if let Some(parent) = db_path.parent() {
            std::fs::create_dir_all(parent)?;
        }
        let conn = Connection::open(db_path)?;
        conn.execute_batch(
            "
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL;
            PRAGMA temp_store = MEMORY;

            CREATE TABLE IF NOT EXISTS library_folders (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                path TEXT NOT NULL UNIQUE,
                last_scanned_at TEXT
            );

            CREATE TABLE IF NOT EXISTS tracks (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                path TEXT NOT NULL UNIQUE,
                title TEXT NOT NULL,
                artist TEXT NOT NULL,
                album TEXT NOT NULL,
                album_artist TEXT NOT NULL,
                genre TEXT NOT NULL,
                year INTEGER,
                track_number INTEGER,
                disc_number INTEGER,
                duration_secs REAL NOT NULL DEFAULT 0,
                sample_rate INTEGER,
                bit_depth INTEGER,
                bitrate_kbps INTEGER,
                format TEXT NOT NULL,
                rg_track_gain REAL,
                rg_album_gain REAL,
                rg_track_peak REAL,
                rg_album_peak REAL,
                file_mtime INTEGER NOT NULL DEFAULT 0,
                play_count INTEGER NOT NULL DEFAULT 0,
                rating INTEGER NOT NULL DEFAULT 0,
                added_at TEXT NOT NULL DEFAULT (datetime('now')),
                source TEXT NOT NULL DEFAULT 'local',
                source_id TEXT,
                isrc TEXT,
                spotify_uri TEXT,
                yt_video_id TEXT,
                cover_url TEXT,
                bpm REAL,
                is_podcast INTEGER NOT NULL DEFAULT 0,
                resume_secs REAL NOT NULL DEFAULT 0
            );

            CREATE INDEX IF NOT EXISTS idx_tracks_title ON tracks(title);
            CREATE INDEX IF NOT EXISTS idx_tracks_artist ON tracks(artist);
            CREATE INDEX IF NOT EXISTS idx_tracks_album ON tracks(album);
            CREATE INDEX IF NOT EXISTS idx_tracks_genre ON tracks(genre);
            CREATE INDEX IF NOT EXISTS idx_tracks_source ON tracks(source);
            CREATE INDEX IF NOT EXISTS idx_tracks_isrc ON tracks(isrc);

            CREATE TABLE IF NOT EXISTS playlists (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                name TEXT NOT NULL,
                source TEXT NOT NULL DEFAULT 'local',
                external_id TEXT UNIQUE
            );

            CREATE TABLE IF NOT EXISTS playlist_tracks (
                playlist_id INTEGER NOT NULL,
                track_id INTEGER NOT NULL,
                position INTEGER NOT NULL,
                PRIMARY KEY (playlist_id, track_id),
                FOREIGN KEY (playlist_id) REFERENCES playlists(id) ON DELETE CASCADE,
                FOREIGN KEY (track_id) REFERENCES tracks(id) ON DELETE CASCADE
            );

            CREATE TABLE IF NOT EXISTS smart_playlists (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                name TEXT NOT NULL UNIQUE,
                match_all INTEGER NOT NULL DEFAULT 1,
                rules_json TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS hifi_instances (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                url TEXT NOT NULL UNIQUE,
                priority INTEGER NOT NULL DEFAULT 0,
                enabled INTEGER NOT NULL DEFAULT 1
            );

            CREATE TABLE IF NOT EXISTS audio_cache (
                cache_key TEXT PRIMARY KEY,
                local_path TEXT NOT NULL,
                size_bytes INTEGER NOT NULL,
                format TEXT NOT NULL,
                last_accessed INTEGER NOT NULL
            );

            CREATE TABLE IF NOT EXISTS audio_match_overrides (
                track_key TEXT PRIMARY KEY,
                provider TEXT NOT NULL,
                stream_id TEXT NOT NULL,
                matched_title TEXT NOT NULL,
                matched_artist TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS oauth_tokens (
                provider TEXT PRIMARY KEY,
                access_token TEXT NOT NULL,
                refresh_token TEXT,
                expires_at INTEGER NOT NULL DEFAULT 0
            );

            CREATE TABLE IF NOT EXISTS app_settings (
                key TEXT PRIMARY KEY,
                value_json TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS eq_presets (
                device_name TEXT PRIMARY KEY,
                config_json TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS session_state (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                snapshot_json TEXT NOT NULL,
                updated_at TEXT NOT NULL DEFAULT (datetime('now'))
            );

            CREATE TABLE IF NOT EXISTS lyrics_cache (
                track_key TEXT PRIMARY KEY,
                doc_json TEXT NOT NULL,
                fetched_at INTEGER NOT NULL
            );

            CREATE TABLE IF NOT EXISTS artwork_cache (
                track_key TEXT PRIMARY KEY,
                apple_animated_url TEXT,
                spotify_canvas_url TEXT,
                static_cover_url TEXT,
                fetched_at INTEGER NOT NULL
            );

            CREATE TABLE IF NOT EXISTS api_token_cache (
                provider TEXT PRIMARY KEY,
                token TEXT NOT NULL,
                expires_at INTEGER NOT NULL
            );
            ",
        )?;

        // Seed default HiFi instances if empty
        let count: i64 = conn.query_row("SELECT COUNT(*) FROM hifi_instances", [], |r| r.get(0))?;
        if count == 0 {
            conn.execute(
                "INSERT INTO hifi_instances (url, priority, enabled) VALUES (?1, 0, 1)",
                params!["https://api.monochrome.tf"],
            )?;
            conn.execute(
                "INSERT INTO hifi_instances (url, priority, enabled) VALUES (?1, 1, 1)",
                params!["https://hifi.monochrome.tf"],
            )?;
        }

        Ok(Self { conn })
    }

    pub fn add_folder(&self, path: &str) -> Result<()> {
        self.conn.execute(
            "INSERT OR IGNORE INTO library_folders (path) VALUES (?1)",
            params![path],
        )?;
        Ok(())
    }

    pub fn remove_folder(&self, path: &str) -> Result<()> {
        self.conn
            .execute("DELETE FROM library_folders WHERE path = ?1", params![path])?;
        Ok(())
    }

    pub fn list_folders(&self) -> Result<Vec<LibraryFolderDto>> {
        let mut stmt = self
            .conn
            .prepare("SELECT id, path, last_scanned_at FROM library_folders ORDER BY id ASC")?;
        let rows = stmt
            .query_map([], |row| {
                Ok(LibraryFolderDto {
                    id: row.get(0)?,
                    path: row.get(1)?,
                    last_scanned_at: row.get(2)?,
                })
            })?
            .collect::<std::result::Result<Vec<_>, _>>()?;
        Ok(rows)
    }

    pub fn mark_folder_scanned(&self, path: &str) -> Result<()> {
        self.conn.execute(
            "UPDATE library_folders SET last_scanned_at = datetime('now') WHERE path = ?1",
            params![path],
        )?;
        Ok(())
    }

    pub fn get_file_mtime(&self, path: &str) -> Result<Option<i64>> {
        let res = self
            .conn
            .query_row(
                "SELECT file_mtime FROM tracks WHERE path = ?1",
                params![path],
                |r| r.get(0),
            )
            .optional()?;
        Ok(res)
    }

    pub fn upsert_track(&self, t: &TrackDto, mtime: i64) -> Result<i64> {
        self.conn.execute(
            "
            INSERT INTO tracks (
                path, title, artist, album, album_artist, genre, year,
                track_number, disc_number, duration_secs, sample_rate, bit_depth,
                bitrate_kbps, format, rg_track_gain, rg_album_gain, rg_track_peak,
                rg_album_peak, file_mtime, source, source_id, isrc, spotify_uri,
                yt_video_id, cover_url, bpm, is_podcast, resume_secs
            ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20, ?21, ?22, ?23, ?24, ?25, ?26, ?27, ?28)
            ON CONFLICT(path) DO UPDATE SET
                title = excluded.title,
                artist = excluded.artist,
                album = excluded.album,
                album_artist = excluded.album_artist,
                genre = excluded.genre,
                year = excluded.year,
                track_number = excluded.track_number,
                disc_number = excluded.disc_number,
                duration_secs = excluded.duration_secs,
                sample_rate = excluded.sample_rate,
                bit_depth = excluded.bit_depth,
                bitrate_kbps = excluded.bitrate_kbps,
                format = excluded.format,
                rg_track_gain = excluded.rg_track_gain,
                rg_album_gain = excluded.rg_album_gain,
                rg_track_peak = excluded.rg_track_peak,
                rg_album_peak = excluded.rg_album_peak,
                file_mtime = excluded.file_mtime,
                source = excluded.source,
                source_id = COALESCE(excluded.source_id, tracks.source_id),
                isrc = COALESCE(excluded.isrc, tracks.isrc),
                spotify_uri = COALESCE(excluded.spotify_uri, tracks.spotify_uri),
                yt_video_id = COALESCE(excluded.yt_video_id, tracks.yt_video_id),
                cover_url = COALESCE(excluded.cover_url, tracks.cover_url),
                bpm = COALESCE(excluded.bpm, tracks.bpm),
                is_podcast = excluded.is_podcast
            ",
            params![
                t.path,
                t.title,
                t.artist,
                t.album,
                t.album_artist,
                t.genre,
                t.year,
                t.track_number,
                t.disc_number,
                t.duration_secs,
                t.sample_rate,
                t.bit_depth,
                t.bitrate_kbps,
                t.format,
                t.replay_gain.track_gain_db,
                t.replay_gain.album_gain_db,
                t.replay_gain.track_peak,
                t.replay_gain.album_peak,
                mtime,
                t.source,
                t.source_id,
                t.isrc,
                t.spotify_uri,
                t.yt_video_id,
                t.cover_url,
                t.bpm,
                if t.is_podcast { 1 } else { 0 },
                t.resume_secs,
            ],
        )?;
        let id: i64 = self.conn.query_row(
            "SELECT id FROM tracks WHERE path = ?1",
            params![t.path],
            |r| r.get(0),
        )?;
        Ok(id)
    }

    pub fn query_tracks(&self, search: &str, limit: i64, offset: i64) -> Result<Vec<TrackDto>> {
        let trimmed = search.trim();
        let base_select = "
            SELECT t.id, t.path, t.title, t.artist, t.album, t.album_artist, t.genre, t.year,
                   t.track_number, t.disc_number, t.duration_secs, t.sample_rate, t.bit_depth,
                   t.bitrate_kbps, t.format, t.rg_track_gain, t.rg_album_gain, t.rg_track_peak,
                   t.rg_album_peak, t.play_count, t.rating, t.source, t.source_id, t.isrc,
                   t.spotify_uri, t.yt_video_id, t.cover_url, t.bpm, t.is_podcast, t.resume_secs,
                   EXISTS(SELECT 1 FROM audio_cache c WHERE c.cache_key = t.path OR c.cache_key = COALESCE(t.isrc, '') OR c.cache_key = COALESCE(t.yt_video_id, ''))
            FROM tracks t
        ";
        let sql = if trimmed.is_empty() {
            format!(
                "{base_select}
                 ORDER BY t.artist COLLATE NOCASE ASC, t.album COLLATE NOCASE ASC,
                          COALESCE(t.disc_number, 1) ASC, COALESCE(t.track_number, 0) ASC, t.title COLLATE NOCASE ASC
                 LIMIT ?1 OFFSET ?2"
            )
        } else {
            format!(
                "{base_select}
                 WHERE t.title LIKE ?1 OR t.artist LIKE ?1 OR t.album LIKE ?1 OR t.genre LIKE ?1
                 ORDER BY t.artist COLLATE NOCASE ASC, t.album COLLATE NOCASE ASC,
                          COALESCE(t.disc_number, 1) ASC, COALESCE(t.track_number, 0) ASC, t.title COLLATE NOCASE ASC
                 LIMIT ?2 OFFSET ?3"
            )
        };

        let mut stmt = self.conn.prepare(&sql)?;
        let mapper = |row: &rusqlite::Row<'_>| -> rusqlite::Result<TrackDto> {
            Ok(TrackDto {
                id: row.get(0)?,
                path: row.get(1)?,
                title: row.get(2)?,
                artist: row.get(3)?,
                album: row.get(4)?,
                album_artist: row.get(5)?,
                genre: row.get(6)?,
                year: row.get(7)?,
                track_number: row.get(8)?,
                disc_number: row.get(9)?,
                duration_secs: row.get(10)?,
                sample_rate: row.get(11)?,
                bit_depth: row.get(12)?,
                bitrate_kbps: row.get(13)?,
                format: row.get(14)?,
                replay_gain: ReplayGainInfo {
                    track_gain_db: row.get(15)?,
                    album_gain_db: row.get(16)?,
                    track_peak: row.get(17)?,
                    album_peak: row.get(18)?,
                },
                play_count: row.get(19)?,
                rating: row.get(20)?,
                source: row.get(21)?,
                source_id: row.get(22)?,
                isrc: row.get(23)?,
                spotify_uri: row.get(24)?,
                yt_video_id: row.get(25)?,
                cover_url: row.get(26)?,
                bpm: row.get(27)?,
                is_podcast: row.get::<_, i32>(28)? != 0,
                resume_secs: row.get(29)?,
                cached_locally: row.get::<_, i32>(30)? != 0,
            })
        };

        let rows = if trimmed.is_empty() {
            stmt.query_map(params![limit, offset], mapper)?
                .collect::<std::result::Result<Vec<_>, _>>()?
        } else {
            let pattern = format!("%{trimmed}%");
            stmt.query_map(params![pattern, limit, offset], mapper)?
                .collect::<std::result::Result<Vec<_>, _>>()?
        };
        Ok(rows)
    }

    pub fn find_local_match(&self, isrc: Option<&str>, title: &str, artist: &str) -> Result<Option<String>> {
        if let Some(code) = isrc.filter(|s| !s.is_empty()) {
            let found: Option<String> = self
                .conn
                .query_row(
                    "SELECT path FROM tracks WHERE source = 'local' AND isrc = ?1 LIMIT 1",
                    params![code],
                    |r| r.get(0),
                )
                .optional()?;
            if found.is_some() {
                return Ok(found);
            }
        }
        let found: Option<String> = self
            .conn
            .query_row(
                "SELECT path FROM tracks WHERE source = 'local' AND LOWER(title) = LOWER(?1) AND LOWER(artist) = LOWER(?2) LIMIT 1",
                params![title.trim(), artist.trim()],
                |r| r.get(0),
            )
            .optional()?;
        Ok(found)
    }

    pub fn track_count(&self) -> Result<i64> {
        let count: i64 = self
            .conn
            .query_row("SELECT COUNT(*) FROM tracks", [], |r| r.get(0))?;
        Ok(count)
    }

    pub fn update_podcast_resume(&self, track_id: i64, secs: f64) -> Result<()> {
        self.conn.execute(
            "UPDATE tracks SET resume_secs = ?1 WHERE id = ?2",
            params![secs, track_id],
        )?;
        Ok(())
    }

    pub fn set_track_podcast(&self, track_id: i64, is_podcast: bool) -> Result<()> {
        self.conn.execute(
            "UPDATE tracks SET is_podcast = ?1 WHERE id = ?2",
            params![if is_podcast { 1 } else { 0 }, track_id],
        )?;
        Ok(())
    }

    pub fn update_track_path(&self, old_path: &str, new_path: &str) -> Result<()> {
        self.conn.execute(
            "UPDATE tracks SET path = ?1 WHERE path = ?2",
            params![new_path, old_path],
        )?;
        Ok(())
    }

    // --- HiFi API Instances ---
    pub fn list_hifi_instances(&self) -> Result<Vec<HifiInstanceDto>> {
        let mut stmt = self
            .conn
            .prepare("SELECT id, url, priority, enabled FROM hifi_instances ORDER BY priority ASC, id ASC")?;
        let rows = stmt
            .query_map([], |r| {
                Ok(HifiInstanceDto {
                    id: r.get(0)?,
                    url: r.get(1)?,
                    priority: r.get(2)?,
                    enabled: r.get::<_, i32>(3)? != 0,
                })
            })?
            .collect::<std::result::Result<Vec<_>, _>>()?;
        Ok(rows)
    }

    pub fn upsert_hifi_instance(&self, url: &str, priority: i32, enabled: bool) -> Result<()> {
        self.conn.execute(
            "INSERT INTO hifi_instances (url, priority, enabled) VALUES (?1, ?2, ?3)
             ON CONFLICT(url) DO UPDATE SET priority = excluded.priority, enabled = excluded.enabled",
            params![url.trim_end_matches('/'), priority, if enabled { 1 } else { 0 }],
        )?;
        Ok(())
    }

    pub fn remove_hifi_instance(&self, url: &str) -> Result<()> {
        self.conn
            .execute("DELETE FROM hifi_instances WHERE url = ?1", params![url])?;
        Ok(())
    }

    // --- Audio Match Overrides ---
    pub fn save_override(&self, ov: &AudioMatchOverrideDto) -> Result<()> {
        self.conn.execute(
            "INSERT INTO audio_match_overrides (track_key, provider, stream_id, matched_title, matched_artist)
             VALUES (?1, ?2, ?3, ?4, ?5)
             ON CONFLICT(track_key) DO UPDATE SET
                provider = excluded.provider,
                stream_id = excluded.stream_id,
                matched_title = excluded.matched_title,
                matched_artist = excluded.matched_artist",
            params![ov.track_key, ov.provider, ov.stream_id, ov.matched_title, ov.matched_artist],
        )?;
        Ok(())
    }

    pub fn get_override(&self, track_key: &str) -> Result<Option<AudioMatchOverrideDto>> {
        self.conn
            .query_row(
                "SELECT track_key, provider, stream_id, matched_title, matched_artist
                 FROM audio_match_overrides WHERE track_key = ?1",
                params![track_key],
                |r| {
                    Ok(AudioMatchOverrideDto {
                        track_key: r.get(0)?,
                        provider: r.get(1)?,
                        stream_id: r.get(2)?,
                        matched_title: r.get(3)?,
                        matched_artist: r.get(4)?,
                    })
                },
            )
            .optional()
            .map_err(Into::into)
    }

    // --- Audio Disk Cache ---
    pub fn get_cached_path(&self, cache_key: &str) -> Result<Option<String>> {
        let path: Option<String> = self
            .conn
            .query_row(
                "SELECT local_path FROM audio_cache WHERE cache_key = ?1",
                params![cache_key],
                |r| r.get(0),
            )
            .optional()?;
        if let Some(ref p) = path {
            if Path::new(p).is_file() {
                let now = chrono::Utc::now().timestamp();
                let _ = self.conn.execute(
                    "UPDATE audio_cache SET last_accessed = ?1 WHERE cache_key = ?2",
                    params![now, cache_key],
                );
                return Ok(path);
            } else {
                let _ = self
                    .conn
                    .execute("DELETE FROM audio_cache WHERE cache_key = ?1", params![cache_key]);
            }
        }
        Ok(None)
    }

    pub fn put_cache_entry(&self, cache_key: &str, local_path: &str, size_bytes: i64, format: &str, max_bytes: i64) -> Result<()> {
        let now = chrono::Utc::now().timestamp();
        self.conn.execute(
            "INSERT INTO audio_cache (cache_key, local_path, size_bytes, format, last_accessed)
             VALUES (?1, ?2, ?3, ?4, ?5)
             ON CONFLICT(cache_key) DO UPDATE SET
                local_path = excluded.local_path,
                size_bytes = excluded.size_bytes,
                format = excluded.format,
                last_accessed = excluded.last_accessed",
            params![cache_key, local_path, size_bytes, format, now],
        )?;
        self.evict_cache_if_needed(max_bytes)?;
        Ok(())
    }

    pub fn evict_cache_if_needed(&self, max_bytes: i64) -> Result<()> {
        let mut total: i64 = self
            .conn
            .query_row("SELECT COALESCE(SUM(size_bytes), 0) FROM audio_cache", [], |r| r.get(0))?;
        if total <= max_bytes {
            return Ok(());
        }
        let mut stmt = self
            .conn
            .prepare("SELECT cache_key, local_path, size_bytes FROM audio_cache ORDER BY last_accessed ASC")?;
        let entries = stmt
            .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?, r.get::<_, i64>(2)?)))?
            .collect::<std::result::Result<Vec<_>, _>>()?;

        for (key, path, sz) in entries {
            if total <= max_bytes {
                break;
            }
            let _ = std::fs::remove_file(&path);
            let _ = self
                .conn
                .execute("DELETE FROM audio_cache WHERE cache_key = ?1", params![key]);
            total -= sz;
        }
        Ok(())
    }

    pub fn total_cache_bytes(&self) -> Result<i64> {
        let total: i64 = self
            .conn
            .query_row("SELECT COALESCE(SUM(size_bytes), 0) FROM audio_cache", [], |r| r.get(0))?;
        Ok(total)
    }

    // --- Playlists & Smart Playlists ---
    pub fn upsert_playlist(&self, name: &str, source: &str, external_id: Option<&str>) -> Result<i64> {
        if let Some(ext) = external_id {
            self.conn.execute(
                "INSERT INTO playlists (name, source, external_id) VALUES (?1, ?2, ?3)
                 ON CONFLICT(external_id) DO UPDATE SET name = excluded.name",
                params![name, source, ext],
            )?;
            let id: i64 = self.conn.query_row(
                "SELECT id FROM playlists WHERE external_id = ?1",
                params![ext],
                |r| r.get(0),
            )?;
            return Ok(id);
        }
        self.conn.execute(
            "INSERT INTO playlists (name, source) VALUES (?1, ?2)",
            params![name, source],
        )?;
        Ok(self.conn.last_insert_rowid())
    }

    pub fn set_playlist_tracks(&self, playlist_id: i64, track_ids: &[i64]) -> Result<()> {
        self.conn.execute(
            "DELETE FROM playlist_tracks WHERE playlist_id = ?1",
            params![playlist_id],
        )?;
        for (idx, tid) in track_ids.iter().enumerate() {
            self.conn.execute(
                "INSERT OR IGNORE INTO playlist_tracks (playlist_id, track_id, position) VALUES (?1, ?2, ?3)",
                params![playlist_id, tid, idx as i64],
            )?;
        }
        Ok(())
    }

    pub fn list_playlists(&self) -> Result<Vec<PlaylistDto>> {
        let mut stmt = self.conn.prepare(
            "SELECT p.id, p.name, p.source, p.external_id, COUNT(pt.track_id)
             FROM playlists p
             LEFT JOIN playlist_tracks pt ON p.id = pt.playlist_id
             GROUP BY p.id ORDER BY p.id DESC",
        )?;
        let rows = stmt
            .query_map([], |r| {
                Ok(PlaylistDto {
                    id: r.get(0)?,
                    name: r.get(1)?,
                    source: r.get(2)?,
                    external_id: r.get(3)?,
                    track_count: r.get(4)?,
                })
            })?
            .collect::<std::result::Result<Vec<_>, _>>()?;
        Ok(rows)
    }

    pub fn get_playlist_tracks(&self, playlist_id: i64) -> Result<Vec<TrackDto>> {
        let mut stmt = self.conn.prepare(
            "SELECT t.id, t.path, t.title, t.artist, t.album, t.album_artist, t.genre, t.year,
                    t.track_number, t.disc_number, t.duration_secs, t.sample_rate, t.bit_depth,
                    t.bitrate_kbps, t.format, t.rg_track_gain, t.rg_album_gain, t.rg_track_peak,
                    t.rg_album_peak, t.play_count, t.rating, t.source, t.source_id, t.isrc,
                    t.spotify_uri, t.yt_video_id, t.cover_url, t.bpm, t.is_podcast, t.resume_secs,
                    0
             FROM playlist_tracks pt
             JOIN tracks t ON t.id = pt.track_id
             WHERE pt.playlist_id = ?1
             ORDER BY pt.position ASC",
        )?;
        let rows = stmt
            .query_map(params![playlist_id], |row| {
                Ok(TrackDto {
                    id: row.get(0)?,
                    path: row.get(1)?,
                    title: row.get(2)?,
                    artist: row.get(3)?,
                    album: row.get(4)?,
                    album_artist: row.get(5)?,
                    genre: row.get(6)?,
                    year: row.get(7)?,
                    track_number: row.get(8)?,
                    disc_number: row.get(9)?,
                    duration_secs: row.get(10)?,
                    sample_rate: row.get(11)?,
                    bit_depth: row.get(12)?,
                    bitrate_kbps: row.get(13)?,
                    format: row.get(14)?,
                    replay_gain: ReplayGainInfo {
                        track_gain_db: row.get(15)?,
                        album_gain_db: row.get(16)?,
                        track_peak: row.get(17)?,
                        album_peak: row.get(18)?,
                    },
                    play_count: row.get(19)?,
                    rating: row.get(20)?,
                    source: row.get(21)?,
                    source_id: row.get(22)?,
                    isrc: row.get(23)?,
                    spotify_uri: row.get(24)?,
                    yt_video_id: row.get(25)?,
                    cover_url: row.get(26)?,
                    bpm: row.get(27)?,
                    is_podcast: row.get::<_, i32>(28)? != 0,
                    resume_secs: row.get(29)?,
                    cached_locally: false,
                })
            })?
            .collect::<std::result::Result<Vec<_>, _>>()?;
        Ok(rows)
    }

    pub fn save_smart_playlist(&self, sp: &SmartPlaylistDto) -> Result<()> {
        let rules_json = serde_json::to_string(&sp.rules)?;
        self.conn.execute(
            "INSERT INTO smart_playlists (name, match_all, rules_json) VALUES (?1, ?2, ?3)
             ON CONFLICT(name) DO UPDATE SET match_all = excluded.match_all, rules_json = excluded.rules_json",
            params![sp.name, if sp.match_all { 1 } else { 0 }, rules_json],
        )?;
        Ok(())
    }

    pub fn list_smart_playlists(&self) -> Result<Vec<SmartPlaylistDto>> {
        let mut stmt = self
            .conn
            .prepare("SELECT id, name, match_all, rules_json FROM smart_playlists ORDER BY id ASC")?;
        let rows = stmt
            .query_map([], |r| {
                let rules_json: String = r.get(3)?;
                let rules: Vec<SmartPlaylistRule> =
                    serde_json::from_str(&rules_json).unwrap_or_default();
                Ok(SmartPlaylistDto {
                    id: r.get(0)?,
                    name: r.get(1)?,
                    match_all: r.get::<_, i32>(2)? != 0,
                    rules,
                })
            })?
            .collect::<std::result::Result<Vec<_>, _>>()?;
        Ok(rows)
    }

    pub fn evaluate_smart_playlist(&self, sp: &SmartPlaylistDto) -> Result<Vec<TrackDto>> {
        let all_tracks = self.query_tracks("", 10000, 0)?;
        if sp.rules.is_empty() {
            return Ok(all_tracks);
        }
        Ok(all_tracks
            .into_iter()
            .filter(|t| {
                let mut iter = sp.rules.iter().map(|r| eval_rule(t, r));
                if sp.match_all {
                    iter.all(|v| v)
                } else {
                    iter.any(|v| v)
                }
            })
            .collect())
    }

    // --- OAuth Tokens & App Settings ---
    pub fn save_oauth_token(&self, provider: &str, access: &str, refresh: Option<&str>, expires_at: i64) -> Result<()> {
        self.conn.execute(
            "INSERT INTO oauth_tokens (provider, access_token, refresh_token, expires_at)
             VALUES (?1, ?2, ?3, ?4)
             ON CONFLICT(provider) DO UPDATE SET
                access_token = excluded.access_token,
                refresh_token = COALESCE(excluded.refresh_token, oauth_tokens.refresh_token),
                expires_at = excluded.expires_at",
            params![provider, access, refresh, expires_at],
        )?;
        Ok(())
    }

    pub fn load_oauth_token(&self, provider: &str) -> Result<Option<(String, Option<String>, i64)>> {
        self.conn
            .query_row(
                "SELECT access_token, refresh_token, expires_at FROM oauth_tokens WHERE provider = ?1",
                params![provider],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()
            .map_err(Into::into)
    }

    pub fn save_online_settings(&self, s: &OnlineSettingsDto) -> Result<()> {
        let json = serde_json::to_string(s)?;
        self.conn.execute(
            "INSERT INTO app_settings (key, value_json) VALUES ('online_settings', ?1)
             ON CONFLICT(key) DO UPDATE SET value_json = excluded.value_json",
            params![json],
        )?;
        Ok(())
    }

    pub fn load_online_settings(&self) -> Result<OnlineSettingsDto> {
        let json: Option<String> = self
            .conn
            .query_row(
                "SELECT value_json FROM app_settings WHERE key = 'online_settings'",
                [],
                |r| r.get(0),
            )
            .optional()?;
        match json {
            Some(j) => Ok(serde_json::from_str(&j).unwrap_or_default()),
            None => Ok(OnlineSettingsDto::default()),
        }
    }

    pub fn save_eq_preset(&self, device_name: &str, cfg: &EqConfig) -> Result<()> {
        let json = serde_json::to_string(cfg)?;
        self.conn.execute(
            "INSERT INTO eq_presets (device_name, config_json) VALUES (?1, ?2)
             ON CONFLICT(device_name) DO UPDATE SET config_json = excluded.config_json",
            params![device_name, json],
        )?;
        Ok(())
    }

    pub fn load_eq_preset(&self, device_name: &str) -> Result<Option<EqConfig>> {
        let json: Option<String> = self
            .conn
            .query_row(
                "SELECT config_json FROM eq_presets WHERE device_name = ?1",
                params![device_name],
                |r| r.get(0),
            )
            .optional()?;
        match json {
            Some(j) => Ok(Some(serde_json::from_str(&j)?)),
            None => Ok(None),
        }
    }

    pub fn save_session(&self, snapshot: &SessionSnapshot) -> Result<()> {
        let json = serde_json::to_string(snapshot)?;
        self.conn.execute(
            "INSERT INTO session_state (id, snapshot_json, updated_at)
             VALUES (1, ?1, datetime('now'))
             ON CONFLICT(id) DO UPDATE SET
                snapshot_json = excluded.snapshot_json,
                updated_at = datetime('now')",
            params![json],
        )?;
        Ok(())
    }

    pub fn load_session(&self) -> Result<Option<SessionSnapshot>> {
        let json: Option<String> = self
            .conn
            .query_row(
                "SELECT snapshot_json FROM session_state WHERE id = 1",
                [],
                |r| r.get(0),
            )
            .optional()?;
        match json {
            Some(j) => Ok(Some(serde_json::from_str(&j)?)),
            None => Ok(None),
        }
    }

    // --- Milestone 3: Lyrics, Artwork, Token & Visual Settings ---
    pub fn get_cached_lyrics(&self, track_key: &str) -> Result<Option<String>> {
        self.conn
            .query_row(
                "SELECT doc_json FROM lyrics_cache WHERE track_key = ?1",
                params![track_key],
                |r| r.get(0),
            )
            .optional()
            .map_err(Into::into)
    }

    pub fn put_cached_lyrics(&self, track_key: &str, doc_json: &str) -> Result<()> {
        let now = chrono::Utc::now().timestamp();
        self.conn.execute(
            "INSERT INTO lyrics_cache (track_key, doc_json, fetched_at) VALUES (?1, ?2, ?3)
             ON CONFLICT(track_key) DO UPDATE SET doc_json = excluded.doc_json, fetched_at = excluded.fetched_at",
            params![track_key, doc_json, now],
        )?;
        Ok(())
    }

    pub fn get_cached_artwork(&self, track_key: &str) -> Result<Option<CachedArtworkDto>> {
        self.conn
            .query_row(
                "SELECT apple_animated_url, spotify_canvas_url, static_cover_url
                 FROM artwork_cache WHERE track_key = ?1",
                params![track_key],
                |r| {
                    Ok(CachedArtworkDto {
                        apple_animated_url: r.get(0)?,
                        spotify_canvas_url: r.get(1)?,
                        static_cover_url: r.get(2)?,
                    })
                },
            )
            .optional()
            .map_err(Into::into)
    }

    pub fn put_cached_artwork(&self, track_key: &str, art: &CachedArtworkDto) -> Result<()> {
        let now = chrono::Utc::now().timestamp();
        self.conn.execute(
            "INSERT INTO artwork_cache (track_key, apple_animated_url, spotify_canvas_url, static_cover_url, fetched_at)
             VALUES (?1, ?2, ?3, ?4, ?5)
             ON CONFLICT(track_key) DO UPDATE SET
                apple_animated_url = COALESCE(excluded.apple_animated_url, artwork_cache.apple_animated_url),
                spotify_canvas_url = COALESCE(excluded.spotify_canvas_url, artwork_cache.spotify_canvas_url),
                static_cover_url = COALESCE(excluded.static_cover_url, artwork_cache.static_cover_url),
                fetched_at = excluded.fetched_at",
            params![
                track_key,
                art.apple_animated_url,
                art.spotify_canvas_url,
                art.static_cover_url,
                now
            ],
        )?;
        Ok(())
    }

    pub fn get_cached_api_token(&self, provider: &str) -> Result<Option<String>> {
        let now = chrono::Utc::now().timestamp();
        let row: Option<(String, i64)> = self
            .conn
            .query_row(
                "SELECT token, expires_at FROM api_token_cache WHERE provider = ?1",
                params![provider],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        Ok(row.and_then(|(tok, exp)| if exp > now + 30 { Some(tok) } else { None }))
    }

    pub fn put_cached_api_token(&self, provider: &str, token: &str, expires_at: i64) -> Result<()> {
        self.conn.execute(
            "INSERT INTO api_token_cache (provider, token, expires_at) VALUES (?1, ?2, ?3)
             ON CONFLICT(provider) DO UPDATE SET token = excluded.token, expires_at = excluded.expires_at",
            params![provider, token, expires_at],
        )?;
        Ok(())
    }

    pub fn save_visual_settings(&self, s: &MediaVisualSettingsDto) -> Result<()> {
        let json = serde_json::to_string(s)?;
        self.conn.execute(
            "INSERT INTO app_settings (key, value_json) VALUES ('visual_settings', ?1)
             ON CONFLICT(key) DO UPDATE SET value_json = excluded.value_json",
            params![json],
        )?;
        Ok(())
    }

    pub fn load_visual_settings(&self) -> Result<MediaVisualSettingsDto> {
        let json: Option<String> = self
            .conn
            .query_row(
                "SELECT value_json FROM app_settings WHERE key = 'visual_settings'",
                [],
                |r| r.get(0),
            )
            .optional()?;
        match json {
            Some(j) => Ok(serde_json::from_str(&j).unwrap_or_default()),
            None => Ok(MediaVisualSettingsDto::default()),
        }
    }

    pub fn save_desktop_settings(&self, s: &DesktopSettingsDto) -> Result<()> {
        let json = serde_json::to_string(s)?;
        self.conn.execute(
            "INSERT INTO app_settings (key, value_json) VALUES ('desktop_settings', ?1)
             ON CONFLICT(key) DO UPDATE SET value_json = excluded.value_json",
            params![json],
        )?;
        Ok(())
    }

    pub fn load_desktop_settings(&self) -> Result<DesktopSettingsDto> {
        let json: Option<String> = self
            .conn
            .query_row(
                "SELECT value_json FROM app_settings WHERE key = 'desktop_settings'",
                [],
                |r| r.get(0),
            )
            .optional()?;
        match json {
            Some(j) => Ok(serde_json::from_str(&j).unwrap_or_default()),
            None => Ok(DesktopSettingsDto::default()),
        }
    }

    pub fn rate_track(&self, track_id: i64, rating: i32) -> Result<()> {
        self.conn.execute(
            "UPDATE tracks SET rating = ?1 WHERE id = ?2",
            params![rating.clamp(0, 5), track_id],
        )?;
        Ok(())
    }

    pub fn increment_play_count(&self, track_id: i64) -> Result<()> {
        self.conn.execute(
            "UPDATE tracks SET play_count = play_count + 1 WHERE id = ?1",
            params![track_id],
        )?;
        Ok(())
    }
}

fn eval_rule(t: &TrackDto, r: &SmartPlaylistRule) -> bool {
    let val = r.value.trim().to_lowercase();
    match r.field.as_str() {
        "genre" => match_str(&t.genre.to_lowercase(), &r.op, &val),
        "format" => match_str(&t.format.to_lowercase(), &r.op, &val),
        "source" => match_str(&t.source.to_lowercase(), &r.op, &val),
        "year" => match_num(t.year.unwrap_or(0) as f64, &r.op, &val),
        "bpm" => match_num(t.bpm.unwrap_or(0.0) as f64, &r.op, &val),
        "rating" => match_num(t.rating as f64, &r.op, &val),
        "play_count" => match_num(t.play_count as f64, &r.op, &val),
        "bitrate" => match_num(t.bitrate_kbps.unwrap_or(0) as f64, &r.op, &val),
        _ => false,
    }
}

fn match_str(actual: &str, op: &str, target: &str) -> bool {
    match op {
        "equals" => actual == target,
        "contains" => actual.contains(target),
        _ => false,
    }
}

fn match_num(actual: f64, op: &str, target: &str) -> bool {
    let Ok(num) = target.parse::<f64>() else {
        return false;
    };
    match op {
        "equals" => (actual - num).abs() < 0.01,
        "gt" => actual > num,
        "lt" => actual < num,
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    #[test]
    fn db_roundtrip_tracks_and_session() {
        let tmp = std::env::temp_dir().join("obplayer_test_db.sqlite");
        let _ = std::fs::remove_file(&tmp);
        let db = LibraryDb::open(&PathBuf::from(&tmp)).unwrap();

        let track = TrackDto {
            id: 0,
            path: "C:/Music/test.flac".into(),
            title: "Test Song".into(),
            artist: "Test Artist".into(),
            album: "Test Album".into(),
            album_artist: "Test Artist".into(),
            genre: "Electronic".into(),
            year: Some(2025),
            track_number: Some(1),
            disc_number: Some(1),
            duration_secs: 215.5,
            sample_rate: Some(96000),
            bit_depth: Some(24),
            bitrate_kbps: Some(2800),
            format: "FLAC".into(),
            replay_gain: ReplayGainInfo {
                track_gain_db: Some(-4.2),
                album_gain_db: Some(-4.0),
                track_peak: Some(0.95),
                album_peak: Some(0.98),
            },
            play_count: 0,
            rating: 0,
            source: "local".into(),
            source_id: None,
            isrc: Some("USRC17607839".into()),
            spotify_uri: None,
            yt_video_id: None,
            cover_url: None,
            bpm: Some(128.0),
            is_podcast: false,
            resume_secs: 0.0,
            cached_locally: false,
        };
        db.upsert_track(&track, 12345).unwrap();
        let found = db.query_tracks("Test", 50, 0).unwrap();
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].sample_rate, Some(96000));

        // Smart playlist test
        let sp = SmartPlaylistDto {
            id: 0,
            name: "High Res Electronic".into(),
            match_all: true,
            rules: vec![
                SmartPlaylistRule {
                    field: "genre".into(),
                    op: "contains".into(),
                    value: "electronic".into(),
                },
                SmartPlaylistRule {
                    field: "format".into(),
                    op: "equals".into(),
                    value: "flac".into(),
                },
            ],
        };
        db.save_smart_playlist(&sp).unwrap();
        let matched = db.evaluate_smart_playlist(&sp).unwrap();
        assert_eq!(matched.len(), 1);

        let snap = SessionSnapshot {
            queue: vec![QueuedTrack::from(&found[0])],
            queue_index: Some(0),
            position_secs: 42.5,
            volume: 0.75,
            ..Default::default()
        };
        db.save_session(&snap).unwrap();
        let loaded = db.load_session().unwrap().unwrap();
        assert_eq!(loaded.queue.len(), 1);
        assert!((loaded.position_secs - 42.5).abs() < 0.01);

        let _ = std::fs::remove_file(&tmp);
    }

    #[test]
    fn visual_settings_legacy_json_defaults_cover_quality() {
        let legacy = r#"{
            "artwork_priority": "apple_music_first",
            "lyrics_offset_ms": -250,
            "low_gpu_mode": false,
            "auto_pause_gpu_on_minimize": true,
            "lyrics_alignment": "left",
            "theater_visualizer": "milkdrop"
        }"#;
        let parsed: MediaVisualSettingsDto = serde_json::from_str(legacy).unwrap();
        assert_eq!(parsed.artwork_priority, "apple_music_first");
        assert_eq!(parsed.lyrics_offset_ms, -250);
        assert_eq!(parsed.lyrics_alignment, "left");
        assert_eq!(parsed.theater_visualizer, "milkdrop");
        assert_eq!(parsed.cover_quality, "medium");
    }
}
