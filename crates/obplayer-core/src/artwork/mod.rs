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
        let cached = db
            .get_cached_artwork(track_key)
            .ok()
            .flatten()
            .filter(|c| c.apple_animated_url.is_some() || c.spotify_canvas_url.is_some());
        let art = if let Some(c) = cached {
            c
        } else {
            let (apple, boidu_static) = self.fetch_apple_animated(db, logger, title, artist, album);
            let canvas = self.fetch_spotify_canvas(logger, spotify_uri, title, artist);
            let dto = CachedArtworkDto {
                apple_animated_url: apple,
                spotify_canvas_url: canvas,
                static_cover_url: boidu_static.or_else(|| fallback_cover_url.map(|s| s.to_string())),
            };
            if dto.apple_animated_url.is_some() || dto.spotify_canvas_url.is_some() {
                let _ = db.put_cached_artwork(track_key, &dto);
            }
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
    ) -> (Option<String>, Option<String>) {
        // Real BetterLyrics Artwork API root endpoint: https://artwork.boidu.dev/?s=...&a=...
        let urls = [
            format!(
                "https://artwork.boidu.dev/?s={}&a={}",
                urlencoding::encode(title),
                urlencoding::encode(artist),
            ),
            format!(
                "https://artwork.boidu.dev/?s={}&a={}&al={}",
                urlencoding::encode(title),
                urlencoding::encode(artist),
                urlencoding::encode(album)
            ),
        ];
        for url in urls {
            if let Ok(resp) = self.http.get(&url).send() {
                if resp.status().is_success() {
                    if let Ok(json) = resp.json::<serde_json::Value>() {
                        let vid = json
                            .get("videoUrl")
                            .or_else(|| json.get("videoUrlVertical"))
                            .or_else(|| json.get("animated"))
                            .or_else(|| json.get("animatedUrl"))
                            .and_then(|v| v.as_str())
                            .map(|s| s.to_string());
                        let static_url = json
                            .get("static")
                            .and_then(|v| v.as_str())
                            .map(|s| s.to_string());
                        if vid.is_some() {
                            logger.log("INFO", "artwork", format!("Found Apple animated cover for '{title}'"));
                            return (vid, static_url);
                        }
                    }
                }
            }
        }

        // Secondary helper: cache Apple Music token from am-mint.binimum.org/token
        let _token = self.get_or_refresh_binimum_token(db, logger);
        (None, None)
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
                "https://artwork.boidu.dev/canvas?id={}",
                urlencoding::encode(tid)
            )
        } else {
            format!(
                "https://artwork.boidu.dev/canvas?s={}&a={}",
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
            .get("videoUrl")
            .or_else(|| json.get("canvasUrl"))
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
            let w: u32 = 480;
            let h: u32 = 480;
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
                        "scale=480:480:force_original_aspect_ratio=increase,crop=480:480,fps=24",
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
                        let dyn_img = image::DynamicImage::ImageRgba8(img).into_rgb8();
                        let mut out = Cursor::new(Vec::new());
                        if dyn_img.write_to(&mut out, ImageFormat::Jpeg).is_ok() {
                            *latest.lock().unwrap_or_else(|e| e.into_inner()) =
                                Some(out.into_inner());
                        }
                    }
                    thread::sleep(Duration::from_millis(38));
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
