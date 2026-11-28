use crate::db::LibraryDb;
use crate::health::DebugLogger;
use reqwest::blocking::Client;
use serde::{Deserialize, Serialize};
use std::collections::VecDeque;
use std::sync::Mutex;
use std::time::{Duration, Instant};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LyricWord {
    pub start_ms: u64,
    pub end_ms: u64,
    pub text: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LyricLine {
    pub start_ms: u64,
    pub end_ms: u64,
    pub text: String,
    pub words: Vec<LyricWord>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LyricsDocument {
    pub provider: String,
    pub is_word_synced: bool,
    pub is_line_synced: bool,
    pub lines: Vec<LyricLine>,
}

pub struct LyricsWaterfall {
    http: Client,
    simpmusic_timestamps: Mutex<VecDeque<Instant>>,
}

impl LyricsWaterfall {
    pub fn new() -> Self {
        let http = Client::builder()
            .timeout(Duration::from_secs(10))
            .user_agent("ObPlayer/0.3")
            .build()
            .unwrap_or_else(|_| Client::new());
        Self {
            http,
            simpmusic_timestamps: Mutex::new(VecDeque::with_capacity(32)),
        }
    }

    /// Sliding-window rate limiter enforcing <= 28 requests per 60s for SimpMusic API (limit is 30/min).
    fn allow_simpmusic_request(&self) -> bool {
        let mut q = self
            .simpmusic_timestamps
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let now = Instant::now();
        while let Some(&front) = q.front() {
            if now.duration_since(front) > Duration::from_secs(60) {
                q.pop_front();
            } else {
                break;
            }
        }
        if q.len() >= 28 {
            false
        } else {
            q.push_back(now);
            true
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub fn fetch_or_cached(
        &self,
        db: &Mutex<LibraryDb>,
        logger: &DebugLogger,
        track_key: &str,
        title: &str,
        artist: &str,
        album: &str,
        duration_secs: f64,
        yt_video_id: Option<&str>,
    ) -> Option<LyricsDocument> {
        // 1. Check local SQLite lyrics_cache briefly (ignore empty docs)
        let cached_json = {
            let guard = db.lock().unwrap_or_else(|e| e.into_inner());
            guard.get_cached_lyrics(track_key).ok().flatten()
        };
        if let Some(cached_json) = cached_json {
            if let Ok(doc) = serde_json::from_str::<LyricsDocument>(&cached_json) {
                if !doc.lines.is_empty() {
                    return Some(doc);
                }
            }
        }

        // 2. Primary: BetterLyrics (word-by-word rich sync TTML)
        if let Some(doc) = self.fetch_better_lyrics(title, artist, album, duration_secs) {
            logger.log(
                "INFO",
                "lyrics",
                format!("BetterLyrics matched '{title}' ({} lines)", doc.lines.len()),
            );
            if let Ok(j) = serde_json::to_string(&doc) {
                let guard = db.lock().unwrap_or_else(|e| e.into_inner());
                let _ = guard.put_cached_lyrics(track_key, &j);
            }
            return Some(doc);
        }

        // 3. Primary: SimpMusic Lyrics API (rate-limited <= 30 req/min)
        if self.allow_simpmusic_request() {
            if let Some(doc) = self.fetch_simpmusic(title, artist, yt_video_id) {
                logger.log("INFO", "lyrics", format!("SimpMusic matched '{title}'"));
                if let Ok(j) = serde_json::to_string(&doc) {
                    let guard = db.lock().unwrap_or_else(|e| e.into_inner());
                    let _ = guard.put_cached_lyrics(track_key, &j);
                }
                return Some(doc);
            }
        } else {
            logger.log("WARN", "lyrics", "SimpMusic 30 req/min budget reached; falling back to LRCLIB");
        }

        // 4. Secondary: LRCLIB
        if let Some(doc) = self.fetch_lrclib(title, artist, album, duration_secs) {
            logger.log("INFO", "lyrics", format!("LRCLIB matched '{title}'"));
            if let Ok(j) = serde_json::to_string(&doc) {
                let guard = db.lock().unwrap_or_else(|e| e.into_inner());
                let _ = guard.put_cached_lyrics(track_key, &j);
            }
            return Some(doc);
        }

        logger.log("WARN", "lyrics", format!("No lyrics found for '{artist} - {title}'"));
        None
    }

    fn fetch_better_lyrics(
        &self,
        title: &str,
        artist: &str,
        album: &str,
        duration_secs: f64,
    ) -> Option<LyricsDocument> {
        let dur = duration_secs.round() as u64;
        // Try clean s+a first (boidu.dev caches by s+a without requiring X-API-Key), then full query
        let urls = [
            format!(
                "https://lyrics-api.boidu.dev/getLyrics?s={}&a={}",
                urlencoding::encode(title),
                urlencoding::encode(artist),
            ),
            format!(
                "https://lyrics-api.boidu.dev/getLyrics?s={}&a={}&al={}&d={}",
                urlencoding::encode(title),
                urlencoding::encode(artist),
                urlencoding::encode(album),
                dur
            ),
        ];
        for url in urls {
            let Ok(resp) = self.http.get(&url).send() else {
                continue;
            };
            if !resp.status().is_success() {
                continue;
            }
            let Ok(json) = resp.json::<serde_json::Value>() else {
                continue;
            };
            if let Some(ttml) = json.get("ttml").and_then(|v| v.as_str()) {
                let lines = parse_ttml_or_lrc(ttml);
                if !lines.is_empty() {
                    let is_word = lines.iter().any(|l| !l.words.is_empty());
                    return Some(LyricsDocument {
                        provider: "BetterLyrics".into(),
                        is_word_synced: is_word,
                        is_line_synced: true,
                        lines,
                    });
                }
            }
            if let Some(lrc) = json.get("lrc").and_then(|v| v.as_str()) {
                let lines = parse_lrc(lrc);
                if !lines.is_empty() {
                    let is_word = lines.iter().any(|l| !l.words.is_empty());
                    return Some(LyricsDocument {
                        provider: "BetterLyrics".into(),
                        is_word_synced: is_word,
                        is_line_synced: true,
                        lines,
                    });
                }
            }
        }
        None
    }

    fn fetch_simpmusic(
        &self,
        title: &str,
        artist: &str,
        yt_video_id: Option<&str>,
    ) -> Option<LyricsDocument> {
        let url = if let Some(vid) = yt_video_id.filter(|v| !v.is_empty()) {
            format!(
                "https://api-lyrics.simpmusic.org/v1/{}",
                urlencoding::encode(vid)
            )
        } else {
            let q = format!("{title} {artist}");
            format!(
                "https://api-lyrics.simpmusic.org/v1/search?q={}",
                urlencoding::encode(&q)
            )
        };
        let resp = self
            .http
            .get(&url)
            .header("User-Agent", "SimpMusic/1.0")
            .send()
            .ok()?;
        if !resp.status().is_success() {
            return None;
        }
        let json: serde_json::Value = resp.json().ok()?;
        let data = json
            .get("data")
            .and_then(|d| if d.is_array() { d.get(0) } else { Some(d) })
            .or_else(|| json.get(0))?;

        let rich = data
            .get("richSyncLyrics")
            .or_else(|| data.get("syncedLyrics"))
            .and_then(|v| v.as_str())
            .unwrap_or("");
        if !rich.is_empty() {
            let lines = parse_lrc(rich);
            if !lines.is_empty() {
                let is_word = lines.iter().any(|l| !l.words.is_empty());
                return Some(LyricsDocument {
                    provider: "SimpMusic".into(),
                    is_word_synced: is_word,
                    is_line_synced: true,
                    lines,
                });
            }
        }

        let plain = data.get("plainLyrics").and_then(|v| v.as_str()).unwrap_or("");
        if !plain.is_empty() {
            return Some(plain_text_doc("SimpMusic (Plain)", plain));
        }
        None
    }

    fn fetch_lrclib(
        &self,
        title: &str,
        artist: &str,
        album: &str,
        duration_secs: f64,
    ) -> Option<LyricsDocument> {
        let dur = duration_secs.round() as u64;
        let urls = [
            format!(
                "https://lrclib.net/api/get?track_name={}&artist_name={}&album_name={}&duration={}",
                urlencoding::encode(title),
                urlencoding::encode(artist),
                urlencoding::encode(album),
                dur
            ),
            format!(
                "https://lrclib.net/api/get?track_name={}&artist_name={}",
                urlencoding::encode(title),
                urlencoding::encode(artist),
            ),
        ];
        for url in urls {
            if let Ok(resp) = self.http.get(&url).send() {
                if resp.status().is_success() {
                    if let Ok(json) = resp.json::<serde_json::Value>() {
                        if let Some(doc) = parse_lrclib_item(&json) {
                            return Some(doc);
                        }
                    }
                }
            }
        }

        // Fallback to LRCLIB search
        let q = format!("{artist} {title}");
        let search_url = format!(
            "https://lrclib.net/api/search?q={}",
            urlencoding::encode(&q)
        );
        let resp = self.http.get(&search_url).send().ok()?;
        let arr: Vec<serde_json::Value> = resp.json().ok()?;
        for item in arr {
            if let Some(doc) = parse_lrclib_item(&item) {
                return Some(doc);
            }
        }
        None
    }
}

impl Default for LyricsWaterfall {
    fn default() -> Self {
        Self::new()
    }
}

fn parse_lrclib_item(json: &serde_json::Value) -> Option<LyricsDocument> {
    if let Some(synced) = json.get("syncedLyrics").and_then(|v| v.as_str()) {
        let lines = parse_lrc(synced);
        if !lines.is_empty() {
            let is_word = lines.iter().any(|l| !l.words.is_empty());
            return Some(LyricsDocument {
                provider: "LRCLIB".into(),
                is_word_synced: is_word,
                is_line_synced: true,
                lines,
            });
        }
    }
    if let Some(plain) = json.get("plainLyrics").and_then(|v| v.as_str()) {
        if !plain.trim().is_empty() {
            return Some(plain_text_doc("LRCLIB (Plain)", plain));
        }
    }
    None
}

fn plain_text_doc(provider: &str, text: &str) -> LyricsDocument {
    let lines = text
        .lines()
        .map(str::trim)
        .filter(|l| !l.is_empty())
        .enumerate()
        .map(|(i, l)| LyricLine {
            start_ms: (i as u64) * 3000,
            end_ms: ((i + 1) as u64) * 3000,
            text: l.to_string(),
            words: Vec::new(),
        })
        .collect();
    LyricsDocument {
        provider: provider.to_string(),
        is_word_synced: false,
        is_line_synced: false,
        lines,
    }
}

fn parse_ttml_or_lrc(raw: &str) -> Vec<LyricLine> {
    if raw.contains('<') && raw.contains("begin=") {
        // Basic TTML <p begin="00:12.340" end="00:15.100">...</p> extraction
        let mut out = Vec::new();
        for segment in raw.split("<p ").skip(1) {
            let begin = extract_attr(segment, "begin=\"").and_then(parse_timestamp_ms);
            let end = extract_attr(segment, "end=\"").and_then(parse_timestamp_ms);
            let body_start = segment.find('>').map(|i| i + 1).unwrap_or(0);
            let body_end = segment.find("</p>").unwrap_or(segment.len());
            let inner = &segment[body_start..body_end];
            let words = extract_ttml_spans(inner);
            let plain = strip_xml_tags(inner).trim().to_string();
            if let Some(s_ms) = begin {
                if !plain.is_empty() {
                    out.push(LyricLine {
                        start_ms: s_ms,
                        end_ms: end.unwrap_or(s_ms + 3500),
                        text: plain,
                        words,
                    });
                }
            }
        }
        if !out.is_empty() {
            return out;
        }
    }
    parse_lrc(raw)
}

fn extract_ttml_spans(inner: &str) -> Vec<LyricWord> {
    let mut words = Vec::new();
    for seg in inner.split("<span ").skip(1) {
        let begin = extract_attr(seg, "begin=\"").and_then(parse_timestamp_ms);
        let end = extract_attr(seg, "end=\"").and_then(parse_timestamp_ms);
        let b_start = seg.find('>').map(|i| i + 1).unwrap_or(0);
        let b_end = seg.find("</span>").unwrap_or(seg.len());
        let txt = strip_xml_tags(&seg[b_start..b_end]);
        if let Some(s) = begin {
            if !txt.is_empty() {
                words.push(LyricWord {
                    start_ms: s,
                    end_ms: end.unwrap_or(s + 350),
                    text: txt,
                });
            }
        }
    }
    words
}

fn extract_attr<'a>(s: &'a str, key: &str) -> Option<&'a str> {
    let idx = s.find(key)? + key.len();
    let end = s[idx..].find('"')?;
    Some(&s[idx..idx + end])
}

fn strip_xml_tags(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut in_tag = false;
    for c in s.chars() {
        match c {
            '<' => in_tag = true,
            '>' => in_tag = false,
            _ if !in_tag => out.push(c),
            _ => {}
        }
    }
    out
}

/// Parse standard `[mm:ss.xx]` LRC and enhanced `<mm:ss.xx>` word-by-word LRC.
pub fn parse_lrc(raw: &str) -> Vec<LyricLine> {
    let mut lines = Vec::new();
    for line in raw.lines() {
        let trimmed = line.trim();
        if !trimmed.starts_with('[') {
            continue;
        }
        let Some(close) = trimmed.find(']') else {
            continue;
        };
        let tag = &trimmed[1..close];
        let Some(start_ms) = parse_timestamp_ms(tag) else {
            continue;
        };
        let rest = trimmed[close + 1..].trim();
        if rest.is_empty() {
            continue;
        }

        let words = parse_enhanced_words(rest);
        let clean_text = if words.is_empty() {
            rest.to_string()
        } else {
            words.iter().map(|w| w.text.as_str()).collect::<Vec<_>>().join(" ")
        };

        lines.push(LyricLine {
            start_ms,
            end_ms: start_ms + 4000,
            text: clean_text,
            words,
        });
    }

    lines.sort_by_key(|l| l.start_ms);
    for i in 0..lines.len().saturating_sub(1) {
        let next_start = lines[i + 1].start_ms;
        if next_start > lines[i].start_ms {
            lines[i].end_ms = next_start;
        }
    }
    lines
}

fn parse_enhanced_words(rest: &str) -> Vec<LyricWord> {
    if !rest.contains('<') {
        return Vec::new();
    }
    let mut words = Vec::new();
    let mut cursor = rest;
    while let Some(open) = cursor.find('<') {
        let after_open = &cursor[open + 1..];
        let Some(close) = after_open.find('>') else {
            break;
        };
        let ts = &after_open[..close];
        let tail = &after_open[close + 1..];
        let next_open = tail.find('<').unwrap_or(tail.len());
        let word_txt = tail[..next_open].trim();
        if let Some(ms) = parse_timestamp_ms(ts) {
            if !word_txt.is_empty() {
                words.push(LyricWord {
                    start_ms: ms,
                    end_ms: ms + 400,
                    text: word_txt.to_string(),
                });
            }
        }
        cursor = &tail[next_open..];
    }
    for i in 0..words.len().saturating_sub(1) {
        let next = words[i + 1].start_ms;
        if next > words[i].start_ms {
            words[i].end_ms = next;
        }
    }
    words
}

fn parse_timestamp_ms(tag: &str) -> Option<u64> {
    let clean = tag.trim().trim_end_matches('s');
    let parts: Vec<&str> = clean.split(':').collect();
    match parts.len() {
        // Bare seconds e.g. TTML begin="11.051"
        1 => {
            let secs: f64 = parts[0].parse().ok()?;
            Some((secs * 1000.0).round() as u64)
        }
        2 => {
            let mins: u64 = parts[0].parse().ok()?;
            let secs: f64 = parts[1].parse().ok()?;
            Some(mins * 60_000 + (secs * 1000.0).round() as u64)
        }
        3 => {
            let hrs: u64 = parts[0].parse().ok()?;
            let mins: u64 = parts[1].parse().ok()?;
            let secs: f64 = parts[2].parse().ok()?;
            Some(hrs * 3_600_000 + mins * 60_000 + (secs * 1000.0).round() as u64)
        }
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_standard_and_enhanced_lrc() {
        let raw = "[00:10.50] <00:10.50>Hello <00:11.00>world\n[00:14.00] Second line";
        let lines = parse_lrc(raw);
        assert_eq!(lines.len(), 2);
        assert_eq!(lines[0].start_ms, 10500);
        assert_eq!(lines[0].end_ms, 14000);
        assert_eq!(lines[0].words.len(), 2);
        assert_eq!(lines[0].words[1].text, "world");
        assert_eq!(lines[0].words[0].end_ms, 11000);
        assert_eq!(lines[1].text, "Second line");
    }

    #[test]
    fn parses_betterlyrics_ttml_word_sync() {
        let ttml = r#"<tt xmlns="http://www.w3.org/ns/ttml"><body dur="6:01.025"><div><p begin="11.051" end="18.705"><span begin="11.051" end="11.207">Thought</span> <span begin="11.207" end="11.391">I</span></p></div></body></tt>"#;
        let lines = parse_ttml_or_lrc(ttml);
        assert_eq!(lines.len(), 1);
        assert_eq!(lines[0].start_ms, 11051);
        assert_eq!(lines[0].end_ms, 18705);
        assert_eq!(lines[0].words.len(), 2);
        assert_eq!(lines[0].words[0].text, "Thought");
        assert_eq!(lines[0].words[1].text, "I");
    }

    #[test]
    fn simpmusic_rate_limiter_caps_at_28() {
        let wf = LyricsWaterfall::new();
        for _ in 0..28 {
            assert!(wf.allow_simpmusic_request());
        }
        assert!(!wf.allow_simpmusic_request());
    }
}
