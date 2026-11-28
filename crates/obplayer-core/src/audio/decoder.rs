use crate::error::{ObError, Result};
use std::fs::File;
use std::path::Path;
use symphonia::core::audio::SampleBuffer;
use symphonia::core::codecs::{Decoder, DecoderOptions, CODEC_TYPE_NULL};
use symphonia::core::errors::Error as SymphoniaError;
use symphonia::core::formats::{FormatOptions, FormatReader, SeekMode, SeekTo};
use symphonia::core::io::MediaSourceStream;
use symphonia::core::meta::MetadataOptions;
use symphonia::core::probe::Hint;
use symphonia::core::units::Time;

pub struct AudioDecoder {
    format: Box<dyn FormatReader>,
    decoder: Box<dyn Decoder>,
    track_id: u32,
    pub sample_rate: u32,
    pub channels: usize,
    pub duration_secs: f64,
    sample_buf: Option<SampleBuffer<f32>>,
}

impl AudioDecoder {
    pub fn open(path: &Path) -> Result<Self> {
        let file = File::open(path).map_err(|e| ObError::Decoder(format!("{}: {e}", path.display())))?;
        let mss = MediaSourceStream::new(Box::new(file), Default::default());

        let mut hint = Hint::new();
        if let Some(ext) = path.extension().and_then(|e| e.to_str()) {
            hint.with_extension(ext);
        }

        let probed = symphonia::default::get_probe()
            .format(
                &hint,
                mss,
                &FormatOptions {
                    enable_gapless: true,
                    ..Default::default()
                },
                &MetadataOptions::default(),
            )
            .map_err(|e| ObError::Decoder(format!("Probe failed for {}: {e}", path.display())))?;

        let format = probed.format;
        let track = format
            .tracks()
            .iter()
            .find(|t| t.codec_params.codec != CODEC_TYPE_NULL)
            .ok_or_else(|| ObError::Decoder("No audio track found".into()))?;

        let track_id = track.id;
        let sample_rate = track.codec_params.sample_rate.unwrap_or(44100);
        let channels = track
            .codec_params
            .channels
            .map(|c| c.count())
            .unwrap_or(2)
            .max(1);

        let duration_secs = match (track.codec_params.n_frames, track.codec_params.time_base) {
            (Some(frames), Some(tb)) => {
                let t = tb.calc_time(frames);
                t.seconds as f64 + t.frac
            }
            (Some(frames), None) => frames as f64 / sample_rate as f64,
            _ => 0.0,
        };

        let decoder = symphonia::default::get_codecs()
            .make(&track.codec_params, &DecoderOptions::default())
            .map_err(|e| ObError::Decoder(format!("Decoder init failed: {e}")))?;

        Ok(Self {
            format,
            decoder,
            track_id,
            sample_rate,
            channels,
            duration_secs,
            sample_buf: None,
        })
    }

    /// Decode the next packet into `out` (interleaved `f32`). Returns `Ok(false)` on EOF.
    pub fn next_packet(&mut self, out: &mut Vec<f32>) -> Result<bool> {
        out.clear();
        loop {
            let packet = match self.format.next_packet() {
                Ok(p) => p,
                Err(SymphoniaError::IoError(ref e))
                    if e.kind() == std::io::ErrorKind::UnexpectedEof =>
                {
                    return Ok(false);
                }
                Err(SymphoniaError::ResetRequired) => {
                    self.decoder.reset();
                    continue;
                }
                Err(e) => return Err(ObError::Decoder(format!("Packet read error: {e}"))),
            };

            if packet.track_id() != self.track_id {
                continue;
            }

            match self.decoder.decode(&packet) {
                Ok(decoded) => {
                    let spec = *decoded.spec();
                    let capacity = decoded.frames() as u64;
                    let buf = match &mut self.sample_buf {
                        Some(b) if b.capacity() >= capacity as usize => b,
                        slot => {
                            *slot = Some(SampleBuffer::<f32>::new(capacity, spec));
                            slot.as_mut().unwrap()
                        }
                    };
                    buf.copy_interleaved_ref(decoded);
                    out.extend_from_slice(buf.samples());
                    return Ok(true);
                }
                Err(SymphoniaError::DecodeError(_)) => continue,
                Err(SymphoniaError::IoError(ref e))
                    if e.kind() == std::io::ErrorKind::UnexpectedEof =>
                {
                    return Ok(false);
                }
                Err(e) => return Err(ObError::Decoder(format!("Decode error: {e}"))),
            }
        }
    }

    pub fn seek(&mut self, secs: f64) -> Result<()> {
        let secs = secs.max(0.0);
        let time = Time::new(secs.trunc() as u64, secs.fract());
        self.format
            .seek(
                SeekMode::Accurate,
                SeekTo::Time {
                    time,
                    track_id: Some(self.track_id),
                },
            )
            .map_err(|e| ObError::Decoder(format!("Seek failed: {e}")))?;
        self.decoder.reset();
        Ok(())
    }
}
