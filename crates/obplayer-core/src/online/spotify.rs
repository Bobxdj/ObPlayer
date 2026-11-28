use crate::audio::ReplayGainInfo;
use crate::db::{LibraryDb, TrackDto};
use crate::error::{ObError, Result};
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use rand::RngCore;
use reqwest::blocking::Client;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::io::{BufRead, BufReader, Write};
use std::net::TcpListener;
use std::time::Duration;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SpotifySyncReport {
    pub liked_songs: usize,
    pub playlists: usize,
    pub saved_albums: usize,
}

pub struct SpotifyClient {
    http: Client,
}

impl SpotifyClient {
    pub fn new() -> Self {
        let http = Client::builder()
            .timeout(Duration::from_secs(15))
            .user_agent("ObPlayer/0.2")
            .build()
            .unwrap_or_else(|_| Client::new());
        Self { http }
    }

    /// Generate PKCE verifier + challenge and listen on 127.0.0.1:43821/callback for the OAuth code.
    pub fn start_pkce_auth(
        &self,
        db: &LibraryDb,
        client_id: &str,
        redirect_uri: &str,
    ) -> Result<String> {
        let mut raw = [0u8; 32];
        rand::thread_rng().fill_bytes(&mut raw);
        let verifier = URL_SAFE_NO_PAD.encode(raw);
        let challenge = URL_SAFE_NO_PAD.encode(Sha256::digest(verifier.as_bytes()));

        let scopes = "user-library-read playlist-read-private playlist-read-collaborative user-follow-read";
        let auth_url = format!(
            "https://accounts.spotify.com/authorize?client_id={}&response_type=code&redirect_uri={}&code_challenge_method=S256&code_challenge={}&scope={}",
            urlencoding::encode(client_id),
            urlencoding::encode(redirect_uri),
            urlencoding::encode(&challenge),
            urlencoding::encode(scopes),
        );

        // Open system browser on Windows
        #[cfg(target_os = "windows")]
        let _ = std::process::Command::new("cmd")
            .args(["/C", "start", "", &auth_url])
            .spawn();

        let listener = TcpListener::bind("127.0.0.1:43821")
            .map_err(|e| ObError::Io(std::io::Error::other(format!("Callback bind failed: {e}"))))?;
        listener.set_nonblocking(false).ok();

        let (mut stream, _) = listener.accept()?;
        let mut reader = BufReader::new(&stream);
        let mut first_line = String::new();
        reader.read_line(&mut first_line)?;

        let code = first_line
            .split_whitespace()
            .nth(1)
            .and_then(|path| path.split("code=").nth(1))
            .and_then(|q| q.split('&').next())
            .ok_or_else(|| ObError::InvalidArg("No OAuth code in Spotify callback".into()))?
            .to_string();

        let html = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n<html><body style='background:#070709;color:#f4f5f8;font-family:sans-serif;text-align:center;padding-top:60px'><h2>ObPlayer connected to Spotify!</h2><p>You can close this tab and return to ObPlayer.</p></body></html>";
        let _ = stream.write_all(html.as_bytes());

        // Exchange code for access token
        let resp = self
            .http
            .post("https://accounts.spotify.com/api/token")
            .form(&[
                ("client_id", client_id),
                ("grant_type", "authorization_code"),
                ("code", code.as_str()),
                ("redirect_uri", redirect_uri),
                ("code_verifier", verifier.as_str()),
            ])
            .send()
            .map_err(|e| ObError::Io(std::io::Error::other(e.to_string())))?;

        let json: serde_json::Value = resp
            .json()
            .map_err(|e| ObError::Io(std::io::Error::other(e.to_string())))?;
        let access = json
            .get("access_token")
            .and_then(|v| v.as_str())
            .ok_or_else(|| ObError::InvalidArg("Spotify token exchange failed".into()))?;
        let refresh = json.get("refresh_token").and_then(|v| v.as_str());
        let expires_in = json.get("expires_in").and_then(|v| v.as_i64()).unwrap_or(3600);
        let expires_at = chrono::Utc::now().timestamp() + expires_in;

        db.save_oauth_token("spotify", access, refresh, expires_at)?;
        Ok("Connected to Spotify".to_string())
    }

