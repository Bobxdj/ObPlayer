pub mod decoder;
pub mod engine;
pub mod eq;
pub mod fft;
pub mod wasapi_exclusive;

use serde::{Deserialize, Serialize};

pub const EQ_BAND_FREQS: [f32; 10] = [
    31.25, 62.5, 125.0, 250.0, 500.0, 1000.0, 2000.0, 4000.0, 8000.0, 16000.0,
];

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum OutputMode {
    #[default]
    Shared,
    WasapiExclusive,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ReplayGainMode {
    Off,
    #[default]
    Track,
    Album,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EqConfig {
    pub enabled: bool,
    pub preamp_db: f32,
    pub bands_db: [f32; 10],
    pub q_factors: [f32; 10],
}

impl Default for EqConfig {
    fn default() -> Self {
        Self {
            enabled: false,
            preamp_db: 0.0,
            bands_db: [0.0; 10],
            q_factors: [1.414; 10],
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ReplayGainInfo {
    pub track_gain_db: Option<f32>,
    pub album_gain_db: Option<f32>,
    pub track_peak: Option<f32>,
    pub album_peak: Option<f32>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct QueuedTrack {
    pub id: i64,
    pub path: String,
    pub title: String,
    pub artist: String,
    pub album: String,
    pub album_artist: String,
    pub track_number: Option<u32>,
    pub disc_number: Option<u32>,
    pub duration_secs: f64,
    pub replay_gain: ReplayGainInfo,
    #[serde(default = "default_source")]
    pub source: String,
    #[serde(default)]
    pub isrc: Option<String>,
    #[serde(default)]
    pub spotify_uri: Option<String>,
    #[serde(default)]
    pub yt_video_id: Option<String>,
    #[serde(default)]
    pub is_podcast: bool,
}

fn default_source() -> String {
    "local".to_string()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RepeatMode {
    #[default]
    Off,
    All,
    One,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum SleepTimerMode {
    Off,
    Duration { remaining_secs: f64 },
    EndOfTrack,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AudioDeviceInfo {
    pub id: String,
    pub name: String,
    pub is_default: bool,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct PlaybackStateDto {
    pub is_playing: bool,
    pub position_secs: f64,
    pub duration_secs: f64,
    pub volume: f32,
    pub muted: bool,
    pub current_track: Option<QueuedTrack>,
    pub queue: Vec<QueuedTrack>,
    pub queue_index: Option<usize>,
    #[serde(default)]
    pub queue_version: u64,
    pub output_mode: OutputMode,
    pub selected_device: Option<String>,
    pub replay_gain_mode: ReplayGainMode,
    pub replay_gain_preamp_db: f32,
    pub crossfade_secs: f32,
    pub smart_crossfade: bool,
    pub eq: EqConfig,
    pub sleep_timer_active: bool,
    pub sleep_timer_remaining_secs: Option<f64>,
    pub sleep_timer_end_of_track: bool,
    pub sample_rate: u32,
    pub channels: u16,
    #[serde(default = "default_speed")]
    pub playback_speed: f32,
    #[serde(default)]
    pub repeat_mode: RepeatMode,
    pub status_message: Option<String>,
}

fn default_speed() -> f32 {
    1.0
}

/// 36-float telemetry frame matching `Float32List(36)` on the Dart side:
/// [position_secs, duration_secs, is_playing (0.0|1.0), bass_energy, spectrum[0..32]]
pub const TELEMETRY_LEN: usize = 36;
