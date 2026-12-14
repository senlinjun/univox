//! Lock-free, zero-allocation real-time audio DSP node graph for Univox plugins.
//!
//! Two targets exist:
//! - [`DspTarget::Mic`]: runs mono at 48 kHz inside [`crate::mic_pipeline::MicPipeline`]
//!   after RNNoise/AGC/VAD and right before Opus encoding.
//! - [`DspTarget::Playback`]: runs stereo at 48 kHz inside `gen_output_mix_frame`
//!   (the `cpal` real-time callback) after voice mixing/attenuation and before SFX.
//!
//! Configuration updates arrive from plugins via [`set_plugin_dsp`] / [`clear_plugin_dsp`],
//! which flatten the active chains into an [`ArcSwap`] snapshot and bump an atomic
//! generation counter. Audio threads only read the atomic generation counter per
//! 20 ms frame and never block on a mutex or allocate during steady-state processing.

use arc_swap::ArcSwap;
use once_cell::sync::Lazy;
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::f32::consts::PI;
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};
use std::sync::Arc;

const SAMPLE_RATE: f32 = 48_000.0;
const MAX_NODES_PER_PLUGIN: usize = 16;
/// 500 ms at 48 kHz — fixed preallocation per DelayEcho node on config rebuild.
const MAX_DELAY_SAMPLES: usize = 24_000;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum DspTarget {
    Mic,
    Playback,
}

#[derive(Debug, Clone, Copy, PartialEq, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum BiquadMode {
    LowPass,
    HighPass,
    BandPass,
    PeakEq,
    LowShelf,
    HighShelf,
}

#[derive(Debug, Clone, PartialEq, Deserialize, Serialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum DspNodeConfig {
    Gain {
        db: f32,
    },
    Biquad {
        mode: BiquadMode,
        freq_hz: f32,
        #[serde(default = "default_q")]
        q: f32,
        #[serde(default)]
        gain_db: f32,
    },
    RingMod {
        freq_hz: f32,
        #[serde(default = "default_mix")]
        mix: f32,
    },
    BitCrush {
        #[serde(default = "default_bits")]
        bits: u8,
        #[serde(default = "default_downsample")]
        downsample: u8,
        #[serde(default = "default_mix")]
        mix: f32,
    },
    DelayEcho {
        delay_ms: f32,
        #[serde(default = "default_feedback")]
        feedback: f32,
        #[serde(default = "default_echo_mix")]
        mix: f32,
    },
    StereoPan {
        pan: f32,
    },
}

fn default_q() -> f32 {
    0.707
}
fn default_mix() -> f32 {
    1.0
}
fn default_bits() -> u8 {
    6
}
fn default_downsample() -> u8 {
    4
}
fn default_feedback() -> f32 {
    0.35
}
fn default_echo_mix() -> f32 {
    0.3
}

impl DspNodeConfig {
    fn sanitized(&self) -> Self {
        match *self {
            Self::Gain { db } => Self::Gain {
                db: if db.is_finite() { db.clamp(-48.0, 24.0) } else { 0.0 },
            },
            Self::Biquad {
                mode,
                freq_hz,
                q,
                gain_db,
            } => Self::Biquad {
                mode,
                freq_hz: if freq_hz.is_finite() {
                    freq_hz.clamp(20.0, 20_000.0)
                } else {
                    1000.0
                },
                q: if q.is_finite() { q.clamp(0.1, 20.0) } else { 0.707 },
                gain_db: if gain_db.is_finite() {
                    gain_db.clamp(-24.0, 24.0)
                } else {
                    0.0
                },
            },
            Self::RingMod { freq_hz, mix } => Self::RingMod {
                freq_hz: if freq_hz.is_finite() {
                    freq_hz.clamp(1.0, 4_000.0)
                } else {
                    120.0
                },
                mix: if mix.is_finite() { mix.clamp(0.0, 1.0) } else { 1.0 },
            },
            Self::BitCrush {
                bits,
                downsample,
                mix,
            } => Self::BitCrush {
                bits: bits.clamp(1, 16),
                downsample: downsample.clamp(1, 32),
                mix: if mix.is_finite() { mix.clamp(0.0, 1.0) } else { 1.0 },
            },
            Self::DelayEcho {
                delay_ms,
                feedback,
                mix,
            } => Self::DelayEcho {
                delay_ms: if delay_ms.is_finite() {
                    delay_ms.clamp(1.0, 500.0)
                } else {
                    150.0
                },
                feedback: if feedback.is_finite() {
                    feedback.clamp(0.0, 0.85)
                } else {
                    0.3
                },
                mix: if mix.is_finite() { mix.clamp(0.0, 1.0) } else { 0.3 },
            },
            Self::StereoPan { pan } => Self::StereoPan {
                pan: if pan.is_finite() {
                    pan.clamp(-1.0, 1.0)
                } else {
                    0.0
                },
            },
        }
    }
}

