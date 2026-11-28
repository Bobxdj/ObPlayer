#[cfg(target_os = "windows")]
mod exclusive_impl {
    use crate::error::{ObError, Result};
    use ringbuf::traits::Consumer;
    use ringbuf::HeapCons;
    use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
    use std::sync::mpsc;
    use std::sync::Arc;
    use std::thread::{self, JoinHandle};
    use wasapi::{
        initialize_mta, DeviceCollection, Direction, SampleType, ShareMode, WaveFormat,
    };

    pub struct WasapiExclusiveStream {
        stop: Arc<AtomicBool>,
        join: Option<JoinHandle<()>>,
    }

    impl Drop for WasapiExclusiveStream {
        fn drop(&mut self) {
            self.stop.store(true, Ordering::SeqCst);
            if let Some(j) = self.join.take() {
                let _ = j.join();
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub fn spawn_wasapi_exclusive(
        device_name: Option<String>,
        sample_rate: u32,
        channels: usize,
        mut consumer: HeapCons<f32>,
        consumed_frames: Arc<AtomicU64>,
        gain_bits: Arc<AtomicU32>,
        device_error: Arc<AtomicBool>,
        playing_flag: Arc<AtomicBool>,
    ) -> Result<WasapiExclusiveStream> {
        let stop = Arc::new(AtomicBool::new(false));
        let stop_t = Arc::clone(&stop);
        let (init_tx, init_rx) = mpsc::sync_channel::<Result<()>>(1);

        let join = thread::Builder::new()
            .name("obplayer-wasapi-exclusive".into())
            .spawn(move || {
                let _ = initialize_mta();
                let setup = (|| -> Result<_> {
                    let device = if let Some(ref name) = device_name {
                        let col = DeviceCollection::new(&Direction::Render)
                            .map_err(|e| ObError::AudioDevice(format!("WASAPI enum: {e}")))?;
                        let count = col.get_nbr_devices().unwrap_or(0);
                        let mut found = None;
                        for i in 0..count {
                            if let Ok(d) = col.get_device_at_index(i) {
                                if d.get_friendlyname().ok().as_deref() == Some(name.as_str()) {
                                    found = Some(d);
                                    break;
                                }
                            }
                        }
                        match found {
                            Some(d) => d,
                            None => wasapi::get_default_device(&Direction::Render)
                                .map_err(|e| ObError::AudioDevice(format!("WASAPI default: {e}")))?,
                        }
                    } else {
                        wasapi::get_default_device(&Direction::Render)
                            .map_err(|e| ObError::AudioDevice(format!("WASAPI default: {e}")))?
                    };

                    let mut audio_client = device
                        .get_iaudioclient()
                        .map_err(|e| ObError::AudioDevice(format!("IAudioClient: {e}")))?;

                    let ch = channels.clamp(1, 2);
                    // Try 32-bit float exclusive first, then 24/16-bit int PCM
                    let desired_f32 =
                        WaveFormat::new(32, 32, &SampleType::Float, sample_rate as usize, ch, None);
                    let desired_i16 =
                        WaveFormat::new(16, 16, &SampleType::Int, sample_rate as usize, ch, None);

                    let (fmt, is_f32) = if audio_client
                        .is_supported(&desired_f32, &ShareMode::Exclusive)
                        .is_ok()
                    {
                        (desired_f32, true)
                    } else if audio_client
                        .is_supported(&desired_i16, &ShareMode::Exclusive)
                        .is_ok()
                    {
                        (desired_i16, false)
                    } else {
                        return Err(ObError::AudioDevice(format!(
                            "DAC rejected WASAPI Exclusive {} Hz / {} ch",
                            sample_rate, ch
                        )));
                    };

                    let (_def_period, min_period) = audio_client
                        .get_periods()
                        .map_err(|e| ObError::AudioDevice(format!("Device period: {e}")))?;
                    let aligned_period = audio_client
                        .calculate_aligned_period_near(min_period.max(100_000), Some(128), &fmt)
                        .unwrap_or(min_period.max(100_000));
                    audio_client
                        .initialize_client(
                            &fmt,
                            aligned_period,
                            &Direction::Render,
                            &ShareMode::Exclusive,
                            false,
                        )
                        .map_err(|e| ObError::AudioDevice(format!("Exclusive init: {e}")))?;

                    let h_event = audio_client
                        .set_get_eventhandle()
                        .map_err(|e| ObError::AudioDevice(format!("Event handle: {e}")))?;
                    let render_client = audio_client
                        .get_audiorenderclient()
                        .map_err(|e| ObError::AudioDevice(format!("Render client: {e}")))?;
                    let buf_frames = audio_client
                        .get_bufferframecount()
                        .map_err(|e| ObError::AudioDevice(format!("Buffer size: {e}")))?;

                    audio_client
                        .start_stream()
                        .map_err(|e| ObError::AudioDevice(format!("Start stream: {e}")))?;

                    Ok((audio_client, h_event, render_client, buf_frames, ch, is_f32))
                })();

                let (audio_client, h_event, render_client, buf_frames, ch, is_f32) = match setup {
                    Ok(v) => {
                        let _ = init_tx.send(Ok(()));
                        v
                    }
                    Err(e) => {
                        let _ = init_tx.send(Err(e));
                        return;
                    }
                };

                let mut f32_buf = vec![0.0_f32; buf_frames as usize * ch];
                let mut byte_buf = vec![0u8; buf_frames as usize * ch * if is_f32 { 4 } else { 2 }];

                while !stop_t.load(Ordering::Relaxed) {
                    if h_event.wait_for_event(250).is_err() {
                        continue;
                    }
                    if stop_t.load(Ordering::Relaxed) {
                        break;
                    }

                    let frames = buf_frames as usize;
                    let samples_needed = frames * ch;
                    if !playing_flag.load(Ordering::Relaxed) {
                        byte_buf[..samples_needed * if is_f32 { 4 } else { 2 }].fill(0);
                    } else {
                        let gain = f32::from_bits(gain_bits.load(Ordering::Relaxed));
                        let popped = consumer.pop_slice(&mut f32_buf[..samples_needed]);
                        if popped < samples_needed {
                            f32_buf[popped..samples_needed].fill(0.0);
                        }
                        if is_f32 {
                            for (i, &s) in f32_buf[..samples_needed].iter().enumerate() {
                                let v = (s * gain).clamp(-1.0, 1.0);
                                byte_buf[i * 4..(i + 1) * 4].copy_from_slice(&v.to_le_bytes());
                            }
                        } else {
                            for (i, &s) in f32_buf[..samples_needed].iter().enumerate() {
                                let v = ((s * gain).clamp(-1.0, 1.0) * 32767.0) as i16;
                                byte_buf[i * 2..(i + 1) * 2].copy_from_slice(&v.to_le_bytes());
                            }
                        }
                        consumed_frames.fetch_add((popped / ch) as u64, Ordering::Relaxed);
                    }

                    let bytes_len = samples_needed * if is_f32 { 4 } else { 2 };
                    if render_client
                        .write_to_device(frames, &byte_buf[..bytes_len], None)
                        .is_err()
                    {
                        device_error.store(true, Ordering::SeqCst);
                        break;
                    }
                }
                let _ = audio_client.stop_stream();
            })
            .map_err(|e| ObError::AudioDevice(format!("Spawn exclusive thread: {e}")))?;

        match init_rx.recv() {
            Ok(Ok(())) => Ok(WasapiExclusiveStream {
                stop,
                join: Some(join),
            }),
            Ok(Err(e)) => {
                let _ = join.join();
                Err(e)
            }
            Err(_) => {
                let _ = join.join();
                Err(ObError::AudioDevice("WASAPI exclusive init channel closed".into()))
            }
        }
    }
}

#[cfg(target_os = "windows")]
pub use exclusive_impl::*;