    /// Sync Liked Songs and Playlists using the stored Spotify OAuth token.
    pub fn sync_library(&self, db: &LibraryDb) -> Result<SpotifySyncReport> {
        let (token, _, _) = db
            .load_oauth_token("spotify")?
            .ok_or_else(|| ObError::InvalidArg("Spotify not connected".into()))?;

        let mut liked_count = 0usize;
        let mut liked_ids = Vec::new();
        let mut next_url = Some("https://api.spotify.com/v1/me/tracks?limit=50".to_string());

        while let Some(url) = next_url {
            let resp = self
                .http
                .get(&url)
                .bearer_auth(&token)
                .send()
                .map_err(|e| ObError::Io(std::io::Error::other(e.to_string())))?;
            if !resp.status().is_success() {
                break;
            }
            let json: serde_json::Value = resp
                .json()
                .map_err(|e| ObError::Io(std::io::Error::other(e.to_string())))?;
            if let Some(items) = json.get("items").and_then(|v| v.as_array()) {
                for item in items {
                    if let Some(t) = item.get("track").and_then(parse_spotify_track) {
                        if let Ok(id) = db.upsert_track(&t, 0) {
                            liked_ids.push(id);
                            liked_count += 1;
                        }
                    }
                }
            }
            next_url = json
                .get("next")
                .and_then(|v| v.as_str())
                .map(|s| s.to_string());
            if liked_count >= 500 {
                break;
            }
        }

        if !liked_ids.is_empty() {
            let pid = db.upsert_playlist("Spotify Liked Songs", "spotify", Some("spotify:liked"))?;
            db.set_playlist_tracks(pid, &liked_ids)?;
        }

        // Sync user playlists
        let mut pl_count = 0usize;
        if let Ok(resp) = self
            .http
            .get("https://api.spotify.com/v1/me/playlists?limit=30")
            .bearer_auth(&token)
            .send()
        {
            if let Ok(json) = resp.json::<serde_json::Value>() {
                if let Some(items) = json.get("items").and_then(|v| v.as_array()) {
                    for pl in items {
                        let Some(pl_id) = pl.get("id").and_then(|v| v.as_str()) else {
                            continue;
                        };
                        let pl_name = pl
                            .get("name")
                            .and_then(|v| v.as_str())
                            .unwrap_or("Spotify Playlist");
                        if let Ok(local_pid) =
                            db.upsert_playlist(pl_name, "spotify", Some(&format!("spotify:pl:{pl_id}")))
                        {
                            let tids = self.fetch_playlist_tracks(db, &token, pl_id);
                            let _ = db.set_playlist_tracks(local_pid, &tids);
                            pl_count += 1;
                        }
                    }
                }
            }
        }

        // Sync user saved albums
        let mut album_count = 0usize;
        if let Ok(resp) = self
            .http
            .get("https://api.spotify.com/v1/me/albums?limit=50")
            .bearer_auth(&token)
            .send()
        {
            if let Ok(json) = resp.json::<serde_json::Value>() {
                if let Some(items) = json.get("items").and_then(|v| v.as_array()) {
                    for item in items {
                        let Some(album_obj) = item.get("album") else {
                            continue;
                        };
                        let album_name = album_obj
                            .get("name")
                            .and_then(|v| v.as_str())
                            .unwrap_or("Saved Album");
                        let cover = album_obj
                            .get("images")
                            .and_then(|i| i.get(0))
                            .and_then(|i| i.get("url"))
                            .and_then(|u| u.as_str())
                            .map(|s| s.to_string());
                        if let Some(tracks_arr) = album_obj
                            .pointer("/tracks/items")
                            .and_then(|v| v.as_array())
                        {
                            for tr in tracks_arr {
                                if let Some(mut dto) = parse_spotify_track(tr) {
                                    dto.album = album_name.to_string();
                                    if dto.cover_url.is_none() {
                                        dto.cover_url = cover.clone();
                                    }
                                    let _ = db.upsert_track(&dto, 0);
                                }
                            }
                            album_count += 1;
                        }
                    }
                }
            }
        }

        // Sync followed artists into a playlist marker so they are searchable
        if let Ok(resp) = self
            .http
            .get("https://api.spotify.com/v1/me/following?type=artist&limit=50")
            .bearer_auth(&token)
            .send()
        {
            if let Ok(json) = resp.json::<serde_json::Value>() {
                if let Some(artists) = json.pointer("/artists/items").and_then(|v| v.as_array()) {
                    for art in artists {
                        if let Some(name) = art.get("name").and_then(|v| v.as_str()) {
                            let _ = db.upsert_playlist(
                                &format!("Artist: {name}"),
                                "spotify",
                                art.get("id").and_then(|v| v.as_str()),
                            );
                        }
                    }
                }
            }
        }

        Ok(SpotifySyncReport {
            liked_songs: liked_count,
            playlists: pl_count,
            saved_albums: album_count,
        })
    }

