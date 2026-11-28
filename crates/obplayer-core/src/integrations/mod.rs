use crate::db::DesktopSettingsDto;
use crate::health::DebugLogger;
use md5::{Digest, Md5};
use reqwest::blocking::Client;
use std::collections::BTreeMap;
use std::fs::OpenOptions;
use std::io::{Read, Write};
use std::time::Duration;

pub struct SocialIntegrations {
    http: Client,
}

impl SocialIntegrations {
    pub fn new() -> Self {
        let http = Client::builder()
            .timeout(Duration::from_secs(8))
            .user_agent("ObPlayer/0.4")
            .build()
            .unwrap_or_else(|_| Client::new());
        Self { http }
    }

    #[allow(clippy::too_many_arguments)]
    pub fn update_now_playing(
        &self,
        settings: &DesktopSettingsDto,
        logger: &DebugLogger,
        title: &str,
        artist: &str,
        album: &str,
        duration_secs: f64,
        is_playing: bool,
    ) {
        if settings.discord_rpc_enabled {
            if let Err(e) = send_discord_presence(
                &settings.discord_app_id,
                title,
                artist,
                album,
                duration_secs,
                is_playing,
            ) {
                logger.log("WARN", "discord", format!("Discord RPC skipped: {e}"));
            }
        }

        if is_playing && settings.listenbrainz_enabled && !settings.listenbrainz_token.is_empty() {
            if let Err(e) = submit_listenbrainz(
                &self.http,
                &settings.listenbrainz_token,
                "playing_now",
                title,
                artist,
                album,
                None,
            ) {
                logger.log("WARN", "listenbrainz", format!("NowPlaying failed: {e}"));
            }
        }

        if is_playing
            && settings.lastfm_enabled
            && !settings.lastfm_api_key.is_empty()
            && !settings.lastfm_api_secret.is_empty()
            && !settings.lastfm_session_key.is_empty()
        {
            if let Err(e) = submit_lastfm_now_playing(
                &self.http,
                &settings.lastfm_api_key,
                &settings.lastfm_api_secret,
                &settings.lastfm_session_key,
                title,
                artist,
                album,
            ) {
                logger.log("WARN", "lastfm", format!("NowPlaying failed: {e}"));
            }
        }
    }

    pub fn scrobble_track(
        &self,
        settings: &DesktopSettingsDto,
        logger: &DebugLogger,
        title: &str,
        artist: &str,
        album: &str,
    ) {
        let now_ts = chrono::Utc::now().timestamp();
        if settings.listenbrainz_enabled && !settings.listenbrainz_token.is_empty() {
            match submit_listenbrainz(
                &self.http,
                &settings.listenbrainz_token,
                "single",
                title,
                artist,
                album,
                Some(now_ts),
            ) {
                Ok(_) => logger.log("INFO", "listenbrainz", format!("Scrobbled '{artist} - {title}'")),
                Err(e) => logger.log("WARN", "listenbrainz", format!("Scrobble failed: {e}")),
            }
        }

        if settings.lastfm_enabled
            && !settings.lastfm_api_key.is_empty()
            && !settings.lastfm_api_secret.is_empty()
            && !settings.lastfm_session_key.is_empty()
        {
            match submit_lastfm_scrobble(
                &self.http,
                &settings.lastfm_api_key,
                &settings.lastfm_api_secret,
                &settings.lastfm_session_key,
                title,
                artist,
                album,
                now_ts,
            ) {
                Ok(_) => logger.log("INFO", "lastfm", format!("Scrobbled '{artist} - {title}'")),
                Err(e) => logger.log("WARN", "lastfm", format!("Scrobble failed: {e}")),
            }
        }
    }
}

impl Default for SocialIntegrations {
    fn default() -> Self {
        Self::new()
    }
}

/// Sends a Discord Rich Presence activity frame over the local Discord IPC named pipe.
fn send_discord_presence(
    app_id: &str,
    title: &str,
    artist: &str,
    album: &str,
    duration_secs: f64,
    is_playing: bool,
) -> std::result::Result<(), String> {
    let mut pipe = None;
    for i in 0..10 {
        let path = format!(r"\\?\pipe\discord-ipc-{i}");
        if let Ok(f) = OpenOptions::new().read(true).write(true).open(&path) {
            pipe = Some(f);
            break;
        }
    }
    let mut file = pipe.ok_or_else(|| "Discord desktop client pipe not found".to_string())?;

    // Opcode 0: Handshake
    let handshake = serde_json::json!({
        "v": 1,
        "client_id": app_id,
    })
    .to_string();
    write_discord_frame(&mut file, 0, handshake.as_bytes()).map_err(|e| e.to_string())?;
    let mut tmp = [0u8; 512];
    let _ = file.read(&mut tmp);

    // Opcode 1: SET_ACTIVITY
    let now = chrono::Utc::now().timestamp();
    let end = now + (duration_secs.max(1.0).round() as i64);
    let activity = if is_playing {
        serde_json::json!({
            "details": title,
            "state": format!("{artist} — {album}"),
            "timestamps": { "start": now, "end": end },
            "assets": { "large_text": "ObPlayer" }
        })
    } else {
        serde_json::json!({
            "details": title,
            "state": format!("{artist} (Paused)"),
            "assets": { "large_text": "ObPlayer" }
        })
    };

    let payload = serde_json::json!({
        "cmd": "SET_ACTIVITY",
        "args": {
            "pid": std::process::id(),
            "activity": activity,
        },
        "nonce": format!("{now}")
    })
    .to_string();

    write_discord_frame(&mut file, 1, payload.as_bytes()).map_err(|e| e.to_string())?;
    Ok(())
}