static DSP_REGISTRY: Lazy<Mutex<HashMap<(String, DspTarget), Vec<DspNodeConfig>>>> =
    Lazy::new(|| Mutex::new(HashMap::new()));

static DSP_CHAIN_MIC: Lazy<ArcSwap<Vec<DspNodeConfig>>> =
    Lazy::new(|| ArcSwap::from_pointee(Vec::new()));
static DSP_CHAIN_OUT: Lazy<ArcSwap<Vec<DspNodeConfig>>> =
    Lazy::new(|| ArcSwap::from_pointee(Vec::new()));

static MIC_DSP_GEN: AtomicU64 = AtomicU64::new(0);
static OUT_DSP_GEN: AtomicU64 = AtomicU64::new(0);

static PLAYBACK_RMS_L: AtomicU32 = AtomicU32::new(0);
static PLAYBACK_RMS_R: AtomicU32 = AtomicU32::new(0);

fn rebuild_target(reg: &HashMap<(String, DspTarget), Vec<DspNodeConfig>>, target: DspTarget) {
    let mut keys: Vec<&String> = reg
        .keys()
        .filter(|(_, t)| *t == target)
        .map(|(id, _)| id)
        .collect();
    keys.sort();

    let mut flat = Vec::new();
    for id in keys {
        if let Some(nodes) = reg.get(&(id.clone(), target)) {
            flat.extend(nodes.iter().cloned());
        }
    }

    match target {
        DspTarget::Mic => {
            DSP_CHAIN_MIC.store(Arc::new(flat));
            MIC_DSP_GEN.fetch_add(1, Ordering::Release);
        }
        DspTarget::Playback => {
            DSP_CHAIN_OUT.store(Arc::new(flat));
            OUT_DSP_GEN.fetch_add(1, Ordering::Release);
        }
    }
}

/// Replaces the DSP chain owned by `plugin_id` for `target`.
pub fn set_plugin_dsp(plugin_id: &str, target: DspTarget, nodes: Vec<DspNodeConfig>) {
    let clean: Vec<DspNodeConfig> = nodes
        .into_iter()
        .take(MAX_NODES_PER_PLUGIN)
        .map(|n| n.sanitized())
        .collect();
    let mut reg = DSP_REGISTRY.lock();
    if clean.is_empty() {
        reg.remove(&(plugin_id.to_string(), target));
    } else {
        reg.insert((plugin_id.to_string(), target), clean);
    }
    rebuild_target(&reg, target);
}

/// Removes all DSP nodes registered by `plugin_id` across both targets.
pub fn clear_plugin_dsp(plugin_id: &str) {
    let mut reg = DSP_REGISTRY.lock();
    let had_mic = reg.remove(&(plugin_id.to_string(), DspTarget::Mic)).is_some();
    let had_out = reg
        .remove(&(plugin_id.to_string(), DspTarget::Playback))
        .is_some();
    if had_mic {
        rebuild_target(&reg, DspTarget::Mic);
    }
    if had_out {
        rebuild_target(&reg, DspTarget::Playback);
    }
}

/// Publishes the latest post-DSP playback RMS levels from the audio callback.
#[inline]
pub fn publish_playback_rms(left: f32, right: f32) {
    PLAYBACK_RMS_L.store(left.to_bits(), Ordering::Relaxed);
    PLAYBACK_RMS_R.store(right.to_bits(), Ordering::Relaxed);
}

/// Reads the latest post-DSP playback RMS levels `(left, right)`.
#[inline]
pub fn read_playback_rms() -> (f32, f32) {
    (
        f32::from_bits(PLAYBACK_RMS_L.load(Ordering::Relaxed)),
        f32::from_bits(PLAYBACK_RMS_R.load(Ordering::Relaxed)),
    )
}

