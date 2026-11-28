use crate::db::{CachedArtworkDto, LibraryDb};
use crate::health::DebugLogger;
use reqwest::blocking::Client;
use serde::{Deserialize, Serialize};
use std::io::Read;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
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
        db: &Mutex<LibraryDb>,
        logger: &DebugLogger,
        track_key: &str,
        title: &str,
        artist: &str,
        album: &str,
        spotify_uri: Option<&str>,
        fallback_cover_url: Option<&str>,
        priority: &str,
    ) -> ResolvedArtworkDto {
        let cached = {
            let guard = db.lock().unwrap_or_else(|e| e.into_inner());
            guard
                .get_cached_artwork(track_key)
                .ok()
                .flatten()
                .filter(|c| {
                    let u = c.apple_animated_url.as_deref().unwrap_or("");
                    (c.apple_animated_url.is_some() || c.spotify_canvas_url.is_some())
                        && !u.contains("486x486")
                        && !u.contains("2160x2160")
                })
        };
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
                let guard = db.lock().unwrap_or_else(|e| e.into_inner());
                let _ = guard.put_cached_artwork(track_key, &dto);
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
        db: &Mutex<LibraryDb>,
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
                            .map(upgrade_static_cover_url);
                        let best_from_hls = json
                            .get("animated")
                            .or_else(|| json.get("animatedVertical"))
                            .and_then(|v| v.as_str())
                            .and_then(|m3u8| resolve_best_apple_mp4(&self.http, m3u8));
                        let vid = best_from_hls.or_else(|| {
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

    fn get_or_refresh_binimum_token(&self, db: &Mutex<LibraryDb>, logger: &DebugLogger) -> Option<String> {
        {
            let guard = db.lock().unwrap_or_else(|e| e.into_inner());
            if let Ok(Some(tok)) = guard.get_cached_api_token("am_mint_binimum") {
                return Some(tok);
            }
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
        {
            let guard = db.lock().unwrap_or_else(|e| e.into_inner());
            let _ = guard.put_cached_api_token("am_mint_binimum", &token, exp);
        }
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
#[derive(Clone)]
pub struct AnimatedFrameFeed {
    latest_png: Arc<Mutex<Option<Vec<u8>>>>,
    frame_seq: Arc<AtomicU64>,
    last_polled_seq: Arc<AtomicU64>,
}

impl AnimatedFrameFeed {
    /// Reads the latest decoded JPEG frame without touching `AnimatedCoverDecoder`'s mutex.
    pub fn poll(&self) -> Option<Vec<u8>> {
        let seq = self.frame_seq.load(Ordering::Acquire);
        if seq == 0 || seq == self.last_polled_seq.load(Ordering::Relaxed) {
            return None;
        }
        let frame = self
            .latest_png
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        if frame.is_some() {
            self.last_polled_seq.store(seq, Ordering::Relaxed);
        }
        frame
    }
}

pub struct AnimatedCoverDecoder {
    latest_png: Arc<Mutex<Option<Vec<u8>>>>,
    stop_flag: Arc<AtomicBool>,
    worker: Option<JoinHandle<()>>,
    active_url: Mutex<Option<String>>,
    active_quality: Mutex<String>,
    paused_target: Mutex<Option<(String, String)>>,
    frame_seq: Arc<AtomicU64>,
    last_polled_seq: Arc<AtomicU64>,
}

impl AnimatedCoverDecoder {
    pub fn new() -> Self {
        Self {
            latest_png: Arc::new(Mutex::new(None)),
            stop_flag: Arc::new(AtomicBool::new(false)),
            worker: None,
            active_url: Mutex::new(None),
            active_quality: Mutex::new("medium".to_string()),
            paused_target: Mutex::new(None),
            frame_seq: Arc::new(AtomicU64::new(0)),
            last_polled_seq: Arc::new(AtomicU64::new(0)),
        }
    }

    pub fn frame_feed(&self) -> AnimatedFrameFeed {
        AnimatedFrameFeed {
            latest_png: Arc::clone(&self.latest_png),
            frame_seq: Arc::clone(&self.frame_seq),
            last_polled_seq: Arc::clone(&self.last_polled_seq),
        }
    }

    pub fn active_url(&self) -> Option<String> {
        self.active_url
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
    }

    pub fn stop(&mut self) {
        self.stop_flag.store(true, Ordering::SeqCst);
        if let Some(j) = self.worker.take() {
            let _ = j.join();
        }
        *self.latest_png.lock().unwrap_or_else(|e| e.into_inner()) = None;
        *self.active_url.lock().unwrap_or_else(|e| e.into_inner()) = None;
        *self.paused_target.lock().unwrap_or_else(|e| e.into_inner()) = None;
        self.frame_seq.store(0, Ordering::Release);
        self.last_polled_seq.store(0, Ordering::Relaxed);
    }

    /// Stops decoding while remembering the active URL/quality so `resume()` can restart it.
    pub fn pause(&mut self) {
        let cur_url = self
            .active_url
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        let cur_q = self
            .active_quality
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        self.stop();
        if let Some(url) = cur_url {
            *self.paused_target.lock().unwrap_or_else(|e| e.into_inner()) = Some((url, cur_q));
        }
    }

    /// Restarts the previously paused animated cover if any.
    pub fn resume(&mut self, quality: &str, logger: &DebugLogger) {
        let target = self
            .paused_target
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .take();
        if let Some((url, _prev_q)) = target {
            self.start(&url, quality, logger);
        }
    }

    pub fn start(&mut self, url: &str, quality: &str, logger: &DebugLogger) {
        let norm_quality = match quality {
            "low" | "medium" | "high" => quality,
            _ => "medium",
        };
        *self.paused_target.lock().unwrap_or_else(|e| e.into_inner()) = None;
        {
            let cur_url = self.active_url.lock().unwrap_or_else(|e| e.into_inner());
            let cur_q = self.active_quality.lock().unwrap_or_else(|e| e.into_inner());
            if cur_url.as_deref() == Some(url)
                && cur_q.as_str() == norm_quality
                && self.worker.is_some()
            {
                return;
            }
        }
        self.stop();
        self.stop_flag.store(false, Ordering::SeqCst);
        *self.active_url.lock().unwrap_or_else(|e| e.into_inner()) = Some(url.to_string());
        *self.active_quality.lock().unwrap_or_else(|e| e.into_inner()) = norm_quality.to_string();

        let (vf_filter, q_val) = match norm_quality {
            "low" => (
                "scale=720:720:force_original_aspect_ratio=increase:flags=lanczos,crop=720:720,fps=24",
                "5",
            ),
            "high" => (
                "scale=1440:1440:force_original_aspect_ratio=increase:flags=lanczos,crop=1440:1440,fps=30",
                "1",
            ),
            _ => (
                "scale=1080:1080:force_original_aspect_ratio=increase:flags=lanczos,crop=1080:1080,fps=24",
                "2",
            ),
        };

        let url_owned = url.to_string();
        let vf_owned = vf_filter.to_string();
        let q_owned = q_val.to_string();
        let stop = Arc::clone(&self.stop_flag);
        let latest = Arc::clone(&self.latest_png);
        let frame_seq = Arc::clone(&self.frame_seq);
        let logger_owned = logger.clone();

        self.worker = Some(thread::spawn(move || {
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
                    "-re",
                    "-stream_loop",
                    "-1",
                    "-i",
                    &input_source,
                    "-vf",
                    &vf_owned,
                    "-c:v",
                    "mjpeg",
                    "-q:v",
                    &q_owned,
                    "-f",
                    "image2pipe",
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
                    Err(e) => {
                        logger_owned.log("WARN", "artwork", format!("ffmpeg not found on PATH: {e}"));
                        break;
                    }
                };

                let Some(mut stdout) = child.stdout.take() else {
                    let _ = child.kill();
                    break;
                };

                let mut stream_buf: Vec<u8> = Vec::with_capacity(256 * 1024);
                let mut chunk = [0u8; 64 * 1024];

                while !stop.load(Ordering::SeqCst) {
                    let n = match stdout.read(&mut chunk) {
                        Ok(0) | Err(_) => break,
                        Ok(n) => n,
                    };
                    stream_buf.extend_from_slice(&chunk[..n]);

                    // Extract complete JPEG frames delimited by SOI (FF D8) .. EOI (FF D9).
                    while let Some(soi) = find_marker(&stream_buf, [0xFF, 0xD8]) {
                        if soi > 0 {
                            stream_buf.drain(..soi);
                        }
                        if let Some(eoi_rel) = find_marker(&stream_buf[2..], [0xFF, 0xD9]) {
                            let end = 2 + eoi_rel + 2;
                            let frame = stream_buf[..end].to_vec();
                            stream_buf.drain(..end);
                            *latest.lock().unwrap_or_else(|e| e.into_inner()) = Some(frame);
                            frame_seq.fetch_add(1, Ordering::Release);
                        } else {
                            break;
                        }
                    }
                    if stream_buf.len() > 8 * 1024 * 1024 {
                        stream_buf.clear();
                    }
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
        self.frame_feed().poll()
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

/// Parses `#EXT-X-STREAM-INF` in an Apple Music master `.m3u8` and picks the highest
/// resolution + highest bitrate variant (1080p+ preferred). If the top 4K variant exceeds
/// ~22 MB (too heavy for smooth instant startup), steps down cleanly to the best 1080p/960p variant.
fn resolve_best_apple_mp4(http: &Client, master_m3u8_url: &str) -> Option<String> {
    if !master_m3u8_url.contains(".m3u8") {
        return None;
    }
    let master_text = http.get(master_m3u8_url).send().ok()?.text().ok()?;
    let mut candidates: Vec<(u64, u64, String)> = Vec::new();
    let lines: Vec<&str> = master_text.lines().map(|l| l.trim()).collect();
    for (i, line) in lines.iter().enumerate() {
        if !line.starts_with("#EXT-X-STREAM-INF:") {
            continue;
        }
        let mut width: u64 = 0;
        let mut height: u64 = 0;
        let mut bw: u64 = 0;
        for part in line.split(',') {
            if let Some(res) = part.strip_prefix("RESOLUTION=") {
                if let Some((w_s, h_s)) = res.split_once('x') {
                    width = w_s.parse().unwrap_or(0);
                    height = h_s.parse().unwrap_or(0);
                }
            } else if let Some(b_s) = part.strip_prefix("BANDWIDTH=") {
                bw = b_s.parse().unwrap_or(0);
            }
        }
        let max_dim = width.max(height);
        let is_avc = if line.contains("avc1") { 1u64 } else { 0u64 };
        let score = (max_dim << 34) | (is_avc << 32) | (bw & 0xFFFF_FFFF);
        if let Some(next_uri) = lines
            .get(i + 1)
            .copied()
            .filter(|u| !u.is_empty() && !u.starts_with('#'))
        {
            candidates.push((score, max_dim, resolve_relative_url(master_m3u8_url, next_uri)));
        }
    }
    candidates.sort_by(|a, b| b.0.cmp(&a.0));

    let mut fallback_mp4: Option<String> = None;
    for (_, max_dim, variant_url) in candidates {
        // Avoid tiny preview/thumbnail variants when checking fallback
        if max_dim > 0 && max_dim < 720 && fallback_mp4.is_some() {
            break;
        }
        let Ok(resp) = http.get(&variant_url).send() else { continue };
        let Ok(variant_text) = resp.text() else { continue };
        let mut mp4_url: Option<String> = None;
        for line in variant_text.lines().map(|l| l.trim()) {
            if let Some(rest) = line.strip_prefix("#EXT-X-MAP:URI=\"") {
                if let Some(rel) = rest.split('"').next() {
                    mp4_url = Some(resolve_relative_url(&variant_url, rel));
                    break;
                }
            }
            if !line.is_empty() && !line.starts_with('#') && line.contains(".mp4") {
                mp4_url = Some(resolve_relative_url(&variant_url, line));
                break;
            }
        }
        let Some(mp4) = mp4_url else { continue };
        if fallback_mp4.is_none() {
            fallback_mp4 = Some(mp4.clone());
        }
        // Step down from >20 MB variants (e.g., 62 MB 4K) to crisp 1080p MP4 (~10-18 MB)
        if let Ok(head) = http.head(&mp4).send() {
            let len = head
                .headers()
                .get(reqwest::header::CONTENT_LENGTH)
                .and_then(|v| v.to_str().ok())
                .and_then(|s| s.parse::<u64>().ok())
                .unwrap_or(0);
            if len == 0 || len <= 20 * 1024 * 1024 {
                return Some(mp4);
            }
        } else if max_dim <= 1080 {
            return Some(mp4);
        }
    }
    fallback_mp4
}

fn upgrade_static_cover_url(url: &str) -> String {
    url.replace("1200x1200bb.", "2400x2400bb.")
        .replace("1000x1000bb.", "2400x2400bb.")
        .replace("600x600bb.", "2400x2400bb.")
}

fn find_marker(haystack: &[u8], marker: [u8; 2]) -> Option<usize> {
    haystack.windows(2).position(|w| w == marker)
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
        .timeout(Duration::from_secs(45))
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
