use super::{EqConfig, EQ_BAND_FREQS};
use std::f64::consts::PI;

/// Second-order IIR biquad filter (Direct Form I, f64 state for low noise).
#[derive(Debug, Clone, Copy)]
struct Biquad {
    b0: f64,
    b1: f64,
    b2: f64,
    a1: f64,
    a2: f64,
    x1: f64,
    x2: f64,
    y1: f64,
    y2: f64,
}

impl Biquad {
    fn identity() -> Self {
        Self {
            b0: 1.0,
            b1: 0.0,
            b2: 0.0,
            a1: 0.0,
            a2: 0.0,
            x1: 0.0,
            x2: 0.0,
            y1: 0.0,
            y2: 0.0,
        }
    }

    fn set_peaking(&mut self, sample_rate: f64, freq: f64, q: f64, gain_db: f64) {
        if gain_db.abs() < 0.01 || freq >= sample_rate * 0.49 {
            *self = Self {
                x1: self.x1,
                x2: self.x2,
                y1: self.y1,
                y2: self.y2,
                ..Self::identity()
            };
            return;
        }

        let a = 10.0_f64.powf(gain_db / 40.0);
        let w0 = 2.0 * PI * freq / sample_rate;
        let alpha = w0.sin() / (2.0 * q.max(0.1));
        let cos_w0 = w0.cos();

        let b0 = 1.0 + alpha * a;
        let b1 = -2.0 * cos_w0;
        let b2 = 1.0 - alpha * a;
        let a0 = 1.0 + alpha / a;
        let a1 = -2.0 * cos_w0;
        let a2 = 1.0 - alpha / a;

        self.b0 = b0 / a0;
        self.b1 = b1 / a0;
        self.b2 = b2 / a0;
        self.a1 = a1 / a0;
        self.a2 = a2 / a0;
    }

    #[inline]
    fn process(&mut self, x: f64) -> f64 {
        let y = self.b0 * x + self.b1 * self.x1 + self.b2 * self.x2
            - self.a1 * self.y1
            - self.a2 * self.y2;
        self.x2 = self.x1;
        self.x1 = x;
        self.y2 = self.y1;
        self.y1 = y;
        y
    }

    fn reset(&mut self) {
        self.x1 = 0.0;
        self.x2 = 0.0;
        self.y1 = 0.0;
        self.y2 = 0.0;
    }
}

/// 10-band stereo/multi-channel parametric equalizer.
pub struct ParametricEq {
    config: EqConfig,
    sample_rate: u32,
    channels: usize,
    /// `[channel][band]`
    filters: Vec<[Biquad; 10]>,
    preamp_linear: f32,
}

impl ParametricEq {
    pub fn new(sample_rate: u32, channels: usize, config: EqConfig) -> Self {
        let mut eq = Self {
            config,
            sample_rate: sample_rate.max(8000),
            channels: channels.max(1),
            filters: Vec::new(),
            preamp_linear: 1.0,
        };
        eq.rebuild();
        eq
    }

    pub fn update_config(&mut self, config: EqConfig) {
        self.config = config;
        self.rebuild();
    }

    pub fn set_format(&mut self, sample_rate: u32, channels: usize) {
        let sr = sample_rate.max(8000);
        let ch = channels.max(1);
        if sr != self.sample_rate || ch != self.channels {
            self.sample_rate = sr;
            self.channels = ch;
            self.rebuild();
        }
    }

    pub fn reset_state(&mut self) {
        for ch_filters in &mut self.filters {
            for b in ch_filters.iter_mut() {
                b.reset();
            }
        }
    }

    fn rebuild(&mut self) {
        self.preamp_linear = 10.0_f32.powf(self.config.preamp_db.clamp(-24.0, 24.0) / 20.0);
        if self.filters.len() != self.channels {
            self.filters = vec![[Biquad::identity(); 10]; self.channels];
        }
        let sr = self.sample_rate as f64;
        for ch_filters in &mut self.filters {
            for (i, biquad) in ch_filters.iter_mut().enumerate() {
                biquad.set_peaking(
                    sr,
                    EQ_BAND_FREQS[i] as f64,
                    self.config.q_factors[i] as f64,
                    self.config.bands_db[i].clamp(-18.0, 18.0) as f64,
                );
            }
        }
    }

    /// Process interleaved `f32` samples in-place.
    pub fn process_interleaved(&mut self, samples: &mut [f32]) {
        if !self.config.enabled {
            return;
        }
        let ch = self.channels;
        let preamp = self.preamp_linear as f64;
        for (idx, sample) in samples.iter_mut().enumerate() {
            let c = idx % ch;
            let mut v = (*sample as f64) * preamp;
            for b in self.filters[c].iter_mut() {
                v = b.process(v);
            }
            *sample = v as f32;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn eq_bypass_preserves_samples() {
        let mut eq = ParametricEq::new(48000, 2, EqConfig::default());
        let orig = vec![0.25_f32, -0.5, 0.75, -0.125];
        let mut buf = orig.clone();
        eq.process_interleaved(&mut buf);
        assert_eq!(buf, orig);
    }

    #[test]
    fn eq_boost_increases_energy_at_band() {
        let mut cfg = EqConfig {
            enabled: true,
            ..Default::default()
        };
        cfg.bands_db[5] = 6.0; // +6 dB at 1000 Hz
        let mut eq = ParametricEq::new(48000, 1, cfg);
        let mut buf: Vec<f32> = (0..4800)
            .map(|i| (2.0 * PI * 1000.0 * (i as f64) / 48000.0).sin() as f32 * 0.2)
            .collect();
        let before_rms: f32 = (buf.iter().map(|s| s * s).sum::<f32>() / buf.len() as f32).sqrt();
        eq.process_interleaved(&mut buf);
        let after_rms: f32 =
            (buf[2400..].iter().map(|s| s * s).sum::<f32>() / 2400.0).sqrt();
        assert!(
            after_rms > before_rms * 1.5,
            "expected +6dB boost at 1kHz: before={before_rms}, after={after_rms}"
        );
    }
}
