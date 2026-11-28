use crate::audio::QueuedTrack;
use crate::db::{LibraryDb, StreamQuality, TrackDto};
use crate::error::{ObError, Result};
use crate::online::cache::DiskAudioCache;
use crate::online::hifi::HifiClient;
use crate::online::ytmusic::YtMusicClient;
use reqwest::blocking::Client;
use serde::{Deserialize, Serialize};
use std::path::Path;
use std::sync::Mutex;
use std::time::Duration;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ResolvedPlayback {
    pub local_path: String,
    pub provider: String, // "local" | "cache" | "hifi" | "ytmusic"
    pub format: String,
}

/// Waterfall playback resolver:
/// 1. Local file match (direct path or ISRC/title+artist in local SQLite index)
/// 2. User "Fix Audio Match" override in SQLite
/// 3. Smart Disk Cache
/// 4. Monochrome / HiFi API (lossless FLAC)
/// 5. YouTube Music InnerTube API (+ optional yt-dlp fallback)
pub fn resolve_track_for_playback(
    db: &Mutex<LibraryDb>,
    cache: &DiskAudioCache,
    hifi: &HifiClient,
    ytm: &YtMusicClient,
    track: &QueuedTrack,
) -> Result<ResolvedPlayback> {
    // 1. Direct local file
    if track.source == "local" && Path::new(&track.path).is_file() {
        return Ok(ResolvedPlayback {
            local_path: track.path.clone(),
            provider: "local".into(),
            format: "LOCAL".into(),
        });
    }

    let cache_key = track
        .isrc
        .as_deref()
        .filter(|s| !s.is_empty())
        .or(track.yt_video_id.as_deref())
        .unwrap_or(&track.path);

    // 1b..3: Gather DB state in one brief lock before any network or disk IO
    let (local_match, cached_path, settings, instances, ov) = {
        let guard = db.lock().unwrap_or_else(|e| e.into_inner());
        let lm = guard
            .find_local_match(track.isrc.as_deref(), &track.title, &track.artist)
            .ok()
            .flatten();
        let cp = guard.get_cached_path(cache_key).ok().flatten();
        let st = guard.load_online_settings()?;
        let inst: Vec<String> = guard
            .list_hifi_instances()?
            .into_iter()
            .filter(|i| i.enabled)
            .map(|i| i.url)
            .collect();
        let ov = guard.get_override(&track.path).ok().flatten();
        (lm, cp, st, inst, ov)
    };

    if let Some(local_path) = local_match {
        if Path::new(&local_path).is_file() {
            return Ok(ResolvedPlayback {
                local_path,
                provider: "local".into(),
                format: "LOCAL".into(),
            });
        }
    }

    // 2. Check Smart Disk Cache first (works offline too!)
    if let Some(cached) = cached_path {
        return Ok(ResolvedPlayback {
            local_path: cached,
            provider: "cache".into(),
            format: "CACHED".into(),
        });
    }

    if settings.offline_mode {
        return Err(ObError::AudioDevice(
            "Offline mode active: track is not cached locally".into(),
        ));
    }

    // 3. Check user "Fix Audio Match" override
    if let Some(ov) = ov {
        if ov.provider == "hifi" {
            if let Ok((url, ext)) =
                hifi.resolve_stream_url(&instances, &ov.stream_id, settings.stream_quality)
            {
                let path = cache.download_and_cache(
                    db,
                    cache_key,
                    &url,
                    &ext,
                    settings.cache_max_gb,
                )?;
                return Ok(ResolvedPlayback {
                    local_path: path.to_string_lossy().to_string(),
                    provider: "hifi".into(),
                    format: ext.to_uppercase(),
                });
            }
        } else if ov.provider == "ytmusic" {
            if let Ok((url, ext)) = ytm.resolve_audio_stream(&ov.stream_id) {
                let path = cache.download_and_cache(
                    db,
                    cache_key,
                    &url,
                    &ext,
                    settings.cache_max_gb,
                )?;
                return Ok(ResolvedPlayback {
                    local_path: path.to_string_lossy().to_string(),
                    provider: "ytmusic".into(),
                    format: ext.to_uppercase(),
                });
            }
        }
    }

    // 4. Primary Online: Monochrome / HiFi API (unless DataSaver prefers YTM directly)
    if !matches!(settings.stream_quality, StreamQuality::DataSaver) && !instances.is_empty() {
        let query = format!("{} {}", track.artist, track.title);
        if let Ok(matches) = hifi.search_with_failover(&instances, &query) {
            let best = track
                .isrc
                .as_deref()
                .and_then(|code| matches.iter().find(|m| m.isrc.as_deref() == Some(code)))
                .or_else(|| matches.first());
            if let Some(m) = best {
                if let Ok((url, ext)) =
                    hifi.resolve_stream_url(&instances, &m.id, settings.stream_quality)
                {
                    let path = cache.download_and_cache(
                        db,
                        cache_key,
                        &url,
                        &ext,
                        settings.cache_max_gb,
                    )?;
                    return Ok(ResolvedPlayback {
                        local_path: path.to_string_lossy().to_string(),
                        provider: "hifi".into(),
                        format: ext.to_uppercase(),
                    });
                }
            }
        }
    }

    // 5. Secondary Online & Fallback: YouTube Music InnerTube
    let vid = if let Some(ref v) = track.yt_video_id {
        Some(v.clone())
    } else {
        let query = format!("{} {} audio", track.artist, track.title);
        ytm.search(&query)
            .ok()
            .and_then(|r| r.into_iter().next())
            .map(|r| r.video_id)
    };

    if let Some(video_id) = vid {
        if let Ok((url, ext)) = ytm.resolve_audio_stream(&video_id) {
            let path = cache.download_and_cache(
                db,
                cache_key,
                &url,
                &ext,
                settings.cache_max_gb,
            )?;
            return Ok(ResolvedPlayback {
                local_path: path.to_string_lossy().to_string(),
                provider: "ytmusic".into(),
                format: ext.to_uppercase(),
            });
        }
    }

    Err(ObError::AudioDevice(format!(
        "No playable source found for '{} - {}'",
        track.artist, track.title
    )))
}

