use crate::db::LibraryDb;
use crate::error::{ObError, Result};
use reqwest::blocking::Client;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::Duration;

pub struct DiskAudioCache {
    pub cache_dir: PathBuf,
    http: Client,
}

impl DiskAudioCache {
    pub fn new(data_dir: &Path) -> Self {
        let cache_dir = data_dir.join("audio_cache");
        let _ = std::fs::create_dir_all(&cache_dir);
        let http = Client::builder()
            .timeout(Duration::from_secs(60))
            .user_agent("ObPlayer/0.2")
            .build()
            .unwrap_or_else(|_| Client::new());
        Self { cache_dir, http }
    }

    pub fn download_and_cache(
        &self,
        db: &Mutex<LibraryDb>,
        cache_key: &str,
        url: &str,
        ext: &str,
        max_gb: f64,
    ) -> Result<PathBuf> {
        {
            let guard = db.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(existing) = guard.get_cached_path(cache_key)? {
                return Ok(PathBuf::from(existing));
            }
        }

        let resp = self
            .http
            .get(url)
            .send()
            .map_err(|e| ObError::Io(std::io::Error::other(e.to_string())))?;
        if !resp.status().is_success() {
            return Err(ObError::Io(std::io::Error::other(format!(
                "Stream download HTTP {}",
                resp.status()
            ))));
        }

        let bytes = resp
            .bytes()
            .map_err(|e| ObError::Io(std::io::Error::other(e.to_string())))?;

        let hash = format!("{:x}", md5_or_fnv(cache_key));
        let file_path = self.cache_dir.join(format!("{hash}.{ext}"));
        std::fs::write(&file_path, &bytes)?;

        let max_bytes = ((max_gb.max(0.5) * 1024.0 * 1024.0 * 1024.0) as i64).max(512 * 1024 * 1024);
        {
            let guard = db.lock().unwrap_or_else(|e| e.into_inner());
            guard.put_cache_entry(
                cache_key,
                &file_path.to_string_lossy(),
                bytes.len() as i64,
                ext,
                max_bytes,
            )?;
        }

        Ok(file_path)
    }

    pub fn clear_cache(&self, db: &LibraryDb) -> Result<()> {
        db.evict_cache_if_needed(0)?;
        Ok(())
    }
}

fn md5_or_fnv(input: &str) -> u64 {
    let mut h: u64 = 0xcbf29ce484222325;
    for b in input.as_bytes() {
        h ^= *b as u64;
        h = h.wrapping_mul(0x100000001b3);
    }
    h
}
