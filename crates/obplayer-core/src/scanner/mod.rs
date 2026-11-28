use crate::audio::ReplayGainInfo;
use crate::db::{LibraryDb, TrackDto};
use crate::error::Result;
use image::ImageFormat;
use lofty::config::WriteOptions;
use lofty::file::AudioFile;
use lofty::prelude::{Accessor, ItemKey, TaggedFileExt};
use lofty::tag::Tag;
use serde::{Deserialize, Serialize};
use std::io::Cursor;
use std::path::Path;
use std::sync::Mutex;
use std::time::UNIX_EPOCH;
use walkdir::WalkDir;

const SUPPORTED_EXTS: &[&str] = &["flac", "alac", "wav", "aiff", "aif", "mp3", "m4a", "aac", "ogg", "opus"];

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ScanReport {
    pub folder: String,
    pub scanned_files: usize,
    pub updated_tracks: usize,
    pub skipped_unchanged: usize,
    pub errors: usize,
}

pub fn scan_folder(db: &Mutex<LibraryDb>, folder: &Path) -> Result<ScanReport> {
    let folder_str = folder.to_string_lossy().to_string();
    {
        let guard = db.lock().unwrap_or_else(|e| e.into_inner());
        guard.add_folder(&folder_str)?;
    }

    let mut report = ScanReport {
        folder: folder_str.clone(),
        scanned_files: 0,
        updated_tracks: 0,
        skipped_unchanged: 0,
        errors: 0,
    };

    for entry in WalkDir::new(folder).follow_links(true).into_iter().filter_map(|e| e.ok()) {
        if !entry.file_type().is_file() {
            continue;
        }
        let path = entry.path();
        let Some(ext) = path.extension().and_then(|e| e.to_str()).map(|s| s.to_ascii_lowercase()) else {
            continue;
        };
        if !SUPPORTED_EXTS.contains(&ext.as_str()) {
            continue;
        }

        report.scanned_files += 1;
        let path_str = path.to_string_lossy().to_string();
        let mtime = entry
            .metadata()
            .ok()
            .and_then(|m| m.modified().ok())
            .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
            .map(|d| d.as_secs() as i64)
            .unwrap_or(0);

        let prev_mtime = {
            let guard = db.lock().unwrap_or_else(|e| e.into_inner());
            guard.get_file_mtime(&path_str).ok().flatten()
        };
        if let Some(prev) = prev_mtime {
            if prev == mtime && mtime != 0 {
                report.skipped_unchanged += 1;
                continue;
            }
        }

        match extract_track_metadata(path, &ext) {
            Ok(dto) => {
                let upsert_ok = {
                    let guard = db.lock().unwrap_or_else(|e| e.into_inner());
                    guard.upsert_track(&dto, mtime).is_ok()
                };
                if upsert_ok {
                    report.updated_tracks += 1;
                } else {
                    report.errors += 1;
                }
            }
            Err(_) => {
                report.errors += 1;
            }
        }
    }

    {
        let guard = db.lock().unwrap_or_else(|e| e.into_inner());
        guard.mark_folder_scanned(&folder_str)?;
    }
    Ok(report)
}

pub fn extract_track_metadata(path: &Path, ext: &str) -> Result<TrackDto> {
    let tagged = lofty::read_from_path(path)
        .map_err(|e| crate::error::ObError::Decoder(format!("Tag read error: {e}")))?;

    let props = tagged.properties();
    let tag = tagged.primary_tag().or_else(|| tagged.first_tag());

    let fallback_title = path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("Unknown Track")
        .to_string();

    let title = tag
        .and_then(|t| t.title().map(|s| s.to_string()))
        .filter(|s| !s.trim().is_empty())
        .unwrap_or(fallback_title);

    let artist = tag
        .and_then(|t| t.artist().map(|s| s.to_string()))
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| "Unknown Artist".to_string());

    let album = tag
        .and_then(|t| t.album().map(|s| s.to_string()))
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| "Unknown Album".to_string());

    let album_artist = tag
        .and_then(|t| t.get_string(&ItemKey::AlbumArtist).map(|s| s.to_string()))
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| artist.clone());

    let genre = tag
        .and_then(|t| t.genre().map(|s| s.to_string()))
        .unwrap_or_default();

    let year = tag.and_then(|t| t.year()).map(|y| y as i32);
    let track_number = tag.and_then(|t| t.track());
    let disc_number = tag.and_then(|t| t.disk());

    let parse_db = |key: &ItemKey| -> Option<f32> {
        tag.and_then(|t| t.get_string(key)).and_then(|s| {
            s.trim()
                .trim_end_matches("dB")
                .trim_end_matches("db")
                .trim()
                .parse::<f32>()
                .ok()
        })
    };

    let parse_f32 = |key: &ItemKey| -> Option<f32> {
        tag.and_then(|t| t.get_string(key))
            .and_then(|s| s.trim().parse::<f32>().ok())
    };

    let replay_gain = ReplayGainInfo {
        track_gain_db: parse_db(&ItemKey::ReplayGainTrackGain),
        album_gain_db: parse_db(&ItemKey::ReplayGainAlbumGain),
        track_peak: parse_f32(&ItemKey::ReplayGainTrackPeak),
        album_peak: parse_f32(&ItemKey::ReplayGainAlbumPeak),
    };

    let isrc = tag
        .and_then(|t| t.get_string(&ItemKey::Isrc).map(|s| s.to_string()))
        .filter(|s| !s.trim().is_empty());

    let bpm = tag
        .and_then(|t| t.get_string(&ItemKey::Bpm))
        .and_then(|s| s.trim().parse::<f32>().ok());

    Ok(TrackDto {
        id: 0,
        path: path.to_string_lossy().to_string(),
        title,
        artist,
        album,
        album_artist,
        genre,
        year,
        track_number,
        disc_number,
        duration_secs: props.duration().as_secs_f64(),
        sample_rate: props.sample_rate(),
        bit_depth: props.bit_depth().map(|b| b as u32),
        bitrate_kbps: props.audio_bitrate(),
        format: ext.to_ascii_uppercase(),
        replay_gain,
        play_count: 0,
        rating: 0,
        source: "local".to_string(),
        source_id: None,
        isrc,
        spotify_uri: None,
        yt_video_id: None,
        cover_url: None,
        bpm,
        is_podcast: false,
        resume_secs: 0.0,
        cached_locally: false,
    })
}

