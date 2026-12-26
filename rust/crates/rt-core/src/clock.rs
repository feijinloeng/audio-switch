//! `ClockDomainBridge`（C++ 128 行 / 5 个导出函数）。
//!
//! PI 控制环。`std::clamp` 上下界照抄，`isfinite` 校验顺序不能改。
//! 纯 f64 `+ - * /`，B 档对拍。

use crate::util::cpp_clamp;

const INTERNAL_SAMPLE_RATE: f64 = 48_000.0;
const MINIMUM_SAMPLE_RATE: f64 = 1.0;
const MAXIMUM_SAMPLE_RATE: f64 = 768_000.0;
const MAXIMUM_GAIN: f64 = 1_000.0;
const STEADY_LIMIT: f64 = 0.001;
const RECOVERY_LIMIT: f64 = 0.005;
const INTEGRAL_LIMIT: f64 = 1.0;
const LEGACY_UPDATE_FRAMES: u32 = 480;
const RATIO_SLEW_PPM_PER_SECOND: f64 = 5_000.0;

/// 输出/输入比率控制器。
pub struct ClockBridge {
    nominal_ratio: f64,
    target_fill_frames: u32,
    target_nominal_rate: f64,
    proportional_gain: f64,
    integral_gain: f64,
    integral_error: f64,
    last_correction: f64,
}

impl ClockBridge {
    /// 控制面创建。参数非法 → `None`（与 C++ 的 `nullptr` 对齐）。
    pub fn new(
        target_nominal_rate: f64,
        target_fill_frames: u32,
        proportional_gain: f64,
        integral_gain: f64,
    ) -> Option<Self> {
        if !target_nominal_rate.is_finite()
            || !(MINIMUM_SAMPLE_RATE..=MAXIMUM_SAMPLE_RATE).contains(&target_nominal_rate)
            || target_fill_frames == 0
            || !proportional_gain.is_finite()
            || !(0.0..=MAXIMUM_GAIN).contains(&proportional_gain)
            || !integral_gain.is_finite()
            || !(0.0..=MAXIMUM_GAIN).contains(&integral_gain)
        {
            return None;
        }
        Some(Self {
            nominal_ratio: target_nominal_rate / INTERNAL_SAMPLE_RATE,
            target_fill_frames,
            target_nominal_rate,
            proportional_gain,
            integral_gain,
            integral_error: 0.0,
            last_correction: 0.0,
        })
    }

    /// 清空积分与上一拍修正。
    #[inline]
    pub fn reset(&mut self) {
        self.integral_error = 0.0;
        self.last_correction = 0.0;
    }

    /// 旧版固定 480 帧更新间隔。
    #[inline]
    pub fn update(&mut self, current_fill_frames: u32, recovering: bool) -> f64 {
        self.update_for_frames(current_fill_frames, recovering, LEGACY_UPDATE_FRAMES)
    }

    /// 帧数感知的 PI 更新。稳态 ±1,000 ppm，恢复态 ±5,000 ppm，
    /// 修正量按 5,000 ppm/s 斜率限制。
    pub fn update_for_frames(
        &mut self,
        current_fill_frames: u32,
        recovering: bool,
        output_frames: u32,
    ) -> f64 {
        if output_frames == 0 {
            return self.nominal_ratio * (1.0 + self.last_correction);
        }
        let normalized_error = (f64::from(current_fill_frames)
            - f64::from(self.target_fill_frames))
            / f64::from(self.target_fill_frames);
        let update_scale = (f64::from(output_frames) / self.target_nominal_rate)
            / (f64::from(LEGACY_UPDATE_FRAMES) / INTERNAL_SAMPLE_RATE);
        let raw_integral = self.integral_error + normalized_error * update_scale;
        let candidate_integral = if raw_integral.is_finite() {
            cpp_clamp(raw_integral, -INTEGRAL_LIMIT, INTEGRAL_LIMIT)
        } else {
            self.integral_error
        };
        let limit = if recovering {
            RECOVERY_LIMIT
        } else {
            STEADY_LIMIT
        };
        let candidate_correction =
            -(self.proportional_gain * normalized_error + self.integral_gain * candidate_integral);
        if !candidate_correction.is_finite() {
            return self.nominal_ratio * (1.0 + self.last_correction);
        }
        let drives_further_into_saturation = (candidate_correction < -limit
            && normalized_error > 0.0)
            || (candidate_correction > limit && normalized_error < 0.0);
        // 抗积分饱和：请求修正已触界且当前填充误差会继续向外推时，
        // 保留上一拍积分状态，使恢复后能立刻回中。
        if !drives_further_into_saturation {
            self.integral_error = candidate_integral;
        }
        let requested_correction =
            -(self.proportional_gain * normalized_error + self.integral_gain * self.integral_error);
        let correction = if requested_correction.is_finite() {
            cpp_clamp(requested_correction, -limit, limit)
        } else {
            0.0
        };
        let maximum_delta = (RATIO_SLEW_PPM_PER_SECOND / 1_000_000.0)
            * (f64::from(output_frames) / self.target_nominal_rate);
        let next_correction = cpp_clamp(
            correction,
            self.last_correction - maximum_delta,
            self.last_correction + maximum_delta,
        );
        self.last_correction = if next_correction.is_finite() {
            next_correction
        } else {
            0.0
        };
        self.nominal_ratio * (1.0 + self.last_correction)
    }