#[derive(Clone)]
struct BiquadCoeffs {
    b0: f32,
    b1: f32,
    b2: f32,
    a1: f32,
    a2: f32,
}

impl BiquadCoeffs {
    fn from_config(mode: BiquadMode, freq_hz: f32, q: f32, gain_db: f32) -> Self {
        let w0 = 2.0 * PI * freq_hz / SAMPLE_RATE;
        let cos_w0 = w0.cos();
        let sin_w0 = w0.sin();
        let alpha = sin_w0 / (2.0 * q);
        let a_lin = 10.0_f32.powf(gain_db / 40.0);

        let (b0, b1, b2, a0, a1, a2) = match mode {
            BiquadMode::LowPass => (
                (1.0 - cos_w0) * 0.5,
                1.0 - cos_w0,
                (1.0 - cos_w0) * 0.5,
                1.0 + alpha,
                -2.0 * cos_w0,
                1.0 - alpha,
            ),
            BiquadMode::HighPass => (
                (1.0 + cos_w0) * 0.5,
                -(1.0 + cos_w0),
                (1.0 + cos_w0) * 0.5,
                1.0 + alpha,
                -2.0 * cos_w0,
                1.0 - alpha,
            ),
            BiquadMode::BandPass => (
                alpha,
                0.0,
                -alpha,
                1.0 + alpha,
                -2.0 * cos_w0,
                1.0 - alpha,
            ),
            BiquadMode::PeakEq => (
                1.0 + alpha * a_lin,
                -2.0 * cos_w0,
                1.0 - alpha * a_lin,
                1.0 + alpha / a_lin,
                -2.0 * cos_w0,
                1.0 - alpha / a_lin,
            ),
            BiquadMode::LowShelf => {
                let two_sqrt_a_alpha = 2.0 * a_lin.sqrt() * alpha;
                (
                    a_lin * ((a_lin + 1.0) - (a_lin - 1.0) * cos_w0 + two_sqrt_a_alpha),
                    2.0 * a_lin * ((a_lin - 1.0) - (a_lin + 1.0) * cos_w0),
                    a_lin * ((a_lin + 1.0) - (a_lin - 1.0) * cos_w0 - two_sqrt_a_alpha),
                    (a_lin + 1.0) + (a_lin - 1.0) * cos_w0 + two_sqrt_a_alpha,
                    -2.0 * ((a_lin - 1.0) + (a_lin + 1.0) * cos_w0),
                    (a_lin + 1.0) + (a_lin - 1.0) * cos_w0 - two_sqrt_a_alpha,
                )
            }
            BiquadMode::HighShelf => {
                let two_sqrt_a_alpha = 2.0 * a_lin.sqrt() * alpha;
                (
                    a_lin * ((a_lin + 1.0) + (a_lin - 1.0) * cos_w0 + two_sqrt_a_alpha),
                    -2.0 * a_lin * ((a_lin - 1.0) + (a_lin + 1.0) * cos_w0),
                    a_lin * ((a_lin + 1.0) + (a_lin - 1.0) * cos_w0 - two_sqrt_a_alpha),
                    (a_lin + 1.0) - (a_lin - 1.0) * cos_w0 + two_sqrt_a_alpha,
                    2.0 * ((a_lin - 1.0) - (a_lin + 1.0) * cos_w0),
                    (a_lin + 1.0) - (a_lin - 1.0) * cos_w0 - two_sqrt_a_alpha,
                )
            }
        };

        let inv_a0 = if a0.abs() > 1e-12 { 1.0 / a0 } else { 1.0 };
        Self {
            b0: b0 * inv_a0,
            b1: b1 * inv_a0,
            b2: b2 * inv_a0,
            a1: a1 * inv_a0,
            a2: a2 * inv_a0,
        }
    }
}

#[derive(Default, Clone)]
struct BiquadChannelState {
    z1: f32,
    z2: f32,
}

impl BiquadChannelState {
    #[inline]
    fn process(&mut self, x: f32, c: &BiquadCoeffs) -> f32 {
        let y = c.b0 * x + self.z1;
        self.z1 = c.b1 * x - c.a1 * y + self.z2;
        self.z2 = c.b2 * x - c.a2 * y;
        if y.is_finite() {
            y
        } else {
            self.z1 = 0.0;
            self.z2 = 0.0;
            0.0
        }
    }
}