    fn fetch_playlist_tracks(&self, db: &LibraryDb, token: &str, pl_id: &str) -> Vec<i64> {
        let mut ids = Vec::new();
        let url = format!("https://api.spotify.com/v1/playlists/{pl_id}/tracks?limit=100");
        if let Ok(resp) = self.http.get(&url).bearer_auth(token).send() {
            if let Ok(json) = resp.json::<serde_json::Value>() {
                if let Some(items) = json.get("items").and_then(|v| v.as_array()) {
                    for item in items {
                        if let Some(t) = item.get("track").and_then(parse_spotify_track) {
                            if let Ok(id) = db.upsert_track(&t, 0) {
                                ids.push(id);
                            }
                        }
                    }
                }
            }
        }
        ids
    }

    /// Import a public Spotify playlist URL without requiring user OAuth (via Spotify oEmbed / embed page).
    pub fn import_public_playlist_url(&self, db: &LibraryDb, url: &str) -> Result<usize> {
        let pl_id = url
            .split("/playlist/")
            .nth(1)
            .and_then(|s| s.split('?').next())
            .ok_or_else(|| ObError::InvalidArg("Invalid Spotify playlist URL".into()))?;

        // If user has an OAuth token, use official API directly
        if let Ok(Some((token, _, _))) = db.load_oauth_token("spotify") {
            let pid = db.upsert_playlist(
                &format!("Spotify Playlist {pl_id}"),
                "spotify",
                Some(&format!("spotify:pl:{pl_id}")),
            )?;
            let ids = self.fetch_playlist_tracks(db, &token, pl_id);
            let count = ids.len();
            db.set_playlist_tracks(pid, &ids)?;
            return Ok(count);
        }

        // Fallback: fetch public embed page JSON
        let embed_url = format!("https://open.spotify.com/embed/playlist/{pl_id}");
        let html = self
            .http
            .get(&embed_url)
            .send()
            .map_err(|e| ObError::Io(std::io::Error::other(e.to_string())))?
            .text()
            .map_err(|e| ObError::Io(std::io::Error::other(e.to_string())))?;

        let marker = "__NEXT_DATA__\" type=\"application/json\">";
        let Some(start) = html.find(marker) else {
            return Err(ObError::InvalidArg(
                "Could not parse public playlist (connect Spotify OAuth in + Add Library)".into(),
            ));
        };
        let rest = &html[start + marker.len()..];
        let end = rest.find("</script>").unwrap_or(rest.len());
        let json: serde_json::Value = serde_json::from_str(&rest[..end])?;

        let mut track_ids = Vec::new();
        let pl_name = json
            .pointer("/props/pageProps/state/data/entity/name")
            .and_then(|v| v.as_str())
            .unwrap_or("Imported Spotify Playlist");

        if let Some(track_list) = json
            .pointer("/props/pageProps/state/data/entity/trackList")
            .and_then(|v| v.as_array())
        {
            for item in track_list {
                let title = item.get("title").and_then(|v| v.as_str()).unwrap_or("Unknown");
                let artist = item.get("subtitle").and_then(|v| v.as_str()).unwrap_or("Unknown Artist");
                let uri = item.get("uri").and_then(|v| v.as_str()).unwrap_or("");
                let dur = item.get("duration").and_then(|v| v.as_f64()).unwrap_or(0.0) / 1000.0;
                let dto = TrackDto {
                    id: 0,
                    path: format!("spotify://{uri}"),
                    title: title.to_string(),
                    artist: artist.to_string(),
                    album: pl_name.to_string(),
                    album_artist: artist.to_string(),
                    genre: String::new(),
                    year: None,
                    track_number: None,
                    disc_number: None,
                    duration_secs: dur,
                    sample_rate: None,
                    bit_depth: None,
                    bitrate_kbps: None,
                    format: "STREAM".to_string(),
                    replay_gain: ReplayGainInfo {
                        track_gain_db: None,
                        album_gain_db: None,
                        track_peak: None,
                        album_peak: None,
                    },
                    play_count: 0,
                    rating: 0,
                    source: "spotify".to_string(),
                    source_id: Some(uri.to_string()),
                    isrc: None,
                    spotify_uri: Some(uri.to_string()),
                    yt_video_id: None,
                    cover_url: None,
                    bpm: None,
                    is_podcast: false,
                    resume_secs: 0.0,
                    cached_locally: false,
                };
                if let Ok(id) = db.upsert_track(&dto, 0) {
                    track_ids.push(id);
                }
            }
        }

        let pid = db.upsert_playlist(pl_name, "spotify", Some(&format!("spotify:pl:{pl_id}")))?;
        let count = track_ids.len();
        db.set_playlist_tracks(pid, &track_ids)?;
        Ok(count)
    }
}

