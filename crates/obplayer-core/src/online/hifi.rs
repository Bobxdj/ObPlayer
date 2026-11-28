use crate::db::StreamQuality;
use crate::error::{ObError, Result};
use lofty::config::WriteOptions;
use lofty::file::{AudioFile, TaggedFileExt};
use lofty::picture::{MimeType, Picture, PictureType};
use lofty::prelude::Accessor;
use lofty::probe::Probe;
use lofty::tag::Tag;
use reqwest::blocking::Client;
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};
use std::time::Duration;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HifiTrackMatch {
    pub id: String,
    pub title: String,
    pub artist: String,
    pub album: String,
    pub duration_secs: f64,
    pub isrc: Option<String>,
    pub quality: String,
    pub cover_url: Option<String>,
}

pub struct HifiClient {
    http: Client,
}

impl HifiClient {
    pub fn new() -> Self {
        let http = Client::builder()
            .timeout(Duration::from_secs(12))
            .user_agent("ObPlayer/0.2")
            .build()
            .unwrap_or_else(|_| Client::new());
        Self { http }
    }

    /// Search across configured HiFi/Monochrome API instances with automatic failover.
    pub fn search_with_failover(
        &self,
        instances: &[String],
        query: &str,
    ) -> Result<Vec<HifiTrackMatch>> {
        let encoded = urlencoding::encode(query);
        let mut last_err = String::from("No HiFi API instances configured");

        for base in instances {
            let url = format!("{}/search/?s={}", base.trim_end_matches('/'), encoded);
            match self.http.get(&url).send() {
                Ok(resp) if resp.status().is_success() => {
                    if let Ok(json) = resp.json::<serde_json::Value>() {
                        let items = parse_hifi_search(&json);
                        if !items.is_empty() {
                            return Ok(items);
                        }
                    }
                }
                Ok(resp) => {
                    last_err = format!("{base} returned HTTP {}", resp.status());
                }
                Err(e) => {
                    last_err = format!("{base}: {e}");
                }
            }
        }
        Err(ObError::AudioDevice(format!("HiFi search failed: {last_err}")))
    }

    /// Resolve a direct FLAC/AAC stream URL from HiFi instances with failover.
    pub fn resolve_stream_url(
        &self,
        instances: &[String],
        track_id: &str,
        quality: StreamQuality,
    ) -> Result<(String, String)> {
        let q_param = match quality {
            StreamQuality::HiResFlac => "HI_RES_LOSSLESS",
            StreamQuality::High => "LOSSLESS",
            StreamQuality::DataSaver => "HIGH",
        };
        let mut last_err = String::from("No HiFi API instances configured");

        for base in instances {
            let url = format!(
                "{}/track/?id={}&quality={}",
                base.trim_end_matches('/'),
                urlencoding::encode(track_id),
                q_param
            );
            match self.http.get(&url).send() {
                Ok(resp) if resp.status().is_success() => {
                    if let Ok(json) = resp.json::<serde_json::Value>() {
                        if let Some(stream_url) = extract_stream_url(&json) {
                            let fmt = if matches!(quality, StreamQuality::DataSaver) {
                                "m4a".to_string()
                            } else {
                                "flac".to_string()
                            };
                            return Ok((stream_url, fmt));
                        }
                    }
                }
                Ok(resp) => {
                    last_err = format!("{base} returned HTTP {}", resp.status());
                }
                Err(e) => {
                    last_err = format!("{base}: {e}");
                }
            }
        }
        Err(ObError::AudioDevice(format!(
            "HiFi stream resolution failed: {last_err}"
        )))
    }