enum DspNodeRuntime {
    Gain {
        linear: f32,
    },
    Biquad {
        coeffs: BiquadCoeffs,
        l: BiquadChannelState,
        r: BiquadChannelState,
    },
    RingMod {
        phase: f32,
        phase_inc: f32,
        mix: f32,
    },
    BitCrush {
        levels: f32,
        downsample: u8,
        mix: f32,
        hold_count: u8,
        held_l: f32,
        held_r: f32,
    },
    DelayEcho {
        buf_l: Vec<f32>,
        buf_r: Vec<f32>,
        delay_samples: usize,
        write_pos: usize,
        feedback: f32,
        mix: f32,
    },
    StereoPan {
        gain_l: f32,
        gain_r: f32,
    },
}

impl DspNodeRuntime {
    fn from_config(cfg: &DspNodeConfig) -> Self {
        match *cfg {
            DspNodeConfig::Gain { db } => Self::Gain {
                linear: 10.0_f32.powf(db / 20.0),
            },
            DspNodeConfig::Biquad {
                mode,
                freq_hz,
                q,
                gain_db,
            } => Self::Biquad {
                coeffs: BiquadCoeffs::from_config(mode, freq_hz, q, gain_db),
                l: BiquadChannelState::default(),
                r: BiquadChannelState::default(),
            },
            DspNodeConfig::RingMod { freq_hz, mix } => Self::RingMod {
                phase: 0.0,
                phase_inc: 2.0 * PI * freq_hz / SAMPLE_RATE,
                mix,
            },
            DspNodeConfig::BitCrush {
                bits,
                downsample,
                mix,
            } => Self::BitCrush {
                levels: (1u32 << (bits.saturating_sub(1))) as f32,
                downsample,
                mix,
                hold_count: 0,
                held_l: 0.0,
                held_r: 0.0,
            },
            DspNodeConfig::DelayEcho {
                delay_ms,
                feedback,
                mix,
            } => {
                let delay_samples = ((delay_ms * SAMPLE_RATE / 1000.0).round() as usize)
                    .clamp(1, MAX_DELAY_SAMPLES - 1);
                Self::DelayEcho {
                    buf_l: vec![0.0; MAX_DELAY_SAMPLES],
                    buf_r: vec![0.0; MAX_DELAY_SAMPLES],
                    delay_samples,
                    write_pos: 0,
                    feedback,
                    mix,
                }
            }
            DspNodeConfig::StereoPan { pan } => {
                let p = pan.clamp(-1.0, 1.0);
                Self::StereoPan {
                    gain_l: if p <= 0.0 { 1.0 } else { 1.0 - p },
                    gain_r: if p >= 0.0 { 1.0 } else { 1.0 + p },
                }
            }
        }
    }

    fn process_mono(&mut self, buf: &mut [f32]) {
        match self {
            Self::Gain { linear } => {
                for s in buf {
                    *s *= *linear;
                }
            }
            Self::Biquad { coeffs, l, .. } => {
                for s in buf {
                    *s = l.process(*s, coeffs);
                }
            }
            Self::RingMod {
                phase,
                phase_inc,
                mix,
            } => {
                let m = *mix;
                for s in buf {
                    let mod_sig = phase.sin();
                    *phase += *phase_inc;
                    if *phase > 2.0 * PI {
                        *phase -= 2.0 * PI;
                    }
                    let dry = *s;
                    let wet = dry * mod_sig;
                    *s = dry * (1.0 - m) + wet * m;
                }
            }
            Self::BitCrush {
                levels,
                downsample,
                mix,
                hold_count,
                held_l,
                ..
            } => {
                let m = *mix;
                let lv = *levels;
                for s in buf {
                    if *hold_count == 0 {
                        *held_l = (*s * lv).round() / lv;
                    }
                    *hold_count = (*hold_count + 1) % *downsample;
                    *s = *s * (1.0 - m) + *held_l * m;
                }
            }
            Self::DelayEcho {
                buf_l,
                delay_samples,
                write_pos,
                feedback,
                mix,
                ..
            } => {
                let len = buf_l.len();
                let d = *delay_samples;
                let fb = *feedback;
                let m = *mix;
                for s in buf {
                    let read_pos = (*write_pos + len - d) % len;
                    let delayed = buf_l[read_pos];
                    let dry = *s;
                    buf_l[*write_pos] = (dry + delayed * fb).clamp(-2.0, 2.0);
                    *write_pos = (*write_pos + 1) % len;
                    *s = dry * (1.0 - m) + delayed * m;
                }
            }
            Self::StereoPan { .. } => {
                // Stereo pan is a no-op on mono uplink frames.
            }
        }
    }