impl Default for SpotifyClient {
    fn default() -> Self {
        Self::new()
    }
}

fn parse_spotify_track(v: &serde_json::Value) -> Option<TrackDto> {
    let uri = v.get("uri").and_then(|u| u.as_str())?;
    let title = v.get("name").and_then(|n| n.as_str())?.to_string();
    let artist = v
        .get("artists")
        .and_then(|a| a.get(0))
        .and_then(|a| a.get("name"))
        .and_then(|n| n.as_str())
        .unwrap_or("Unknown Artist")
        .to_string();
    let album = v
        .get("album")
        .and_then(|a| a.get("name"))
        .and_then(|n| n.as_str())
        .unwrap_or("Unknown Album")
        .to_string();
    let cover_url = v
        .get("album")
        .and_then(|a| a.get("images"))
        .and_then(|i| i.get(0))
        .and_then(|i| i.get("url"))
        .and_then(|u| u.as_str())
        .map(|s| s.to_string());
    let isrc = v
        .get("external_ids")
        .and_then(|e| e.get("isrc"))
        .and_then(|i| i.as_str())
        .map(|s| s.to_string());
    let dur = v.get("duration_ms").and_then(|d| d.as_f64()).unwrap_or(0.0) / 1000.0;

    Some(TrackDto {
        id: 0,
        path: format!("spotify://{uri}"),
        title,
        artist: artist.clone(),
        album,
        album_artist: artist,
        genre: String::new(),
        year: None,
        track_number: v.get("track_number").and_then(|n| n.as_u64()).map(|n| n as u32),
        disc_number: v.get("disc_number").and_then(|n| n.as_u64()).map(|n| n as u32),
        duration_secs: dur,
        sample_rate: None,
        bit_depth: None,
        bitrate_kbps: None,
        format: "STREAM".to_string(),
        replay_gain: ReplayGainInfo {
            track_gain_db: None,
            album_gain_db: None,
            track_peak: None,
            album_peak: None,
        },
        play_count: 0,
        rating: 0,
        source: "spotify".to_string(),
        source_id: Some(uri.to_string()),
        isrc,
        spotify_uri: Some(uri.to_string()),
        yt_video_id: None,
        cover_url,
        bpm: None,
        is_podcast: false,
        resume_secs: 0.0,
        cached_locally: false,
    })
}
