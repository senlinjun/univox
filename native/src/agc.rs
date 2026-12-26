//! Automatic gain control for the mic uplink.
//!
//! A slow, speech-gated controller: while the RNNoise probability says
//! "voice" (plus a 200 ms tail so trailing syllables still count), the gain
//! walks toward `[target] − input_level` at an asymmetric rate limit
//! (rising slowly to avoid pumping, falling fast to avoid clipping).
//! During silence the gain is frozen — the one thing an AGC must never do
//! is amplify the noise floor up to the speech target.

/// Gain bounds and behavior, mirroring the TS client's `agc` /
/// `agc_level` / `agc_max_gain` knobs. The default target (−20 dBFS) and
/// max gain (+20 dB) preserve speech crest headroom and avoid pumping
/// low-level noise floors into audible static.
#[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
#[serde(default)]
pub struct AgcConfig {
    pub enabled: bool,
    /// Where a normal voice should sit after gain, in dBFS.
    pub target_db: f32,
    /// Upper gain bound (TS `agc_max_gain` semantics).
    pub max_gain_db: f32,
    /// Lower gain bound.
    pub min_gain_db: f32,
    /// Speech probability above which a frame counts as voice for the
    /// controller (stricter than the VAD open threshold so faint hum does
    /// not drive the gain loop).
    pub gate_prob: f32,
}

impl Default for AgcConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            target_db: -20.0,
            max_gain_db: 20.0,
            min_gain_db: -12.0,
            gate_prob: 0.6,
        }
    }
}

impl AgcConfig {
    pub fn clamped(mut self) -> Self {
        self.target_db = self.target_db.clamp(-30.0, -6.0);
        self.max_gain_db = self.max_gain_db.clamp(0.0, 40.0);
        self.min_gain_db = self.min_gain_db.clamp(-24.0, 0.0);
        self.gate_prob = self.gate_prob.clamp(0.05, 0.95);
        self
    }
}

/// Frames of non-voice after the last voiced frame that still count as
/// speech for the controller (200 ms — trailing syllables are usually
/// quieter and would otherwise be ignored).
const TAIL_FRAMES: u32 = 10;
/// Rise limit: 0.25 dB per 20 ms frame = 12.5 dB/s (no audible pumping).
const MAX_UP_DB_PER_FRAME: f32 = 0.25;
/// Fall limit: 1 dB per frame = 50 dB/s (fast enough to prevent clipping
/// when the speaker gets close to the mic).
const MAX_DOWN_DB_PER_FRAME: f32 = 1.0;
/// Minimum raw/denoised RMS level (dBFS) allowed to raise AGC gain; faint
/// electrical hum or room noise below this never pumps the controller up.
const MIN_SPEECH_RMS_DB: f32 = -55.0;
/// Peak headroom ceiling (dBFS): AGC backs off before pushing speech peaks
/// continuously into the limiter.
const PEAK_CEIL_DB: f32 = -1.5;

pub struct Agc {
    pub cfg: AgcConfig,
    /// Current gain. NOT reset on capture restart: the pipeline keeps it
    /// per input device so the first sentence of a session is not quiet.
    pub gain_db: f32,
    tail_left: u32,
}

impl Agc {
    pub fn new(cfg: AgcConfig) -> Self {
        Self {
            cfg: cfg.clamped(),
            gain_db: 0.0,
            tail_left: 0,
        }
    }

