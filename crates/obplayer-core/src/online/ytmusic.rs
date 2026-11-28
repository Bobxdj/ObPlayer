use crate::error::{ObError, Result};
use reqwest::blocking::Client;
use serde::{Deserialize, Serialize};
use std::process::Command;
use std::time::Duration;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct YtTrackMatch {
    pub video_id: String,
    pub title: String,
    pub artist: String,
    pub album: String,
    pub duration_secs: f64,
    pub thumbnail_url: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SponsorSegment {
    pub start_secs: f64,
    pub end_secs: f64,
    pub category: String,
}

pub struct YtMusicClient {
    http: Client,
}

impl YtMusicClient {
    pub fn new() -> Self {
        let http = Client::builder()
            .timeout(Duration::from_secs(12))
            .user_agent("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36")
            .build()
            .unwrap_or_else(|_| Client::new());
        Self { http }
    }

    /// Search YouTube Music via InnerTube WEB_REMIX endpoint.
    pub fn search(&self, query: &str) -> Result<Vec<YtTrackMatch>> {
        let body = serde_json::json!({
            "context": {
                "client": {
                    "clientName": "WEB_REMIX",
                    "clientVersion": "1.20240918.01.00",
                    "hl": "en",
                    "gl": "US"
                }
            },
            "query": query,
            "params": "EgWKAQIIAWoKEAMQBBAJEAoQBQ%3D%3D"
        });

        let resp = self
            .http
            .post("https://music.youtube.com/youtubei/v1/search?prettyPrint=false")
            .json(&body)
            .send()
            .map_err(|e| ObError::Io(std::io::Error::other(e.to_string())))?;

        if !resp.status().is_success() {
            return Err(ObError::Io(std::io::Error::other(format!(
                "InnerTube search HTTP {}",
                resp.status()
            ))));
        }

        let json: serde_json::Value = resp
            .json()
            .map_err(|e| ObError::Io(std::io::Error::other(e.to_string())))?;

        Ok(extract_ytm_search_results(&json))
    }

    /// Fetch Auto-DJ radio / Up Next queue for a given video_id.
    pub fn fetch_radio_next(&self, video_id: &str) -> Result<Vec<YtTrackMatch>> {
        let body = serde_json::json!({
            "context": {
                "client": {
                    "clientName": "WEB_REMIX",
                    "clientVersion": "1.20240918.01.00",
                    "hl": "en",
                    "gl": "US"
                }
            },
            "videoId": video_id,
            "isAudioOnly": true
        });
        let resp = self
            .http
            .post("https://music.youtube.com/youtubei/v1/next?prettyPrint=false")
            .json(&body)
            .send()
            .map_err(|e| ObError::Io(std::io::Error::other(e.to_string())))?;
        let json: serde_json::Value = resp
            .json()
            .map_err(|e| ObError::Io(std::io::Error::other(e.to_string())))?;

        let mut out = Vec::new();
        collect_playlist_panel_items(&json, &mut out);
        Ok(out)
    }

    /// Browse YouTube Music Home / Recommendations feed (`FEmusic_home`).
    pub fn fetch_home_feed(&self) -> Result<Vec<YtTrackMatch>> {
        let body = serde_json::json!({
            "context": {
                "client": {
                    "clientName": "WEB_REMIX",
                    "clientVersion": "1.20240918.01.00",
                    "hl": "en",
                    "gl": "US"
                }
            },
            "browseId": "FEmusic_home"
        });
        let resp = self
            .http
            .post("https://music.youtube.com/youtubei/v1/browse?prettyPrint=false")
            .json(&body)
            .send()
            .map_err(|e| ObError::Io(std::io::Error::other(e.to_string())))?;
        let json: serde_json::Value = resp
            .json()
            .map_err(|e| ObError::Io(std::io::Error::other(e.to_string())))?;
        Ok(extract_ytm_search_results(&json))
    }

    /// Resolve an audio stream URL via InnerTube ANDROID_MUSIC player endpoint, with optional yt-dlp fallback.
    pub fn resolve_audio_stream(&self, video_id: &str) -> Result<(String, String)> {
        let body = serde_json::json!({
            "context": {
                "client": {
                    "clientName": "ANDROID_MUSIC",
                    "clientVersion": "7.11.50",
                    "androidSdkVersion": 33,
                    "hl": "en",
                    "gl": "US"
                }
            },
            "videoId": video_id,
            "contentCheckOk": true,
            "racyCheckOk": true
        });

        if let Ok(resp) = self
            .http
            .post("https://music.youtube.com/youtubei/v1/player?prettyPrint=false")
            .json(&body)
            .send()
        {
            if resp.status().is_success() {
                if let Ok(json) = resp.json::<serde_json::Value>() {
                    if let Some((url, ext)) = extract_best_audio_format(&json) {
                        return Ok((url, ext));
                    }
                }
            }
        }

        // Optional yt-dlp fallback hook
        if let Some((url, ext)) = resolve_via_yt_dlp(video_id) {
            return Ok((url, ext));
        }

        Err(ObError::AudioDevice(format!(
            "Could not resolve YouTube Music stream for {video_id}"
        )))
    }

    /// Query SponsorBlock API for non-music segments (intro, outro, sponsor, music_offtopic).
    pub fn fetch_sponsorblock_segments(&self, video_id: &str) -> Vec<SponsorSegment> {
        let url = format!(
            "https://sponsor.ajay.app/api/skipSegments?videoID={}&categories=[\"music_offtopic\",\"sponsor\",\"intro\",\"outro\"]",
            urlencoding::encode(video_id)
        );
        let Ok(resp) = self.http.get(&url).send() else {
            return Vec::new();
        };
        if !resp.status().is_success() {
            return Vec::new();
        }
        let Ok(arr) = resp.json::<Vec<serde_json::Value>>() else {
            return Vec::new();
        };
        arr.into_iter()
            .filter_map(|item| {
                let seg = item.get("segment")?.as_array()?;
                let start = seg.first()?.as_f64()?;
                let end = seg.get(1)?.as_f64()?;
                let cat = item.get("category")?.as_str()?.to_string();
                Some(SponsorSegment {
                    start_secs: start,
                    end_secs: end,
                    category: cat,
                })
            })
            .collect()
    }
}

impl Default for YtMusicClient {
    fn default() -> Self {
        Self::new()
    }
}

fn extract_ytm_search_results(json: &serde_json::Value) -> Vec<YtTrackMatch> {
    let mut out = Vec::new();
    collect_music_responsive_items(json, &mut out);
    out
}

fn collect_music_responsive_items(val: &serde_json::Value, out: &mut Vec<YtTrackMatch>) {
    if out.len() >= 25 {
        return;
    }
    match val {
        serde_json::Value::Object(map) => {
            if let Some(renderer) = map.get("musicResponsiveListItemRenderer") {
                if let Some(video_id) = renderer
                    .get("playlistItemData")
                    .and_then(|p| p.get("videoId"))
                    .and_then(|v| v.as_str())
                {
                    let flex = renderer.get("flexColumns").and_then(|f| f.as_array());
                    let title = flex
                        .and_then(|f| f.first())
                        .and_then(first_run_text)
                        .unwrap_or_else(|| "Unknown".to_string());
                    let artist = flex
                        .and_then(|f| f.get(1))
                        .and_then(first_run_text)
                        .unwrap_or_else(|| "Unknown Artist".to_string());
                    let thumb = renderer
                        .get("thumbnail")
                        .and_then(|t| t.get("musicThumbnailRenderer"))
                        .and_then(|m| m.get("thumbnail"))
                        .and_then(|t| t.get("thumbnails"))
                        .and_then(|a| a.as_array())
                        .and_then(|a| a.last())
                        .and_then(|t| t.get("url"))
                        .and_then(|u| u.as_str())
                        .map(|s| s.to_string());

                    out.push(YtTrackMatch {
                        video_id: video_id.to_string(),
                        title,
                        artist,
                        album: "YouTube Music".to_string(),
                        duration_secs: 0.0,
                        thumbnail_url: thumb,
                    });
                }
            }
            for v in map.values() {
                collect_music_responsive_items(v, out);
            }
        }
        serde_json::Value::Array(arr) => {
            for v in arr {
                collect_music_responsive_items(v, out);
            }
        }
        _ => {}
    }
}

fn collect_playlist_panel_items(val: &serde_json::Value, out: &mut Vec<YtTrackMatch>) {
    if out.len() >= 25 {
        return;
    }
    match val {
        serde_json::Value::Object(map) => {
            if let Some(renderer) = map.get("playlistPanelVideoRenderer") {
                if let Some(video_id) = renderer.get("videoId").and_then(|v| v.as_str()) {
                    let title = renderer
                        .get("title")
                        .and_then(first_run_text)
                        .unwrap_or_else(|| "Unknown".to_string());
                    let artist = renderer
                        .get("shortBylineText")
                        .and_then(first_run_text)
                        .unwrap_or_else(|| "Unknown Artist".to_string());
                    out.push(YtTrackMatch {
                        video_id: video_id.to_string(),
                        title,
                        artist,
                        album: "YouTube Music Radio".to_string(),
                        duration_secs: 0.0,
                        thumbnail_url: None,
                    });
                }
            }
            for v in map.values() {
                collect_playlist_panel_items(v, out);
            }
        }
        serde_json::Value::Array(arr) => {
            for v in arr {
                collect_playlist_panel_items(v, out);
            }
        }
        _ => {}
    }
}

fn first_run_text(col: &serde_json::Value) -> Option<String> {
    col.get("musicResponsiveListItemFlexColumnRenderer")
        .and_then(|r| r.get("text"))
        .or(Some(col))
        .and_then(|t| t.get("runs"))
        .and_then(|r| r.as_array())
        .and_then(|a| a.first())
        .and_then(|r| r.get("text"))
        .and_then(|t| t.as_str())
        .map(|s| s.to_string())
}

fn extract_best_audio_format(json: &serde_json::Value) -> Option<(String, String)> {
    let formats = json
        .get("streamingData")
        .and_then(|s| s.get("adaptiveFormats"))
        .and_then(|f| f.as_array())?;

    let mut best: Option<(i64, String, String)> = None;
    for f in formats {
        let mime = f.get("mimeType").and_then(|m| m.as_str()).unwrap_or("");
        if !mime.starts_with("audio/") {
            continue;
        }
        let Some(url) = f.get("url").and_then(|u| u.as_str()) else {
            continue;
        };
        let bitrate = f.get("bitrate").and_then(|b| b.as_i64()).unwrap_or(0);
        // Prefer m4a/mp4 (AAC) for symphonia compatibility, or opus/ogg
        let ext = if mime.contains("mp4") { "m4a" } else { "webm" };
        if best.as_ref().is_none_or(|(b, _, _)| bitrate > *b) {
            best = Some((bitrate, url.to_string(), ext.to_string()));
        }
    }
    best.map(|(_, u, e)| (u, e))
}

fn resolve_via_yt_dlp(video_id: &str) -> Option<(String, String)> {
    let url = format!("https://music.youtube.com/watch?v={video_id}");
    let out = Command::new("yt-dlp")
        .args(["-f", "bestaudio[ext=m4a]/bestaudio", "-g", &url])
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let resolved = String::from_utf8_lossy(&out.stdout).trim().to_string();
    if resolved.starts_with("http") {
        Some((resolved, "m4a".to_string()))
    } else {
        None
    }
}
