use crate::error::{ObError, Result};
use std::fs::File;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use symphonia::core::audio::SampleBuffer;
use symphonia::core::codecs::{Decoder, DecoderOptions, CODEC_TYPE_NULL};
use symphonia::core::errors::Error as SymphoniaError;
use symphonia::core::formats::{FormatOptions, FormatReader, SeekMode, SeekTo};
use symphonia::core::io::MediaSourceStream;
use symphonia::core::meta::MetadataOptions;
use symphonia::core::probe::Hint;
use symphonia::core::units::Time;

enum DecoderBackend {
    Symphonia {
        format: Box<dyn FormatReader>,
        decoder: Box<dyn Decoder>,
        track_id: u32,
        sample_buf: Option<SampleBuffer<f32>>,
    },
    FfmpegPcm {
        path: PathBuf,
        child: Option<Child>,
        stdout: Option<std::process::ChildStdout>,
        raw_buf: Vec<u8>,
        /// Leftover bytes from the previous read that are not a full f32.
        /// Prepended to the next read so sample alignment never breaks.
        remainder: Vec<u8>,
    },
}

pub struct AudioDecoder {
    backend: DecoderBackend,
    pub sample_rate: u32,
    pub channels: usize,
    pub duration_secs: f64,
}

impl AudioDecoder {
    pub fn open(path: &Path) -> Result<Self> {
        match Self::open_symphonia(path) {
            Ok(dec) => Ok(dec),
            Err(sym_err) => {
                // Fallback to ffmpeg PCM decoder for Opus / WebM / unsupported containers
                Self::open_ffmpeg(path).map_err(|ff_err| {
                    ObError::Decoder(format!("{sym_err}; ffmpeg fallback failed: {ff_err}"))
                })
            }
        }
    }