fn write_discord_frame(file: &mut std::fs::File, opcode: u32, data: &[u8]) -> std::io::Result<()> {
    let mut header = [0u8; 8];
    header[0..4].copy_from_slice(&opcode.to_le_bytes());
    header[4..8].copy_from_slice(&(data.len() as u32).to_le_bytes());
    file.write_all(&header)?;
    file.write_all(data)?;
    file.flush()
}

fn submit_listenbrainz(
    http: &Client,
    token: &str,
    listen_type: &str,
    title: &str,
    artist: &str,
    album: &str,
    listened_at: Option<i64>,
) -> std::result::Result<(), String> {
    let mut entry = serde_json::json!({
        "track_metadata": {
            "artist_name": artist,
            "track_name": title,
            "release_name": album,
            "additional_info": { "media_player": "ObPlayer" }
        }
    });
    if let Some(ts) = listened_at {
        entry["listened_at"] = serde_json::json!(ts);
    }
    let body = serde_json::json!({
        "listen_type": listen_type,
        "payload": [entry]
    });
    let resp = http
        .post("https://api.listenbrainz.org/1/submit-listens")
        .header("Authorization", format!("Token {token}"))
        .json(&body)
        .send()
        .map_err(|e| e.to_string())?;
    if !resp.status().is_success() {
        return Err(format!("HTTP {}", resp.status()));
    }
    Ok(())
}

fn lastfm_signature(params: &BTreeMap<&str, String>, secret: &str) -> String {
    let mut raw = String::new();
    for (k, v) in params {
        raw.push_str(k);
        raw.push_str(v);
    }
    raw.push_str(secret);
    let digest = Md5::digest(raw.as_bytes());
    format!("{digest:x}")
}

fn submit_lastfm_now_playing(
    http: &Client,
    api_key: &str,
    secret: &str,
    sk: &str,
    title: &str,
    artist: &str,
    album: &str,
) -> std::result::Result<(), String> {
    let mut params = BTreeMap::new();
    params.insert("album", album.to_string());
    params.insert("api_key", api_key.to_string());
    params.insert("artist", artist.to_string());
    params.insert("method", "track.updateNowPlaying".to_string());
    params.insert("sk", sk.to_string());
    params.insert("track", title.to_string());
    let sig = lastfm_signature(&params, secret);
    params.insert("api_sig", sig);
    params.insert("format", "json".to_string());

    let form: Vec<(&str, String)> = params.into_iter().collect();
    let resp = http
        .post("https://ws.audioscrobbler.com/2.0/")
        .form(&form)
        .send()
        .map_err(|e| e.to_string())?;
    if !resp.status().is_success() {
        return Err(format!("HTTP {}", resp.status()));
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn submit_lastfm_scrobble(
    http: &Client,
    api_key: &str,
    secret: &str,
    sk: &str,
    title: &str,
    artist: &str,
    album: &str,
    timestamp: i64,
) -> std::result::Result<(), String> {
    let mut params = BTreeMap::new();
    params.insert("album", album.to_string());
    params.insert("api_key", api_key.to_string());
    params.insert("artist", artist.to_string());
    params.insert("method", "track.scrobble".to_string());
    params.insert("sk", sk.to_string());
    params.insert("timestamp", timestamp.to_string());
    params.insert("track", title.to_string());
    let sig = lastfm_signature(&params, secret);
    params.insert("api_sig", sig);
    params.insert("format", "json".to_string());

    let form: Vec<(&str, String)> = params.into_iter().collect();
    let resp = http
        .post("https://ws.audioscrobbler.com/2.0/")
        .form(&form)
        .send()
        .map_err(|e| e.to_string())?;
    if !resp.status().is_success() {
        return Err(format!("HTTP {}", resp.status()));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lastfm_md5_signature_is_deterministic() {
        let mut p = BTreeMap::new();
        p.insert("api_key", "key123".into());
        p.insert("method", "track.scrobble".into());
        let s1 = lastfm_signature(&p, "sec");
        let s2 = lastfm_signature(&p, "sec");
        assert_eq!(s1, s2);
        assert_eq!(s1.len(), 32);
    }
}
