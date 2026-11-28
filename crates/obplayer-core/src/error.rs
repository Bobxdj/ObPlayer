use thiserror::Error;

#[derive(Error, Debug)]
pub enum ObError {
    #[error("Audio device error: {0}")]
    AudioDevice(String),

    #[error("Decoder error: {0}")]
    Decoder(String),

    #[error("Database error: {0}")]
    Database(#[from] rusqlite::Error),

    #[error("IO error: {0}")]
    Io(#[from] std::io::Error),

    #[error("JSON error: {0}")]
    Json(#[from] serde_json::Error),

    #[error("Invalid argument: {0}")]
    InvalidArg(String),
}

pub type Result<T> = std::result::Result<T, ObError>;
