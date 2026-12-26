//! `RealtimeBusLimiter`（C++ 116 行 / 3 个导出函数）。
//!
//! 1 ms 前瞻限幅器。`exp`/`pow`/`lround` 只在 `create()` 控制面调用一次，
//! `process()` 热路径零超越函数；但 L96 的指数释放递推是多步反馈，
//! 单步差 1 ulp 会累积 → B 档（≤4 ulp / -130 dBFS）。
//!
//! 舍入配对：C++ `std::lround`（半数远离零）↔ `f64::round`。

use crate::libm_compat::{exp_f32, lround, pow_f32};
use crate::util::cpp_max;

const CHANNELS: usize = 2;
const LOOK_AHEAD_MILLISECONDS: f32 = 1.0;
const MAXIMUM_SAMPLE_RATE: f32 = 768_000.0;

#[inline]
fn coefficient(milliseconds: f32, sample_rate: f32) -> f32 {
    exp_f32(-1.0 / (sample_rate * milliseconds / 1000.0))
}

/// 设备总线限幅器。
pub struct BusLimiter {
    threshold: f32,
    minimum_gain: f32,
    release_coefficient: f32,
    current_gain: f32,
    attack_target_gain: f32,
    attack_step: f32,
    attack_frames_remaining: u32,
    lookahead_frames: u32,
    buffered_frames: u32,
    write_frame: u32,
    delay_line: Vec<f32>,
}

impl BusLimiter {
    /// 控制面创建。参数非法或分配失败 → `None`。
    pub fn new(sample_rate: f32, threshold: f32, max_reduction_db: f32) -> Option<Self> {
        if !sample_rate.is_finite()
            || !(1.0..=MAXIMUM_SAMPLE_RATE).contains(&sample_rate)
            || !threshold.is_finite()
            || threshold <= 0.0
            || threshold > 1.0
            || !max_reduction_db.is_finite()
            || !(0.0..=120.0).contains(&max_reduction_db)
        {
            return None;
        }
        let rate = sample_rate;
        let safe_threshold = threshold;
        let safe_reduction = max_reduction_db;
        let lookahead_frames = cpp_max(
            1_u32,
            u32::try_from(lround(f64::from(rate * LOOK_AHEAD_MILLISECONDS / 1000.0)))
                .unwrap_or(u32::MAX),
        );
        let sample_count = (lookahead_frames as usize).checked_mul(CHANNELS)?;
        let delay_line = crate::util::try_zeroed_f32(sample_count)?;
        Some(Self {
            threshold: safe_threshold,
            minimum_gain: pow_f32(10.0, -safe_reduction / 20.0),
            release_coefficient: coefficient(50.0, rate),
            current_gain: 1.0,
            attack_target_gain: 1.0,
            attack_step: 0.0,
            attack_frames_remaining: 0,
            lookahead_frames,
            buffered_frames: 0,
            write_frame: 0,
            delay_line,
        })
    }

    /// 前瞻帧数（1 ms）。
    #[inline]
    pub fn lookahead_frames(&self) -> u32 {
        self.lookahead_frames
    }

    /// 就地对交互立体声总线限幅。
    #[allow(
        clippy::arithmetic_side_effects,
        reason = "Stereo sample indexes are derived from frame counts and guarded by slice access."
    )]
    pub fn process(&mut self, interleaved_stereo: &mut [f32], frame_count: u32) {
        if frame_count == 0 {
            return;
        }
        let sample_count = (frame_count as usize).saturating_mul(CHANNELS);
        let Some(samples) = interleaved_stereo.get_mut(..sample_count) else {
            return;
        };
        for frame in 0..frame_count as usize {
            let sample_index = frame.saturating_mul(CHANNELS);
            let (Some(&raw_left), Some(&raw_right)) =
                (samples.get(sample_index), samples.get(sample_index + 1))
            else {
                return;
            };
            let left = if raw_left.is_finite() { raw_left } else { 0.0 };
            let right = if raw_right.is_finite() {
                raw_right
            } else {
                0.0
            };
            let peak = cpp_max(left.abs(), right.abs());
            let target_gain = if peak > self.threshold {
                cpp_max(self.minimum_gain, self.threshold / peak)
            } else {
                1.0
            };

            // 延迟帧在 1 ms 后才输出。若启动期间出现更强峰值，保留剩余
            // 启动帧数（不重置为完整 lookahead），确保前一个峰值离开延迟线时
            // 增益已达到目标，避免过冲和回调边界台阶。
            if target_gain < self.current_gain
                && (self.attack_frames_remaining == 0 || target_gain < self.attack_target_gain)
            {
                if self.attack_frames_remaining == 0 {
                    self.attack_frames_remaining = self.lookahead_frames;
                }
                self.attack_target_gain = target_gain;
                self.attack_step =
                    (target_gain - self.current_gain) / (self.attack_frames_remaining as f32);
            }
            let attacking = self.attack_frames_remaining > 0;
            if attacking {
                self.current_gain += self.attack_step;
                self.attack_frames_remaining = self.attack_frames_remaining.wrapping_sub(1);
                if self.attack_frames_remaining == 0 {
                    self.current_gain = self.attack_target_gain;
                }
            }
            self.current_gain = crate::libm_compat::flush_subnormal(self.current_gain);

            let delayed_index = (self.write_frame as usize).saturating_mul(CHANNELS);
            let (Some(&delayed_left), Some(&delayed_right)) = (
                self.delay_line.get(delayed_index),
                self.delay_line.get(delayed_index + 1),
            ) else {
                return;
            };
            if let Some(slot) = self.delay_line.get_mut(delayed_index) {
                *slot = left;
            }
            if let Some(slot) = self.delay_line.get_mut(delayed_index + 1) {
                *slot = right;
            }
            self.write_frame = (self.write_frame.wrapping_add(1)) % self.lookahead_frames;

            if self.buffered_frames < self.lookahead_frames {
                self.buffered_frames = self.buffered_frames.wrapping_add(1);
                if let Some(slot) = samples.get_mut(sample_index) {
                    *slot = 0.0;
                }
                if let Some(slot) = samples.get_mut(sample_index + 1) {
                    *slot = 0.0;
                }
            } else {
                let gain = self.current_gain;
                if let Some(slot) = samples.get_mut(sample_index) {
                    *slot = delayed_left * gain;
                }
                if let Some(slot) = samples.get_mut(sample_index + 1) {
                    *slot = delayed_right * gain;
                }
            }
            if !attacking {
                self.current_gain += (1.0 - self.current_gain) * (1.0 - self.release_coefficient);
                self.current_gain = crate::libm_compat::flush_subnormal(self.current_gain);
            }
        }
    }
}