    /// Applies this frame's gain (returned BEFORE the update, so a frame is
    /// never amplified by a gain computed from itself), then feeds the
    /// measurement into the controller. `in_db` and `peak_db` are measured on
    /// the pre-gain frame; the controller closes the loop itself by adding
    /// the gain it just applied.
    ///
    /// When disabled, strictly returns `0.0` (unity) while preserving the
    /// learned `self.gain_db` in memory.
    pub fn process(&mut self, in_db: f32, peak_db: f32, prob: f32) -> f32 {
        if !self.cfg.enabled {
            self.tail_left = 0;
            return 0.0;
        }
        let gain_for_frame = self.gain_db;
        let voiced = prob > self.cfg.gate_prob;
        if voiced {
            self.tail_left = TAIL_FRAMES;
        } else {
            self.tail_left = self.tail_left.saturating_sub(1);
        }
        if self.tail_left > 0 {
            // Closed loop: the RMS level the frame will actually have.
            let achieved_db = in_db + gain_for_frame;
            let mut error = self.cfg.target_db - achieved_db;
            // Peak-headroom guard: back off before driving peaks into the
            // limiter on high-crest speech.
            let achieved_peak_db = peak_db + gain_for_frame;
            if achieved_peak_db > PEAK_CEIL_DB {
                error = error.min(PEAK_CEIL_DB - achieved_peak_db);
            }
            // Noise-floor guard: low-level hum/noise must never raise gain.
            if in_db < MIN_SPEECH_RMS_DB {
                error = error.min(0.0);
            }
            // Within the tail (voice has dropped out but we may be mid
            // utterance) the gain may still fall fast but must never rise —
            // otherwise word gaps would pull the noise floor up to the
            // speech target.
            let step = if voiced {
                error.clamp(-MAX_DOWN_DB_PER_FRAME, MAX_UP_DB_PER_FRAME)
            } else {
                error.clamp(-MAX_DOWN_DB_PER_FRAME, 0.0)
            };
            self.gain_db = (self.gain_db + step).clamp(self.cfg.min_gain_db, self.cfg.max_gain_db);
        }
        gain_for_frame
    }

    /// Drops the speech-tail latch. The gain itself is deliberately kept
    /// (device memory) — only calibration and explicit resets overwrite it.
    pub fn reset(&mut self) {
        self.tail_left = 0;
    }

    /// Calibration / device-memory seeding.
    pub fn set_gain_db(&mut self, db: f32) {
        let c = self.cfg.clone().clamped();
        self.gain_db = db.clamp(c.min_gain_db, c.max_gain_db);
    }
}

/// Stateful per-sample gain ramp, feedforward peak limiter, and C²-smooth
/// safety soft-clipper for 20 ms / 48 kHz mono uplink frames.
///
/// Unlike a stateless per-frame block limiter, interpolating gain across the
/// frame and smoothing limiter gain reduction across frame boundaries avoids
/// 20 ms step discontinuities (50 Hz buzz / electrical crackling).
pub struct GainLimiter {
    prev_gain: f32,
    lim_gain: f32,
}

impl Default for GainLimiter {
    fn default() -> Self {
        Self::new()
    }
}

impl GainLimiter {
    const LIMIT_THRESH: f32 = 0.89;
    const SOFT_CLIP_KNEE: f32 = 0.90;
    const SOFT_CLIP_CEIL: f32 = 0.99;
    /// 1 - exp(-1 / (0.0005 * 48000)) — 0.5 ms attack.
    const ATTACK_COEFF: f32 = 0.0408105;
    /// 1 - exp(-1 / (0.080 * 48000)) — 80 ms release.
    const RELEASE_COEFF: f32 = 0.00026038;

    pub fn new() -> Self {
        Self {
            prev_gain: 1.0,
            lim_gain: 1.0,
        }
    }

    pub fn reset(&mut self) {
        self.prev_gain = 1.0;
        self.lim_gain = 1.0;
    }

