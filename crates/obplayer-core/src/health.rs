use reqwest::blocking::Client;
use serde::{Deserialize, Serialize};
use std::collections::VecDeque;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DebugLogEntry {
    pub timestamp: String,
    pub level: String,
    pub component: String,
    pub message: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ApiHealthItem {
    pub name: String,
    pub url: String,
    pub online: bool,
    pub latency_ms: u64,
    pub status_code: Option<u16>,
    pub detail: Option<String>,
}

#[derive(Clone)]
pub struct DebugLogger {
    entries: Arc<Mutex<VecDeque<DebugLogEntry>>>,
    max_entries: usize,
}

impl DebugLogger {
    pub fn new(max_entries: usize) -> Self {
        Self {
            entries: Arc::new(Mutex::new(VecDeque::with_capacity(max_entries))),
            max_entries,
        }
    }

    pub fn log(&self, level: &str, component: &str, message: impl Into<String>) {
        let mut guard = self.entries.lock().unwrap_or_else(|e| e.into_inner());
        if guard.len() >= self.max_entries {
            guard.pop_front();
        }
        guard.push_back(DebugLogEntry {
            timestamp: chrono::Local::now().format("%H:%M:%S").to_string(),
            level: level.to_string(),
            component: component.to_string(),
            message: message.into(),
        });
    }

    pub fn snapshot(&self) -> Vec<DebugLogEntry> {
        let guard = self.entries.lock().unwrap_or_else(|e| e.into_inner());
        guard.iter().cloned().collect()
    }

    pub fn clear(&self) {
        let mut guard = self.entries.lock().unwrap_or_else(|e| e.into_inner());
        guard.clear();
    }
}

impl Default for DebugLogger {
    fn default() -> Self {
        Self::new(250)
    }
}

pub fn check_all_apis(hifi_urls: &[String]) -> Vec<ApiHealthItem> {
    let client = Client::builder()
        .timeout(Duration::from_secs(5))
        .user_agent("ObPlayer/0.3")
        .build()
        .unwrap_or_else(|_| Client::new());

    let mut targets: Vec<(String, String)> = hifi_urls
        .iter()
        .enumerate()
        .map(|(i, u)| (format!("HiFi Instance #{}", i + 1), u.clone()))
        .collect();

    targets.extend([
        (
            "YouTube Music InnerTube".to_string(),
            "https://music.youtube.com".to_string(),
        ),
        ("LRCLIB Lyrics".to_string(), "https://lrclib.net/api/get?track_name=test&artist_name=test".to_string()),
        (
            "SimpMusic Lyrics".to_string(),
            "https://api-lyrics.simpmusic.org".to_string(),
        ),
        (
            "Artwork API (boidu.dev)".to_string(),
            "https://artwork.boidu.dev/health".to_string(),
        ),
        (
            "Apple Music Token (binimum)".to_string(),
            "https://am-mint.binimum.org/token".to_string(),
        ),
        (
            "SponsorBlock".to_string(),
            "https://sponsor.ajay.app/api/skipSegments?videoID=dQw4w9WgXcQ".to_string(),
        ),
    ]);

    std::thread::scope(|s| {
        let handles: Vec<_> = targets
            .into_iter()
            .map(|(name, url)| {
                let c = &client;
                s.spawn(move || probe_one(c, &name, &url))
            })
            .collect();
        handles
            .into_iter()
            .filter_map(|h| h.join().ok())
            .collect()
    })
}

fn probe_one(client: &Client, name: &str, url: &str) -> ApiHealthItem {
    let start = Instant::now();
    match client.get(url).send() {
        Ok(resp) => {
            let ms = start.elapsed().as_millis() as u64;
            let code = resp.status().as_u16();
            // 2xx, 3xx, or 404 (on root/test probe) indicates the API server is reachable
            let online = code < 500;
            ApiHealthItem {
                name: name.to_string(),
                url: url.to_string(),
                online,
                latency_ms: ms,
                status_code: Some(code),
                detail: None,
            }
        }
        Err(e) => ApiHealthItem {
            name: name.to_string(),
            url: url.to_string(),
            online: false,
            latency_ms: start.elapsed().as_millis() as u64,
            status_code: None,
            detail: Some(e.to_string()),
        },
    }
}
