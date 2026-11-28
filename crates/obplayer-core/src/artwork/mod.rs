use crate::db::{CachedArtworkDto, LibraryDb};
use crate::health::DebugLogger;
use image::{ImageBuffer, ImageFormat, Rgba};
use reqwest::blocking::Client;
use serde::{Deserialize, Serialize};
use std::io::{Cursor, Read};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::Duration;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ResolvedArtworkDto {
    pub active_video_url: Option<String>,
    pub active_video_kind: Option<String>, // "spotify_canvas" | "apple_music"
    pub apple_animated_url: Option<String>,
    pub spotify_canvas_url: Option<String>,
    pub static_cover_url: Option<String>,
}

pub struct ArtworkResolver {
    http: Client,
}

impl ArtworkResolver {
    pub fn new() -> Self {
        let http = Client::builder()
            .timeout(Duration::from_secs(10))
            .user_agent("ObPlayer/0.3")
            .build()
            .unwrap_or_else(|_| Client::new());
        Self { http }
    }

    #[allow(clippy::too_many_arguments)]
    pub fn resolve_or_cached(
        &self,
        db: &LibraryDb,
        logger: &DebugLogger,
        track_key: &str,
        title: &str,
        artist: &str,
        album: &str,
        spotify_uri: Option<&str>,
        fallback_cover_url: Option<&str>,
        priority: &str,
    ) -> ResolvedArtworkDto {
        let cached = db.get_cached_artwork(track_key).ok().flatten();
        let art = if let Some(c) = cached {
            c
        } else {
            let apple = self.fetch_apple_animated(db, logger, title, artist, album);
            let canvas = self.fetch_spotify_canvas(logger, spotify_uri, title, artist);
            let dto = CachedArtworkDto {
                apple_animated_url: apple,
                spotify_canvas_url: canvas,
                static_cover_url: fallback_cover_url.map(|s| s.to_string()),
            };
            let _ = db.put_cached_artwork(track_key, &dto);
            dto
        };

        let (active_video_url, active_video_kind) = if priority == "apple_music_first" {
            if let Some(ref u) = art.apple_animated_url {
                (Some(u.clone()), Some("apple_music".to_string()))
            } else if let Some(ref u) = art.spotify_canvas_url {
                (Some(u.clone()), Some("spotify_canvas".to_string()))
            } else {
                (None, None)
            }
        } else if let Some(ref u) = art.spotify_canvas_url {
            (Some(u.clone()), Some("spotify_canvas".to_string()))
        } else if let Some(ref u) = art.apple_animated_url {
            (Some(u.clone()), Some("apple_music".to_string()))
        } else {
            (None, None)
        };

        ResolvedArtworkDto {
            active_video_url,
            active_video_kind,
            apple_animated_url: art.apple_animated_url,
            spotify_canvas_url: art.spotify_canvas_url,
            static_cover_url: art.static_cover_url,
        }
    }

    fn fetch_apple_animated(
        &self,
        db: &LibraryDb,
        logger: &DebugLogger,
        title: &str,
        artist: &str,
        album: &str,
    ) -> Option<String> {
        let url = format!(
            "https://artwork.boidu.dev/api/v1/artwork?s={}&a={}&al={}",
            urlencoding::encode(title),
            urlencoding::encode(artist),
            urlencoding::encode(album)
        );
        if let Ok(resp) = self.http.get(&url).send() {
            if resp.status().is_success() {
                if let Ok(json) = resp.json::<serde_json::Value>() {
                    if let Some(vid) = json
                        .get("animatedUrl")
                        .or_else(|| json.get("videoUrl"))
                        .or_else(|| json.get("url"))
                        .and_then(|v| v.as_str())
                    {
                        logger.log("INFO", "artwork", format!("Found Apple animated cover for '{title}'"));
                        return Some(vid.to_string());
                    }
                }
            }
        }

        // Secondary helper: cache Apple Music token from am-mint.binimum.org/token
        let _token = self.get_or_refresh_binimum_token(db, logger);
        None
    }

    fn get_or_refresh_binimum_token(&self, db: &LibraryDb, logger: &DebugLogger) -> Option<String> {
        if let Ok(Some(tok)) = db.get_cached_api_token("am_mint_binimum") {
            return Some(tok);
        }
        let resp = self
            .http
            .get("https://am-mint.binimum.org/token")
            .send()
            .ok()?;
        if !resp.status().is_success() {
            return None;
        }
        let json: serde_json::Value = resp.json().ok()?;
        let token = json.get("token").and_then(|v| v.as_str())?.to_string();
        let exp = json
            .get("expiresAt")
            .and_then(|v| v.as_i64())
            .unwrap_or_else(|| chrono::Utc::now().timestamp() + 3600);
        let _ = db.put_cached_api_token("am_mint_binimum", &token, exp);
        logger.log("INFO", "artwork", "Refreshed cached am-mint.binimum.org token");
        Some(token)
    }