    fn process_stereo(&mut self, left: &mut [f32], right: &mut [f32]) {
        let n = left.len().min(right.len());
        match self {
            Self::Gain { linear } => {
                for i in 0..n {
                    left[i] *= *linear;
                    right[i] *= *linear;
                }
            }
            Self::Biquad { coeffs, l, r } => {
                for i in 0..n {
                    left[i] = l.process(left[i], coeffs);
                    right[i] = r.process(right[i], coeffs);
                }
            }
            Self::RingMod {
                phase,
                phase_inc,
                mix,
            } => {
                let m = *mix;
                for i in 0..n {
                    let mod_sig = phase.sin();
                    *phase += *phase_inc;
                    if *phase > 2.0 * PI {
                        *phase -= 2.0 * PI;
                    }
                    left[i] = left[i] * (1.0 - m) + (left[i] * mod_sig) * m;
                    right[i] = right[i] * (1.0 - m) + (right[i] * mod_sig) * m;
                }
            }
            Self::BitCrush {
                levels,
                downsample,
                mix,
                hold_count,
                held_l,
                held_r,
            } => {
                let m = *mix;
                let lv = *levels;
                for i in 0..n {
                    if *hold_count == 0 {
                        *held_l = (left[i] * lv).round() / lv;
                        *held_r = (right[i] * lv).round() / lv;
                    }
                    *hold_count = (*hold_count + 1) % *downsample;
                    left[i] = left[i] * (1.0 - m) + *held_l * m;
                    right[i] = right[i] * (1.0 - m) + *held_r * m;
                }
            }
            Self::DelayEcho {
                buf_l,
                buf_r,
                delay_samples,
                write_pos,
                feedback,
                mix,
            } => {
                let len = buf_l.len();
                let d = *delay_samples;
                let fb = *feedback;
                let m = *mix;
                for i in 0..n {
                    let read_pos = (*write_pos + len - d) % len;
                    let dl = buf_l[read_pos];
                    let dr = buf_r[read_pos];
                    let dry_l = left[i];
                    let dry_r = right[i];
                    buf_l[*write_pos] = (dry_l + dl * fb).clamp(-2.0, 2.0);
                    buf_r[*write_pos] = (dry_r + dr * fb).clamp(-2.0, 2.0);
                    *write_pos = (*write_pos + 1) % len;
                    left[i] = dry_l * (1.0 - m) + dl * m;
                    right[i] = dry_r * (1.0 - m) + dr * m;
                }
            }
            Self::StereoPan { gain_l, gain_r } => {
                for i in 0..n {
                    left[i] *= *gain_l;
                    right[i] *= *gain_r;
                }
            }
        }
    }
}

/// Thread-local DSP execution state owned by the audio pipeline / callback.
pub struct DspChainState {
    last_gen: u64,
    nodes: Vec<DspNodeRuntime>,
}

impl Default for DspChainState {
    fn default() -> Self {
        Self::new()
    }
}

impl DspChainState {
    pub fn new() -> Self {
        Self {
            last_gen: 0,
            nodes: Vec::new(),
        }
    }

    fn sync_mic(&mut self) {
        let gen = MIC_DSP_GEN.load(Ordering::Acquire);
        if gen != self.last_gen {
            let cfg = DSP_CHAIN_MIC.load();
            self.nodes = cfg.iter().map(DspNodeRuntime::from_config).collect();
            self.last_gen = gen;
        }
    }

    fn sync_playback(&mut self) {
        let gen = OUT_DSP_GEN.load(Ordering::Acquire);
        if gen != self.last_gen {
            let cfg = DSP_CHAIN_OUT.load();
            self.nodes = cfg.iter().map(DspNodeRuntime::from_config).collect();
            self.last_gen = gen;
        }
    }