    /// Download a HiFi FLAC track to the user's local library folder with embedded tags & cover art.
    #[allow(clippy::too_many_arguments)]
    pub fn download_flac_to_library(
        &self,
        instances: &[String],
        track_id: &str,
        title: &str,
        artist: &str,
        album: &str,
        cover_url: Option<&str>,
        target_dir: &Path,
    ) -> Result<PathBuf> {
        let (stream_url, ext) =
            self.resolve_stream_url(instances, track_id, StreamQuality::HiResFlac)?;
        let resp = self
            .http
            .get(&stream_url)
            .send()
            .map_err(|e| ObError::Io(std::io::Error::other(e.to_string())))?;
        if !resp.status().is_success() {
            return Err(ObError::Io(std::io::Error::other(format!(
                "Download failed HTTP {}",
                resp.status()
            ))));
        }
        let bytes = resp
            .bytes()
            .map_err(|e| ObError::Io(std::io::Error::other(e.to_string())))?;

        let safe_artist = sanitize_filename(artist);
        let safe_album = sanitize_filename(album);
        let safe_title = sanitize_filename(title);
        let dir = target_dir.join(safe_artist).join(safe_album);
        std::fs::create_dir_all(&dir)?;
        let out_path = dir.join(format!("{safe_title}.{ext}"));
        std::fs::write(&out_path, &bytes)?;

        // Embed metadata tags & cover art
        if let Ok(mut tagged) = Probe::open(&out_path).and_then(|p| p.read()) {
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

            if let Some(c_url) = cover_url {
                if let Ok(c_resp) = self.http.get(c_url).send() {
                    if let Ok(c_bytes) = c_resp.bytes() {
                        let pic = Picture::new_unchecked(
                            PictureType::CoverFront,
                            Some(MimeType::Jpeg),
                            None,
                            c_bytes.to_vec(),
                        );
                        tag.push_picture(pic);
                    }
                }
            }
            let _ = tagged.save_to_path(&out_path, WriteOptions::default());
        }

        Ok(out_path)
    }
}

impl Default for HifiClient {
    fn default() -> Self {
        Self::new()
    }
}

fn parse_hifi_search(json: &serde_json::Value) -> Vec<HifiTrackMatch> {
    let candidates = json
        .get("data")
        .and_then(|d| d.get("items"))
        .or_else(|| json.get("items"))
        .or_else(|| json.get("tracks").and_then(|t| t.get("items")))
        .and_then(|v| v.as_array());

    let Some(arr) = candidates else {
        return Vec::new();
    };

    arr.iter()
        .filter_map(|item| {
            let id = item
                .get("id")
                .map(|v| v.to_string().trim_matches('"').to_string())?;
            let title = item.get("title")?.as_str()?.to_string();
            let artist = item
                .get("artist")
                .and_then(|a| a.get("name"))
                .and_then(|n| n.as_str())
                .or_else(|| {
                    item.get("artists")
                        .and_then(|a| a.get(0))
                        .and_then(|a| a.get("name"))
                        .and_then(|n| n.as_str())
                })
                .unwrap_or("Unknown Artist")
                .to_string();
            let album = item
                .get("album")
                .and_then(|a| a.get("title"))
                .and_then(|t| t.as_str())
                .unwrap_or("Unknown Album")
                .to_string();
            let duration_secs = item
                .get("duration")
                .and_then(|d| d.as_f64())
                .unwrap_or(0.0);
            let isrc = item
                .get("isrc")
                .and_then(|v| v.as_str())
                .map(|s| s.to_string());
            let quality = item
                .get("audioQuality")
                .and_then(|v| v.as_str())
                .unwrap_or("LOSSLESS")
                .to_string();
            let cover_url = item
                .get("album")
                .and_then(|a| a.get("cover"))
                .and_then(|c| c.as_str())
                .map(|uuid| {
                    format!(
                        "https://resources.tidal.com/images/{}/640x640.jpg",
                        uuid.replace('-', "/")
                    )
                });
            Some(HifiTrackMatch {
                id,
                title,
                artist,
                album,
                duration_secs,
                isrc,
                quality,
                cover_url,
            })
        })
        .collect()
}

fn extract_stream_url(json: &serde_json::Value) -> Option<String> {
    if let Some(u) = json
        .get("data")
        .and_then(|d| d.get("OriginalTrackUrl"))
        .and_then(|v| v.as_str())
    {
        return Some(u.to_string());
    }
    if let Some(u) = json.get("OriginalTrackUrl").and_then(|v| v.as_str()) {
        return Some(u.to_string());
    }
    if let Some(arr) = json
        .get("data")
        .and_then(|d| d.get("urls"))
        .or_else(|| json.get("urls"))
        .and_then(|v| v.as_array())
    {
        if let Some(first) = arr.first().and_then(|v| v.as_str()) {
            return Some(first.to_string());
        }
    }
    None
}

fn sanitize_filename(s: &str) -> String {
    let cleaned: String = s
        .chars()
        .map(|c| match c {
            '<' | '>' | ':' | '"' | '/' | '\\' | '|' | '?' | '*' => '_',
            _ => c,
        })
        .collect();
    let trimmed = cleaned.trim();
    if trimmed.is_empty() {
        "Unknown".to_string()
    } else {
        trimmed.to_string()
    }
}