    /// 当前积分状态（测试/诊断探针）。
    #[inline]
    pub fn integral_error(&self) -> f64 {
        self.integral_error
    }

    /// 标称比率（测试/诊断探针）。
    #[inline]
    pub fn nominal_ratio(&self) -> f64 {
        self.nominal_ratio
    }
}

#[cfg(all(test, not(feature = "loom")))]
mod tests {
    use super::ClockBridge;

    #[test]
    fn rejects_invalid_arguments() {
        assert!(ClockBridge::new(f64::NAN, 480, 0.05, 0.001).is_none());
        assert!(ClockBridge::new(0.0, 480, 0.05, 0.001).is_none());
        assert!(ClockBridge::new(48_000.0, 0, 0.05, 0.001).is_none());
        assert!(ClockBridge::new(48_000.0, 480, f64::INFINITY, 0.001).is_none());
        assert!(ClockBridge::new(48_000.0, 480, 0.05, f64::NAN).is_none());
    }

    #[test]
    fn nominal_ratio_at_48k_is_one() {
        let bridge = ClockBridge::new(48_000.0, 480, 0.05, 0.001).expect("bridge");
        assert_eq!(bridge.nominal_ratio(), 1.0);
    }

    #[test]
    fn ratio_is_bounded_and_slew_limited() {
        let mut bridge = ClockBridge::new(44_100.0, 480, 0.05, 0.001).expect("bridge");
        let mut previous = bridge.nominal_ratio();
        for _ in 0..2_000 {
            let ratio = bridge.update_for_frames(4_800, true, 480);
            let delta = (ratio / bridge.nominal_ratio() - 1.0).abs();
            assert!(delta <= 0.005_000_1, "delta {delta}");
            assert!((ratio - previous).abs() < 1e-3);
            previous = ratio;
        }
    }

    #[test]
    fn zero_frames_returns_last_correction() {
        let mut bridge = ClockBridge::new(48_000.0, 480, 0.05, 0.001).expect("bridge");
        let first = bridge.update_for_frames(960, false, 480);
        let hold = bridge.update_for_frames(960, false, 0);
        assert_eq!(first, hold);
    }

    #[test]
    fn rejects_negative_and_extreme_parameters() {
        assert!(ClockBridge::new(768_001.0, 480, 0.05, 0.001).is_none());
        assert!(ClockBridge::new(48_000.0, 480, -0.01, 0.001).is_none());
        assert!(ClockBridge::new(48_000.0, 480, 0.05, -0.001).is_none());
        assert!(ClockBridge::new(48_000.0, 480, 1_001.0, 0.001).is_none());
        assert!(ClockBridge::new(48_000.0, 480, 0.05, 1_001.0).is_none());
    }

    #[test]
    fn update_scale_is_invariant_across_sample_rates() {
        let mut bridge_48k = ClockBridge::new(48_000.0, 480, 0.05, 0.01).expect("48k");
        let mut bridge_96k = ClockBridge::new(96_000.0, 480, 0.05, 0.01).expect("96k");
        let ratio_48k = bridge_48k.update_for_frames(960, false, 480);
        let ratio_96k = bridge_96k.update_for_frames(960, false, 960);
        assert!((ratio_48k / 1.0 - ratio_96k / 2.0).abs() < 1e-9);
    }
}