    /// Synchronizes any pending mic DSP graph changes and processes a mono frame in-place.
    pub fn sync_and_process_mono(&mut self, buf: &mut [f32]) {
        self.sync_mic();
        if self.nodes.is_empty() {
            return;
        }
        for node in &mut self.nodes {
            node.process_mono(buf);
        }
        for s in buf {
            *s = if s.is_finite() {
                s.clamp(-1.0, 1.0)
            } else {
                0.0
            };
        }
    }

    /// Synchronizes any pending playback DSP graph changes and processes stereo frames in-place.
    pub fn sync_and_process_stereo(&mut self, left: &mut [f32], right: &mut [f32]) {
        self.sync_playback();
        if self.nodes.is_empty() {
            return;
        }
        for node in &mut self.nodes {
            node.process_stereo(left, right);
        }
        for s in left.iter_mut() {
            *s = if s.is_finite() {
                s.clamp(-1.0, 1.0)
            } else {
                0.0
            };
        }
        for s in right.iter_mut() {
            *s = if s.is_finite() {
                s.clamp(-1.0, 1.0)
            } else {
                0.0
            };
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    static TEST_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

    fn sine_buf(freq: f32, len: usize, amp: f32) -> Vec<f32> {
        (0..len)
            .map(|i| amp * (2.0 * PI * freq * i as f32 / SAMPLE_RATE).sin())
            .collect()
    }

    fn rms(buf: &[f32]) -> f32 {
        (buf.iter().map(|s| s * s).sum::<f32>() / buf.len() as f32).sqrt()
    }

    #[test]
    fn gain_and_biquad_lowpass_work_and_stay_finite() {
        let _g = TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        clear_plugin_dsp("test.dsp");

        set_plugin_dsp(
            "test.dsp",
            DspTarget::Mic,
            vec![
                DspNodeConfig::Gain { db: 6.0 },
                DspNodeConfig::Biquad {
                    mode: BiquadMode::LowPass,
                    freq_hz: 600.0,
                    q: 0.707,
                    gain_db: 0.0,
                },
            ],
        );

        let mut chain = DspChainState::new();
        let mut low = sine_buf(200.0, 960, 0.2);
        let low_in_rms = rms(&low);
        chain.sync_and_process_mono(&mut low);
        assert!(low.iter().all(|s| s.is_finite()));
        assert!(rms(&low) > low_in_rms * 1.4, "200 Hz should gain ~+6dB");

        let mut high = sine_buf(8_000.0, 960, 0.2);
        let high_in_rms = rms(&high);
        let mut chain2 = DspChainState::new();
        chain2.sync_and_process_mono(&mut high);
        assert!(
            rms(&high) < high_in_rms * 0.15,
            "8 kHz should be strongly attenuated by 600 Hz lowpass"
        );

        clear_plugin_dsp("test.dsp");
    }

    #[test]
    fn ring_mod_bitcrush_delay_and_stereo_pan_hotswap() {
        let _g = TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        clear_plugin_dsp("test.fx");

        set_plugin_dsp(
            "test.fx",
            DspTarget::Playback,
            vec![
                DspNodeConfig::RingMod {
                    freq_hz: 150.0,
                    mix: 0.5,
                },
                DspNodeConfig::BitCrush {
                    bits: 5,
                    downsample: 4,
                    mix: 0.8,
                },
                DspNodeConfig::DelayEcho {
                    delay_ms: 20.0,
                    feedback: 0.4,
                    mix: 0.5,
                },
                DspNodeConfig::StereoPan { pan: -1.0 },
            ],
        );

        let mut out_chain = DspChainState::new();
        let mut l = sine_buf(440.0, 960, 0.3);
        let mut r = sine_buf(440.0, 960, 0.3);
        out_chain.sync_and_process_stereo(&mut l, &mut r);

        assert!(l.iter().all(|s| s.is_finite() && *s >= -1.0 && *s <= 1.0));
        assert!(rms(&l) > 0.01);
        assert!(rms(&r) < 1e-6, "pan=-1.0 should silence right channel");

        clear_plugin_dsp("test.fx");
        let mut l2 = vec![0.25_f32; 960];
        let mut r2 = vec![0.25_f32; 960];
        out_chain.sync_and_process_stereo(&mut l2, &mut r2);
        assert!((l2[0] - 0.25).abs() < 1e-6 && (r2[0] - 0.25).abs() < 1e-6);
    }
}