    /// Applies `gain_db` with smooth per-sample ramping, continuous
    /// limiting, and a tanh safety soft-clipper. Returns the processed frame
    /// and whether limiting/soft-clipping engaged on any sample.
    pub fn process(&mut self, frame: &[f32; 960], gain_db: f32) -> ([f32; 960], bool) {
        let mut out = [0.0_f32; 960];
        let target_gain = if !gain_db.is_finite() || gain_db < -60.0 {
            0.0 // muted / −inf
        } else {
            10.0_f32.powf(gain_db / 20.0)
        };
        let mut clipped = false;
        let head = Self::SOFT_CLIP_CEIL - Self::SOFT_CLIP_KNEE;
        for i in 0..960 {
            let g = self.prev_gain + (target_gain - self.prev_gain) * ((i + 1) as f32 / 960.0);
            let s = if frame[i].is_finite() { frame[i] } else { 0.0 };
            let x = s * g;
            let abs_x = x.abs();
            let desired_lim = if abs_x > Self::LIMIT_THRESH {
                Self::LIMIT_THRESH / abs_x
            } else {
                1.0
            };
            let coeff = if desired_lim < self.lim_gain {
                Self::ATTACK_COEFF
            } else {
                Self::RELEASE_COEFF
            };
            self.lim_gain += (desired_lim - self.lim_gain) * coeff;
            let y = x * self.lim_gain;
            let abs_y = y.abs();
            let out_s = if abs_y <= Self::SOFT_CLIP_KNEE {
                y
            } else {
                y.signum()
                    * (Self::SOFT_CLIP_KNEE + head * ((abs_y - Self::SOFT_CLIP_KNEE) / head).tanh())
            };
            if self.lim_gain < 0.995 || abs_y > Self::SOFT_CLIP_KNEE {
                clipped = true;
            }
            out[i] = out_s;
        }
        self.prev_gain = target_gain;
        (out, clipped)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn frames(n: usize, in_db: f32, prob: f32) -> (Agc, Vec<f32>) {
        let mut agc = Agc::new(AgcConfig::default());
        let mut gains = Vec::with_capacity(n);
        for _ in 0..n {
            gains.push(agc.process(in_db, in_db + 3.0, prob));
        }
        (agc, gains)
    }

    #[test]
    fn quiet_voice_rises_at_rate_limit_and_converges() {
        let (agc, gains) = frames(120, -40.0, 0.9); // needs +20 dB (target -20)
        // First frame still at bootstrap gain 0, then +0.25 per frame.
        assert_eq!(gains[0], 0.0);
        assert!((gains[1] - 0.25).abs() < 1e-5);
        assert!((gains[2] - 0.5).abs() < 1e-5);
        // Converges near the required gain and never past it.
        assert!((agc.gain_db - 20.0).abs() < 0.3, "gain {}", agc.gain_db);
        assert!(agc.gain_db <= 20.0 + 1e-4);
    }

    #[test]
    fn loud_voice_falls_fast_toward_the_bound() {
        let (agc, gains) = frames(30, -5.0, 0.9); // needs −15 dB, bound −12
        // Falls 1 dB per frame, clamped at min_gain_db.
        assert!((gains[1] - (-1.0)).abs() < 1e-5);
        assert!((agc.gain_db - (-12.0)).abs() < 1e-5);
    }

    #[test]
    fn silence_freezes_the_gain() {
        let (mut agc, _) = frames(20, -40.0, 0.9);
        let g = agc.gain_db;
        // Voice stops: the 200 ms tail keeps updating, then it must freeze.
        for _ in 0..25 {
            agc.process(-60.0, -57.0, 0.0);
        }
        let frozen = agc.gain_db;
        for _ in 0..50 {
            agc.process(-60.0, -57.0, 0.0);
        }
        assert_eq!(agc.gain_db, frozen, "gain must not chase the noise floor");
        assert!(frozen >= g, "tail updates must not lower an earned gain");
    }

    #[test]
    fn disabled_returns_zero_gain_and_never_updates() {
        let mut agc = Agc::new(AgcConfig::default());
        agc.set_gain_db(6.0);
        agc.cfg.enabled = false;
        for _ in 0..20 {
            assert_eq!(agc.process(-50.0, -47.0, 0.9), 0.0);
        }
        assert_eq!(agc.gain_db, 6.0);
    }

    #[test]
    fn low_level_hum_does_not_pump_agc() {
        let (agc, gains) = frames(100, -65.0, 0.9);
        assert!(gains.iter().all(|&g| g == 0.0));
        assert_eq!(agc.gain_db, 0.0, "low-level hum must never raise AGC gain");
    }

    #[test]
    fn peak_guard_prevents_overdriving_high_crest_speech() {
        let mut agc = Agc::new(AgcConfig::default());
        for _ in 0..100 {
            agc.process(-32.0, -10.0, 0.9);
        }
        // RMS wants +12 dB (-20 - -32), but peak guard caps at -1.5 - (-10) = +8.5 dB.
        assert!(
            agc.gain_db <= 8.5 + 1e-4,
            "peak guard should cap gain near +8.5 dB, got {}",
            agc.gain_db
        );
        assert!(
            agc.gain_db >= 8.0,
            "gain should still rise up to the peak ceiling, got {}",
            agc.gain_db
        );
    }

    #[test]
    fn bootstrap_and_seed() {
        let mut agc = Agc::new(AgcConfig::default());
        assert_eq!(agc.gain_db, 0.0, "bootstrap at unity");
        agc.set_gain_db(50.0); // calibration seed is clamped
        assert_eq!(agc.gain_db, 20.0);
        agc.set_gain_db(-99.0);
        assert_eq!(agc.gain_db, -12.0);
    }

    #[test]
    fn gain_limits_are_enforced() {
        let (agc, _) = frames(400, -54.0, 0.9); // wants +34 dB, clamped at +20
        assert_eq!(agc.gain_db, 20.0, "must clamp at max_gain_db");
        let (agc, _) = frames(400, 0.0, 0.9); // wants −20 dB, clamped at −12
        assert_eq!(agc.gain_db, -12.0, "must clamp at min_gain_db");
    }

    #[test]
    fn gain_limiter_shapes_and_flags() {
        // Unity gain passes an unclipped frame through untouched.
        let mut lim = GainLimiter::new();
        let f = [0.5_f32; 960];
        let (out, clipped) = lim.process(&f, 0.0);
        assert!(!clipped);
        assert_eq!(out[123], 0.5);

        // +6 dB on a quiet frame (0.4 → ~0.8 peak): no limiter, smooth ramp.
        let mut lim = GainLimiter::new();
        let quiet = [0.4_f32; 960];
        let (out, clipped) = lim.process(&quiet, 6.0);
        assert!(!clipped);
        assert!(out[0] < out[959], "gain ramps smoothly across the frame");
        assert!((out[959] - 0.4 * 10.0_f32.powf(0.3)).abs() < 1e-5);

        // Overload: limiter + soft-clipper engage and keep output within ±0.99.
        let mut lim = GainLimiter::new();
        let hot = [0.9_f32; 960];
        let (out, clipped) = lim.process(&hot, 6.0);
        assert!(clipped);
        assert!(out.iter().all(|s| s.is_finite() && s.abs() <= 0.99));

        // Mute (−inf) ramps down smoothly to digital silence.
        let mut lim = GainLimiter::new();
        let (out, _) = lim.process(&f, f32::NEG_INFINITY);
        assert_eq!(out[959], 0.0);
        let (out, clipped) = lim.process(&f, f32::NEG_INFINITY);
        assert!(!clipped);
        assert!(out.iter().all(|s| *s == 0.0));
    }

    #[test]
    fn gain_limiter_is_continuous_across_frame_boundaries() {
        let mut lim = GainLimiter::new();
        let mut prev_end = 0.0_f32;
        let mut prev_step = 0.0_f32;
        let gains = [0.0, 6.0, 12.0, 18.0, 12.0, 6.0, 0.0, 15.0];
        for (t, &gain_db) in gains.iter().enumerate() {
            let mut frame = [0.0_f32; 960];
            for (i, s) in frame.iter_mut().enumerate() {
                let n = (t * 960 + i) as f32;
                *s = 0.35 * (2.0 * std::f32::consts::PI * 220.0 * n / 48_000.0).sin();
            }
            let (out, _) = lim.process(&frame, gain_db);
            assert!(out.iter().all(|s| s.is_finite() && s.abs() <= 0.99));
            if t > 0 {
                let boundary_step = (out[0] - prev_end).abs();
                assert!(
                    boundary_step < 0.08,
                    "frame {t} boundary discontinuity {boundary_step} (prev_end={prev_end}, cur_start={}, prev_step={prev_step})",
                    out[0]
                );
            }
            prev_end = out[959];
            prev_step = (out[959] - out[958]).abs();
        }
    }

    #[test]
    fn config_clamps() {
        let c = AgcConfig {
            target_db: 0.0,
            max_gain_db: 99.0,
            min_gain_db: -99.0,
            gate_prob: 5.0,
            ..AgcConfig::default()
        }
        .clamped();
        assert_eq!(c.target_db, -6.0);
        assert_eq!(c.max_gain_db, 40.0);
        assert_eq!(c.min_gain_db, -24.0);
        assert_eq!(c.gate_prob, 0.95);
    }
}