/// Extract embedded cover art (or sibling folder cover) and resize to PNG bytes for Flutter UI.
pub fn load_local_thumbnail(path: &Path, max_dim: u32) -> Option<Vec<u8>> {
    let raw_bytes: Option<Vec<u8>> = lofty::read_from_path(path)
        .ok()
        .and_then(|tagged| {
            let tag = tagged.primary_tag().or_else(|| tagged.first_tag())?;
            tag.pictures().first().map(|p| p.data().to_vec())
        })
        .or_else(|| {
            let dir = path.parent()?;
            for name in ["cover.jpg", "cover.png", "folder.jpg", "folder.png", "Cover.jpg"] {
                let candidate = dir.join(name);
                if candidate.is_file() {
                    if let Ok(bytes) = std::fs::read(candidate) {
                        return Some(bytes);
                    }
                }
            }
            None
        });

    let bytes = raw_bytes?;
    let img = image::load_from_memory(&bytes).ok()?;
    let resized = if img.width() > max_dim || img.height() > max_dim {
        img.resize(max_dim, max_dim, image::imageops::FilterType::Lanczos3)
    } else {
        img
    };
    let mut out = Cursor::new(Vec::new());
    if resized.color().has_alpha() {
        resized.write_to(&mut out, ImageFormat::Png).ok()?;
    } else {
        let enc = image::codecs::jpeg::JpegEncoder::new_with_quality(&mut out, 94);
        resized.into_rgb8().write_with_encoder(enc).ok()?;
    }
    Some(out.into_inner())
}

pub fn write_track_tags(
    path: &Path,
    title: &str,
    artist: &str,
    album: &str,
    genre: &str,
    year: Option<u32>,
    track_number: Option<u32>,
) -> Result<()> {
    let mut tagged = lofty::read_from_path(path)
        .map_err(|e| crate::error::ObError::Decoder(format!("Tag open failed: {e}")))?;
    let tag_type = tagged.primary_tag_type();
    let tag = match tagged.primary_tag_mut() {
        Some(t) => t,
        None => {
            tagged.insert_tag(Tag::new(tag_type));
            tagged.primary_tag_mut().unwrap()
        }
    };
    tag.set_title(title.to_string());
    tag.set_artist(artist.to_string());
    tag.set_album(album.to_string());
    if !genre.trim().is_empty() {
        tag.set_genre(genre.to_string());
    }
    if let Some(y) = year {
        tag.set_year(y);
    }
    if let Some(tn) = track_number {
        tag.set_track(tn);
    }
    tagged
        .save_to_path(path, WriteOptions::default())
        .map_err(|e| crate::error::ObError::Decoder(format!("Tag save failed: {e}")))?;
    Ok(())
}

/// Rename a local track into `base_dir/Artist/Album/Track# - Title.ext`.
pub fn organize_track_file(
    path: &Path,
    base_dir: &Path,
    artist: &str,
    album: &str,
    track_number: Option<u32>,
    title: &str,
) -> Result<std::path::PathBuf> {
    let ext = path
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("flac");
    let clean = |s: &str| -> String {
        let c: String = s
            .chars()
            .map(|ch| match ch {
                '<' | '>' | ':' | '"' | '/' | '\\' | '|' | '?' | '*' => '_',
                _ => ch,
            })
            .collect();
        if c.trim().is_empty() {
            "Unknown".into()
        } else {
            c.trim().into()
        }
    };
    let dest_dir = base_dir.join(clean(artist)).join(clean(album));
    std::fs::create_dir_all(&dest_dir)?;
    let prefix = track_number
        .map(|n| format!("{n:02} - "))
        .unwrap_or_default();
    let dest = dest_dir.join(format!("{prefix}{}.{ext}", clean(title)));
    if path != dest {
        std::fs::rename(path, &dest)?;
    }
    Ok(dest)
}