    fn open_symphonia(path: &Path) -> Result<Self> {
        let file =
            File::open(path).map_err(|e| ObError::Decoder(format!("{}: {e}", path.display())))?;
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
            backend: DecoderBackend::Symphonia {
                format,
                decoder,
                track_id,
                sample_buf: None,
            },
            sample_rate,
            channels,
            duration_secs,
        })
    }

    fn open_ffmpeg(path: &Path) -> Result<Self> {
        let dur = probe_duration_ffprobe(path).unwrap_or(0.0);
        let (child, stdout) = spawn_ffmpeg_pcm(path, 0.0)?;
        Ok(Self {
            backend: DecoderBackend::FfmpegPcm {
                path: path.to_path_buf(),
                child: Some(child),
                stdout: Some(stdout),
                raw_buf: vec![0u8; 4096 * 4],
                remainder: Vec::with_capacity(3),
            },
            sample_rate: 48000,
            channels: 2,
            duration_secs: dur,
        })
    }

    /// Decode the next packet into `out` (interleaved `f32`). Returns `Ok(false)` on EOF.
    pub fn next_packet(&mut self, out: &mut Vec<f32>) -> Result<bool> {
        out.clear();
        match &mut self.backend {
            DecoderBackend::Symphonia {
                format,
                decoder,
                track_id,
                sample_buf,
            } => loop {
                let packet = match format.next_packet() {
                    Ok(p) => p,
                    Err(SymphoniaError::IoError(ref e))
                        if e.kind() == std::io::ErrorKind::UnexpectedEof =>
                    {
                        return Ok(false);
                    }
                    Err(SymphoniaError::ResetRequired) => {
                        decoder.reset();
                        continue;
                    }
                    Err(e) => return Err(ObError::Decoder(format!("Packet read error: {e}"))),
                };

                if packet.track_id() != *track_id {
                    continue;
                }

                match decoder.decode(&packet) {
                    Ok(decoded) => {
                        let spec = *decoded.spec();
                        let capacity = decoded.frames() as u64;
                        let buf = match sample_buf {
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
            },
            DecoderBackend::FfmpegPcm {
                stdout,
                raw_buf,
                remainder,
                ..
            } => {
                let Some(ref mut reader) = stdout else {
                    return Ok(false);
                };
                loop {
                    // Start with the leftover bytes from the previous read so
                    // sample alignment survives reads that are not multiples of 4.
                    let mut data = Vec::with_capacity(raw_buf.len() + 3);
                    data.extend_from_slice(remainder);
                    let n = reader
                        .read(raw_buf)
                        .map_err(|e| ObError::Decoder(format!("ffmpeg read: {e}")))?;
                    if n > 0 {
                        data.extend_from_slice(&raw_buf[..n]);
                    }
                    let (samples, new_rem) = take_f32_le(data);
                    out.extend_from_slice(&samples);
                    *remainder = new_rem;
                    if n == 0 {
                        // EOF: hand back whatever complete samples we have.
                        return if out.is_empty() { Ok(false) } else { Ok(true) };
                    }
                    if !out.is_empty() {
                        return Ok(true);
                    }
                    // Not EOF yet but no complete f32 available — read again.
                }
            }
        }
    }

    pub fn seek(&mut self, secs: f64) -> Result<()> {
        let secs = secs.max(0.0);
        match &mut self.backend {
            DecoderBackend::Symphonia {
                format,
                decoder,
                track_id,
                ..
            } => {
                let time = Time::new(secs.trunc() as u64, secs.fract());
                format
                    .seek(
                        SeekMode::Accurate,
                        SeekTo::Time {
                            time,
                            track_id: Some(*track_id),
                        },
                    )
                    .map_err(|e| ObError::Decoder(format!("Seek failed: {e}")))?;
                decoder.reset();
                Ok(())
            }
            DecoderBackend::FfmpegPcm {
                path,
                child,
                stdout,
                remainder,
                ..
            } => {
                if let Some(mut c) = child.take() {
                    let _ = c.kill();
                    let _ = c.wait();
                }
                *stdout = None;
                remainder.clear();
                let (c, out) = spawn_ffmpeg_pcm(path, secs)?;
                *child = Some(c);
                *stdout = Some(out);
                Ok(())
            }
        }
    }
}

impl Drop for AudioDecoder {
    fn drop(&mut self) {
        if let DecoderBackend::FfmpegPcm { child, .. } = &mut self.backend {
            if let Some(mut c) = child.take() {
                let _ = c.kill();
                let _ = c.wait();
            }
        }
    }
}

fn spawn_ffmpeg_pcm(
    path: &Path,
    seek_secs: f64,
) -> Result<(Child, std::process::ChildStdout)> {
    let mut cmd = Command::new("ffmpeg");
    cmd.args(["-loglevel", "quiet"]);
    if seek_secs > 0.05 {
        cmd.args(["-ss", &format!("{seek_secs:.3}")]);
    }
    cmd.arg("-i")
        .arg(path)
        .args(["-vn", "-f", "f32le", "-acodec", "pcm_f32le", "-ar", "48000", "-ac", "2", "-"])
        .stdout(Stdio::piped())
        .stderr(Stdio::null());

    let mut child = cmd
        .spawn()
        .map_err(|e| ObError::Decoder(format!("ffmpeg spawn: {e}")))?;
    let stdout = child
        .stdout
        .take()
        .ok_or_else(|| ObError::Decoder("ffmpeg stdout missing".into()))?;
    Ok((child, stdout))
}

/// Splits a byte buffer into complete little-endian `f32` samples plus the 0-3
/// leftover bytes that must be carried into the next read.
fn take_f32_le(mut data: Vec<u8>) -> (Vec<f32>, Vec<u8>) {
    let usable = data.len() - (data.len() % 4);
    let rem = data.split_off(usable);
    let samples = data
        .chunks_exact(4)
        .map(|chunk| f32::from_le_bytes(chunk.try_into().unwrap()))
        .collect();
    (samples, rem)
}

#[cfg(test)]
mod tests {
    use super::take_f32_le;

    fn le_bytes(v: f32) -> [u8; 4] {
        v.to_le_bytes()
    }

    #[test]
    fn remainder_carries_bytes_across_reads() {
        // First "read": 1 complete f32 + 2 leftover bytes.
        let mut data = Vec::new();
        data.extend_from_slice(&le_bytes(1.0));
        data.extend_from_slice(&le_bytes(2.0)[..2]); // first 2 bytes of 2.0

        let (samples, rem) = take_f32_le(data);
        assert_eq!(samples, vec![1.0]);
        assert_eq!(rem, le_bytes(2.0)[..2].to_vec());

        // Second "read": the 2 pending bytes + the last 2 bytes of 2.0, forming it.
        let mut data = rem.to_vec();
        data.extend_from_slice(&le_bytes(2.0)[2..]);
        let (samples, rem) = take_f32_le(data);
        assert_eq!(samples, vec![2.0]);
        assert!(rem.is_empty());
    }

    #[test]
    fn remainder_handles_3_bytes_carry() {
        // 3 leftover bytes then 1 more byte completes the sample.
        let b = le_bytes(5.0);
        let (samples, rem) = take_f32_le(b[..3].to_vec());
        assert!(samples.is_empty());
        assert_eq!(rem, b[..3].to_vec());

        let (samples, rem) = take_f32_le(b.to_vec());
        assert_eq!(samples, vec![5.0]);
        assert!(rem.is_empty());
    }

    #[test]
    fn remainder_handles_1_byte_carry() {
        // 1 leftover byte + 3 more bytes completes the sample (no zero padding).
        let b = le_bytes(7.25);
        let (samples, rem) = take_f32_le(b[..1].to_vec());
        assert!(samples.is_empty());
        assert_eq!(rem, b[..1].to_vec());

        let mut data = rem.clone();
        data.extend_from_slice(&b[1..]);
        let (samples, rem) = take_f32_le(data);
        assert_eq!(samples, vec![7.25]);
        assert!(rem.is_empty());
    }

    #[test]
    fn exact_multiple_has_no_remainder() {
        let mut data = Vec::new();
        data.extend_from_slice(&le_bytes(1.0));
        data.extend_from_slice(&le_bytes(2.5));
        let (samples, rem) = take_f32_le(data);
        assert_eq!(samples, vec![1.0, 2.5]);
        assert!(rem.is_empty());
    }
}

fn probe_duration_ffprobe(path: &Path) -> Option<f64> {
    let out = Command::new("ffprobe")
        .args([
            "-v",
            "error",
            "-show_entries",
            "format=duration",
            "-of",
            "default=noprint_wrappers=1:nokey=1",
        ])
        .arg(path)
        .output()
        .ok()?;
    String::from_utf8_lossy(&out.stdout).trim().parse::<f64>().ok()
}
