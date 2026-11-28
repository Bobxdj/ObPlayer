use crate::audio::{EqConfig, OutputMode, QueuedTrack, ReplayGainInfo, ReplayGainMode};
use crate::error::Result;
use rusqlite::{params, Connection, OptionalExtension};
use serde::{Deserialize, Serialize};
use std::path::Path;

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
                added_at TEXT NOT NULL DEFAULT (datetime('now'))
            );

            CREATE INDEX IF NOT EXISTS idx_tracks_title ON tracks(title);
            CREATE INDEX IF NOT EXISTS idx_tracks_artist ON tracks(artist);
            CREATE INDEX IF NOT EXISTS idx_tracks_album ON tracks(album);
            CREATE INDEX IF NOT EXISTS idx_tracks_genre ON tracks(genre);

            CREATE TABLE IF NOT EXISTS eq_presets (
                device_name TEXT PRIMARY KEY,
                config_json TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS session_state (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                snapshot_json TEXT NOT NULL,
                updated_at TEXT NOT NULL DEFAULT (datetime('now'))
            );
            ",
        )?;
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

    pub fn upsert_track(&self, t: &TrackDto, mtime: i64) -> Result<()> {
        self.conn.execute(
            "
            INSERT INTO tracks (
                path, title, artist, album, album_artist, genre, year,
                track_number, disc_number, duration_secs, sample_rate, bit_depth,
                bitrate_kbps, format, rg_track_gain, rg_album_gain, rg_track_peak,
                rg_album_peak, file_mtime
            ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19)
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
                file_mtime = excluded.file_mtime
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
            ],
        )?;
        Ok(())
    }

    pub fn query_tracks(&self, search: &str, limit: i64, offset: i64) -> Result<Vec<TrackDto>> {
        let trimmed = search.trim();
        let sql = if trimmed.is_empty() {
            "SELECT id, path, title, artist, album, album_artist, genre, year,
                    track_number, disc_number, duration_secs, sample_rate, bit_depth,
                    bitrate_kbps, format, rg_track_gain, rg_album_gain, rg_track_peak,
                    rg_album_peak, play_count, rating
             FROM tracks
             ORDER BY artist COLLATE NOCASE ASC, album COLLATE NOCASE ASC,
                      COALESCE(disc_number, 1) ASC, COALESCE(track_number, 0) ASC, title COLLATE NOCASE ASC
             LIMIT ?1 OFFSET ?2"
        } else {
            "SELECT id, path, title, artist, album, album_artist, genre, year,
                    track_number, disc_number, duration_secs, sample_rate, bit_depth,
                    bitrate_kbps, format, rg_track_gain, rg_album_gain, rg_track_peak,
                    rg_album_peak, play_count, rating
             FROM tracks
             WHERE title LIKE ?1 OR artist LIKE ?1 OR album LIKE ?1 OR genre LIKE ?1
             ORDER BY artist COLLATE NOCASE ASC, album COLLATE NOCASE ASC,
                      COALESCE(disc_number, 1) ASC, COALESCE(track_number, 0) ASC, title COLLATE NOCASE ASC
             LIMIT ?2 OFFSET ?3"
        };

        let mut stmt = self.conn.prepare(sql)?;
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

    pub fn track_count(&self) -> Result<i64> {
        let count: i64 = self
            .conn
            .query_row("SELECT COUNT(*) FROM tracks", [], |r| r.get(0))?;
        Ok(count)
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
        };
        db.upsert_track(&track, 12345).unwrap();
        let found = db.query_tracks("Test", 50, 0).unwrap();
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].sample_rate, Some(96000));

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
}