    fn fetch_spotify_canvas(
        &self,
        logger: &DebugLogger,
        spotify_uri: Option<&str>,
        title: &str,
        artist: &str,
    ) -> Option<String> {
        let track_id = spotify_uri
            .and_then(|u| u.rsplit(':').next())
            .filter(|s| !s.is_empty());

        let url = if let Some(tid) = track_id {
            format!(
                "https://artwork.boidu.dev/api/v1/canvas?trackId={}",
                urlencoding::encode(tid)
            )
        } else {
            format!(
                "https://artwork.boidu.dev/api/v1/canvas?s={}&a={}",
                urlencoding::encode(title),
                urlencoding::encode(artist)
            )
        };

        let resp = self.http.get(&url).send().ok()?;
        if !resp.status().is_success() {
            return None;
        }
        let json: serde_json::Value = resp.json().ok()?;
        let canvas = json
            .get("canvasUrl")
            .or_else(|| json.get("url"))
            .and_then(|v| v.as_str())
            .map(|s| s.to_string());
        if canvas.is_some() {
            logger.log("INFO", "artwork", format!("Found Spotify Canvas for '{title}'"));
        }
        canvas
    }
}

impl Default for ArtworkResolver {
    fn default() -> Self {
        Self::new()
    }
}

/// Decodes looping animated cover / Spotify Canvas video frames to PNG bytes via ffmpeg,
/// halting immediately when Low-GPU / Background Game Mode is enabled.
pub struct AnimatedCoverDecoder {
    latest_png: Arc<Mutex<Option<Vec<u8>>>>,
    stop_flag: Arc<AtomicBool>,
    worker: Option<JoinHandle<()>>,
    active_url: Mutex<Option<String>>,
}

impl AnimatedCoverDecoder {
    pub fn new() -> Self {
        Self {
            latest_png: Arc::new(Mutex::new(None)),
            stop_flag: Arc::new(AtomicBool::new(false)),
            worker: None,
            active_url: Mutex::new(None),
        }
    }

    pub fn stop(&mut self) {
        self.stop_flag.store(true, Ordering::SeqCst);
        if let Some(j) = self.worker.take() {
            let _ = j.join();
        }
        *self.latest_png.lock().unwrap_or_else(|e| e.into_inner()) = None;
        *self.active_url.lock().unwrap_or_else(|e| e.into_inner()) = None;
    }

    pub fn start(&mut self, url: &str) {
        {
            let cur = self.active_url.lock().unwrap_or_else(|e| e.into_inner());
            if cur.as_deref() == Some(url) && self.worker.is_some() {
                return;
            }
        }
        self.stop();
        self.stop_flag.store(false, Ordering::SeqCst);
        *self.active_url.lock().unwrap_or_else(|e| e.into_inner()) = Some(url.to_string());

        let url_owned = url.to_string();
        let stop = Arc::clone(&self.stop_flag);
        let latest = Arc::clone(&self.latest_png);

        self.worker = Some(thread::spawn(move || {
            let w: u32 = 256;
            let h: u32 = 256;
            let frame_bytes = (w * h * 4) as usize;
            let mut buf = vec![0u8; frame_bytes];

            while !stop.load(Ordering::SeqCst) {
                let mut child: Child = match Command::new("ffmpeg")
                    .args([
                        "-loglevel",
                        "quiet",
                        "-stream_loop",
                        "-1",
                        "-i",
                        &url_owned,
                        "-vf",
                        "scale=256:256:force_original_aspect_ratio=increase,crop=256:256,fps=20",
                        "-f",
                        "rawvideo",
                        "-pix_fmt",
                        "rgba",
                        "-",
                    ])
                    .stdout(Stdio::piped())
                    .stderr(Stdio::null())
                    .spawn()
                {
                    Ok(c) => c,
                    Err(_) => break,
                };

                let Some(mut stdout) = child.stdout.take() else {
                    let _ = child.kill();
                    break;
                };

                while !stop.load(Ordering::SeqCst) {
                    if stdout.read_exact(&mut buf).is_err() {
                        break;
                    }
                    if let Some(img) = ImageBuffer::<Rgba<u8>, _>::from_raw(w, h, buf.clone()) {
                        let mut out = Cursor::new(Vec::new());
                        if img.write_to(&mut out, ImageFormat::Png).is_ok() {
                            *latest.lock().unwrap_or_else(|e| e.into_inner()) =
                                Some(out.into_inner());
                        }
                    }
                    thread::sleep(Duration::from_millis(45));
                }

                let _ = child.kill();
                let _ = child.wait();
                if stop.load(Ordering::SeqCst) {
                    break;
                }
                thread::sleep(Duration::from_millis(250));
            }
        }));
    }

    pub fn latest_frame_png(&self) -> Option<Vec<u8>> {
        self.latest_png
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
    }
}

impl Default for AnimatedCoverDecoder {
    fn default() -> Self {
        Self::new()
    }
}

impl Drop for AnimatedCoverDecoder {
    fn drop(&mut self) {
        self.stop();
    }
}