/// Export a list of tracks to `.m3u8` or `.json`.
pub fn export_playlist_file(
    name: &str,
    tracks: &[TrackDto],
    out_path: &Path,
    format: &str,
) -> Result<()> {
    if format.eq_ignore_ascii_case("json") {
        let json = serde_json::to_string_pretty(&serde_json::json!({
            "name": name,
            "tracks": tracks,
        }))?;
        std::fs::write(out_path, json)?;
        return Ok(());
    }

    let mut out = String::from("#EXTM3U\n");
    out.push_str(&format!("#PLAYLIST:{name}\n"));
    for t in tracks {
        let dur = t.duration_secs.round() as i64;
        out.push_str(&format!("#EXTINF:{dur},{} - {}\n", t.artist, t.title));
        out.push_str(&format!("{}\n", t.path));
    }
    std::fs::write(out_path, out)?;
    Ok(())
}

/// Fetch missing metadata / cover art via Deezer Public API (fast, no auth required).
pub fn fetch_deezer_metadata(artist: &str, title: &str) -> Option<(String, String, Option<String>)> {
    let http = Client::builder()
        .timeout(Duration::from_secs(8))
        .build()
        .ok()?;
    let raw_q = format!("artist:\"{artist}\" track:\"{title}\"");
    let q = urlencoding::encode(&raw_q);
    let url = format!("https://api.deezer.com/search?q={q}&limit=1");
    let json: serde_json::Value = http.get(&url).send().ok()?.json().ok()?;
    let item = json.get("data")?.get(0)?;
    let album = item
        .get("album")
        .and_then(|a| a.get("title"))
        .and_then(|t| t.as_str())
        .unwrap_or("Unknown Album")
        .to_string();
    let cover = item
        .get("album")
        .and_then(|a| a.get("cover_xl"))
        .and_then(|c| c.as_str())
        .map(|s| s.to_string());
    let bpm = item.get("bpm").and_then(|b| b.as_f64()).unwrap_or(0.0);
    Some((album, format!("{bpm:.0}"), cover))
}

/// Fetch missing album / release-date / Cover Art Archive cover via MusicBrainz API.
pub fn fetch_musicbrainz_metadata(
    artist: &str,
    title: &str,
) -> Option<(String, Option<u32>, Option<String>)> {
    let http = Client::builder()
        .timeout(Duration::from_secs(8))
        .user_agent("ObPlayer/1.0 (https://github.com/Bobxdj/ObPlayer)")
        .build()
        .ok()?;
    let raw_q = format!("recording:\"{title}\" AND artist:\"{artist}\"");
    let url = format!(
        "https://musicbrainz.org/ws/2/recording/?query={}&limit=1&fmt=json",
        urlencoding::encode(&raw_q)
    );
    let json: serde_json::Value = http.get(&url).send().ok()?.json().ok()?;
    let rec = json.get("recordings")?.get(0)?;
    let rel = rec.get("releases")?.get(0)?;
    let album = rel.get("title")?.as_str()?.to_string();
    let year = rel
        .get("date")
        .and_then(|d| d.as_str())
        .and_then(|d| d.get(0..4))
        .and_then(|y| y.parse::<u32>().ok());
    let rel_id = rel.get("id").and_then(|v| v.as_str());
    let cover = rel_id.map(|id| format!("https://coverartarchive.org/release/{id}/front-500"));
    Some((album, year, cover))
}
