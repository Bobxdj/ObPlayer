use rustfft::{num_complex::Complex, FftPlanner};
use std::sync::Arc;

const FFT_SIZE: usize = 1024;
pub const SPECTRUM_BANDS: usize = 32;

/// Computes 32-band logarithmic spectrum + bass energy for 60 Hz UI telemetry.
pub struct SpectrumAnalyzer {
    fft: Arc<dyn rustfft::Fft<f32>>,
    window: Vec<f32>,
    ring: Vec<f32>,
    ring_pos: usize,
    scratch: Vec<Complex<f32>>,
    smoothed: [f32; SPECTRUM_BANDS],
}

impl SpectrumAnalyzer {
    pub fn new() -> Self {
        let mut planner = FftPlanner::<f32>::new();
        let fft = planner.plan_fft_forward(FFT_SIZE);
        let window: Vec<f32> = (0..FFT_SIZE)
            .map(|i| {
                0.5 * (1.0 - (2.0 * std::f32::consts::PI * i as f32 / (FFT_SIZE - 1) as f32).cos())
            })
            .collect();
        Self {
            fft,
            window,
            ring: vec![0.0; FFT_SIZE],
            ring_pos: 0,
            scratch: vec![Complex::new(0.0, 0.0); FFT_SIZE],
            smoothed: [0.0; SPECTRUM_BANDS],
        }
    }

    pub fn push_interleaved(&mut self, samples: &[f32], channels: usize) {
        let ch = channels.max(1);
        for frame in samples.chunks(ch) {
            let mono: f32 = frame.iter().sum::<f32>() / ch as f32;
            self.ring[self.ring_pos] = mono;
            self.ring_pos = (self.ring_pos + 1) % FFT_SIZE;
        }
    }

    pub fn compute(&mut self, sample_rate: u32) -> (f32, [f32; SPECTRUM_BANDS]) {
        for i in 0..FFT_SIZE {
            let idx = (self.ring_pos + i) % FFT_SIZE;
            self.scratch[i] = Complex::new(self.ring[idx] * self.window[i], 0.0);
        }
        self.fft.process(&mut self.scratch);

        let nyquist = (sample_rate.max(8000) as f32) * 0.5;
        let min_freq = 30.0_f32;
        let max_freq = nyquist.min(18000.0);
        let bin_hz = sample_rate.max(8000) as f32 / FFT_SIZE as f32;

        let mut bands = [0.0_f32; SPECTRUM_BANDS];
        for (b, band_out) in bands.iter_mut().enumerate() {
            let t0 = b as f32 / SPECTRUM_BANDS as f32;
            let t1 = (b + 1) as f32 / SPECTRUM_BANDS as f32;
            let f0 = min_freq * (max_freq / min_freq).powf(t0);
            let f1 = min_freq * (max_freq / min_freq).powf(t1);
            let k0 = ((f0 / bin_hz).floor() as usize).clamp(1, FFT_SIZE / 2 - 1);
            let k1 = ((f1 / bin_hz).ceil() as usize).clamp(k0 + 1, FFT_SIZE / 2);

            let mut peak = 0.0_f32;
            for k in k0..k1 {
                let mag = self.scratch[k].norm() / (FFT_SIZE as f32 * 0.25);
                if mag > peak {
                    peak = mag;
                }
            }
            // Perceptual dB compression to 0.0..1.0
            let db = 20.0 * (peak + 1e-6).log10();
            let norm = ((db + 54.0) / 54.0).clamp(0.0, 1.0);
            let prev = self.smoothed[b];
            let next = if norm > prev {
                prev * 0.35 + norm * 0.65
            } else {
                prev * 0.82 + norm * 0.18
            };
            self.smoothed[b] = next;
            *band_out = next;
        }

        let bass = (bands[0] + bands[1] + bands[2] + bands[3]) * 0.25;
        (bass, bands)
    }

    pub fn decay(&mut self) -> (f32, [f32; SPECTRUM_BANDS]) {
        for b in &mut self.smoothed {
            *b *= 0.85;
            if *b < 0.001 {
                *b = 0.0;
            }
        }
        let bass = (self.smoothed[0] + self.smoothed[1] + self.smoothed[2] + self.smoothed[3]) * 0.25;
        (bass, self.smoothed)
    }
}

impl Default for SpectrumAnalyzer {
    fn default() -> Self {
        Self::new()
    }
}
