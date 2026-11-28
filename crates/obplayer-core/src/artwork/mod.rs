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
                        let static_url = json
                            .get("static")
                            .and_then(|v| v.as_str())
                            .map(|s| s.to_string());
                        let compact_from_hls = json
                            .get("animated")
                            .or_else(|| json.get("animatedVertical"))
                            .and_then(|v| v.as_str())
                            .and_then(|m3u8| resolve_compact_apple_mp4(&self.http, m3u8));
                        let vid = compact_from_hls.or_else(|| {
                            json.get("videoUrl")
                                .or_else(|| json.get("videoUrlVertical"))
                                .or_else(|| json.get("animated"))
                                .or_else(|| json.get("animatedUrl"))
                                .and_then(|v| v.as_str())
                                .map(|s| s.to_string())
                        });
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

            let input_source = if url_owned.starts_with("http://") || url_owned.starts_with("https://") {
                download_cached_video(&url_owned, &stop)
                    .map(|p| p.to_string_lossy().into_owned())
                    .unwrap_or_else(|| url_owned.clone())
            } else {
                url_owned.clone()
            };

            while !stop.load(Ordering::SeqCst) {
                let mut cmd = Command::new("ffmpeg");
                cmd.args([
                    "-loglevel",
                    "quiet",
                    "-stream_loop",
                    "-1",
                    "-i",
                    &input_source,
                    "-vf",
                    "scale=480:480:force_original_aspect_ratio=increase,crop=480:480,fps=24",
                    "-f",
                    "rawvideo",
                    "-pix_fmt",
                    "rgba",
                    "-",
                ])
                .stdout(Stdio::piped())
                .stderr(Stdio::null());
                #[cfg(target_os = "windows")]
                {
                    use std::os::windows::process::CommandExt;
                    cmd.creation_flags(0x08000000);
                }
                let mut child: Child = match cmd.spawn() {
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

/// Resolves an Apple Music master `.m3u8` URL to a compact standalone `.mp4` variant
/// (~1–4 MB, e.g. 486x486 or 768x768 AVC) instead of streaming a 60+ MB 4K MP4.
fn resolve_compact_apple_mp4(http: &Client, master_m3u8_url: &str) -> Option<String> {
    if !master_m3u8_url.contains(".m3u8") {
        return None;
    }
    let master_text = http.get(master_m3u8_url).send().ok()?.text().ok()?;
    let mut best_url: Option<(i32, String)> = None;
    let lines: Vec<&str> = master_text.lines().map(|l| l.trim()).collect();
    for (i, line) in lines.iter().enumerate() {
        if !line.starts_with("#EXT-X-STREAM-INF:") {
            continue;
        }
        let is_avc = line.contains("avc1");
        let score = if line.contains("RESOLUTION=486x486") && is_avc {
            100
        } else if line.contains("RESOLUTION=768x768") && is_avc {
            90
        } else if (line.contains("RESOLUTION=456x456") || line.contains("RESOLUTION=408x408")) && is_avc {
            80
        } else if is_avc {
            50
        } else {
            10
        };
        if let Some(next_uri) = lines.get(i + 1).copied().filter(|u| !u.is_empty() && !u.starts_with('#')) {
            if best_url.as_ref().map(|(s, _)| score > *s).unwrap_or(true) {
                best_url = Some((score, resolve_relative_url(master_m3u8_url, next_uri)));
            }
        }
    }
    let (_, variant_url) = best_url?;
    let variant_text = http.get(&variant_url).send().ok()?.text().ok()?;
    for line in variant_text.lines().map(|l| l.trim()) {
        if let Some(rest) = line.strip_prefix("#EXT-X-MAP:URI=\"") {
            if let Some(rel) = rest.split('"').next() {
                return Some(resolve_relative_url(&variant_url, rel));
            }
        }
        if !line.is_empty() && !line.starts_with('#') && line.contains(".mp4") {
            return Some(resolve_relative_url(&variant_url, line));
        }
    }
    None
}

fn resolve_relative_url(base_url: &str, uri: &str) -> String {
    if uri.starts_with("http://") || uri.starts_with("https://") {
        return uri.to_string();
    }
    match base_url.rsplit_once('/') {
        Some((dir, _)) => format!("{dir}/{}", uri.trim_start_matches('/')),
        None => uri.to_string(),
    }
}

/// Downloads an animated cover `.mp4` once into `%TEMP%/obplayer_anim_cache` so
/// ffmpeg's `-stream_loop -1` reads a local seekable file with instant startup.
fn download_cached_video(url: &str, stop: &AtomicBool) -> Option<std::path::PathBuf> {
    let dir = std::env::temp_dir().join("obplayer_anim_cache");
    let _ = std::fs::create_dir_all(&dir);
    let mut hash: u64 = 0xcbf29ce484222325;
    for b in url.as_bytes() {
        hash ^= *b as u64;
        hash = hash.wrapping_mul(0x100000001b3);
    }
    let final_path = dir.join(format!("{hash:016x}.mp4"));
    if let Ok(meta) = std::fs::metadata(&final_path) {
        if meta.len() > 16_384 {
            return Some(final_path);
        }
    }
    let client = Client::builder()
        .timeout(Duration::from_secs(20))
        .user_agent("ObPlayer/0.3")
        .build()
        .ok()?;
    let mut resp = client.get(url).send().ok()?;
    if !resp.status().is_success() {
        return None;
    }
    let part_path = dir.join(format!("{hash:016x}.part"));
    let mut file = std::fs::File::create(&part_path).ok()?;
    let mut chunk = [0u8; 32 * 1024];
    loop {
        if stop.load(Ordering::SeqCst) {
            drop(file);
            let _ = std::fs::remove_file(&part_path);
            return None;
        }
        match resp.read(&mut chunk) {
            Ok(0) => break,
            Ok(n) => {
                if std::io::Write::write_all(&mut file, &chunk[..n]).is_err() {
                    drop(file);
                    let _ = std::fs::remove_file(&part_path);
                    return None;
                }
            }
            Err(_) => {
                drop(file);
                let _ = std::fs::remove_file(&part_path);
                return None;
            }
        }
    }
    drop(file);
    let _ = std::fs::rename(&part_path, &final_path);
    Some(final_path)
}