#[cfg(all(test, not(feature = "loom")))]
mod tests {
    use super::BusLimiter;

    #[test]
    fn rejects_non_finite_and_out_of_range_parameters() {
        assert!(BusLimiter::new(f32::NAN, 0.944, 12.0).is_none());
        assert!(BusLimiter::new(f32::INFINITY, 0.944, 12.0).is_none());
        assert!(BusLimiter::new(48_000.0, f32::NAN, 12.0).is_none());
        assert!(BusLimiter::new(48_000.0, 1.01, 12.0).is_none());
        assert!(BusLimiter::new(48_000.0, 0.944, f32::INFINITY).is_none());
        assert!(BusLimiter::new(48_000.0, 0.944, -1.0).is_none());
    }

    #[test]
    fn first_lookahead_frames_are_silent() {
        let mut limiter = BusLimiter::new(48_000.0, 0.944, 12.0).expect("limiter");
        assert_eq!(limiter.lookahead_frames(), 48);
        let mut bus = vec![1.0_f32; 48 * 2];
        limiter.process(&mut bus, 48);
        assert!(bus.iter().all(|sample| *sample == 0.0));
        let mut bus = vec![1.0_f32; 48 * 2];
        limiter.process(&mut bus, 48);
        assert!(bus.iter().all(|sample| *sample > 0.0));
    }

    #[test]
    fn clamps_loud_input() {
        let mut limiter = BusLimiter::new(48_000.0, 0.5, 12.0).expect("limiter");
        let mut bus = vec![4.0_f32; 48 * 2];
        limiter.process(&mut bus, 48);
        let mut bus = vec![4.0_f32; 480 * 2];
        limiter.process(&mut bus, 480);
        let peak = bus.iter().fold(0.0_f32, |a, b| a.max(b.abs()));
        assert!(peak <= 1.2, "peak {peak}");
    }

    #[test]
    fn rejects_excessive_sample_rate_and_sanitizes_nan() {
        assert!(BusLimiter::new(768_001.0, 0.944, 12.0).is_none());
        let mut limiter = BusLimiter::new(48_000.0, 0.5, 12.0).expect("limiter");
        let mut bus = vec![0.0_f32; 96 * 2];
        bus[0] = f32::NAN;
        bus[1] = 10.0;
        limiter.process(&mut bus, 96);
        assert!(bus.iter().all(|sample| sample.is_finite()));
        // 10.0 clamped by max_gain_reduction_db = 12 dB -> ~2.512 (not bypassed as 10.0).
        let peak = bus.iter().fold(0.0_f32, |a, b| a.max(b.abs()));
        assert!(peak <= 2.6, "peak {peak}");
    }

    #[test]
    fn stronger_peak_during_attack_does_not_reset_lookahead_and_overshoot() {
        let mut limiter = BusLimiter::new(48_000.0, 0.5, 50.0).expect("limiter");
        let mut bus = vec![0.0_f32; 128 * 2];
        bus[0] = 2.0;
        bus[20 * 2] = 2.1;
        limiter.process(&mut bus, 128);
        let delayed_first_peak = bus[48 * 2].abs();
        assert!(
            delayed_first_peak <= 0.55,
            "first peak overshot: {delayed_first_peak}"
        );
    }
}
