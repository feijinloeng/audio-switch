//! `AdaptiveASRC`（C++ 107 行 / 5 个导出函数）+ `SRC_SINC_FASTEST` 立体声核心的
//! 纯 Rust 移植（评审裁决 D1：移植官能 280 行，不引 `rubato`）。
//!
//! 移植范围来自 libsamplerate（BSD-2-Clause）：
//! * `sinc_stereo_vari_process`（src_sinc.c L587–676）
//! * `calc_output_stereo`（L530–584）
//! * `prepare_data`（L1158–1226）
//! * 常量表 `fastest_coeffs.h` → `coeffs.rs`
//!
//! 语义要求：
//! * pull 模型、每回调可变 `output_frames`、动态 `src_ratio`、交错 f32
//! * `lrint` ↔ `round_ties_even`（银行家舍入，src_sinc.c:617/622/663）
//! * `pending_frames` = 已从 binding 移除但尚未被重采样器消费的输入域帧数
//! * 回调路径零分配、零锁、零日志、零阻塞、零 panic

pub mod coeffs;

use crate::binding::RouteBinding;
use crate::libm_compat::lrint;
use crate::util::cpp_min;

const CHANNELS: i32 = 2;
const SHIFT_BITS: i32 = 12;
const FP_ONE: f64 = 4096.0;
const INV_FP_ONE: f64 = 1.0 / 4096.0;
const FILTER_GUARD_FRAMES: u32 = 64;
const MAXIMUM_INPUT_FRAMES: u32 = 1 << 24;

#[inline]
#[allow(
    clippy::arithmetic_side_effects,
    clippy::cast_possible_truncation,
    reason = "Fixed-point conversion matches the upstream sinc kernel; callers bound the ratio and phase before conversion."
)]
fn double_to_fp(x: f64) -> i32 {
    lrint(x * FP_ONE) as i32
}

#[inline]
fn int_to_fp(x: i32) -> i32 {
    x << SHIFT_BITS
}

#[inline]
fn fp_to_int(x: i32) -> i32 {
    x >> SHIFT_BITS
}

#[inline]
fn fp_fraction_part(x: i32) -> i32 {
    x & ((1 << SHIFT_BITS) - 1)
}

#[inline]
fn fp_to_double(x: i32) -> f64 {
    f64::from(fp_fraction_part(x)) * INV_FP_ONE
}

/// `fmod_one`（common.h）：把位置折叠到 [0, 1)。
#[inline]
fn fmod_one(x: f64) -> f64 {
    let res = x - lrint(x) as f64;
    if res < 0.0 {
        res + 1.0
    } else {
        res
    }
}

#[inline]
#[allow(
    clippy::arithmetic_side_effects,
    reason = "This integer ceiling formula is kept aligned with the upstream sinc implementation."
)]
fn int_div_ceil(dividend: i32, divisor: i32) -> i32 {
    (dividend + (divisor - 1)) / divisor
}

/// `SRC_SINC_FASTEST` 立体声重采样器（`SRC_STATE` + `SINC_FILTER` 的等价体）。
pub struct SincStereo {
    last_ratio: f64,
    last_position: f64,
    coeff_half_len: i32,
    index_inc: i32,
    b_current: i32,
    b_end: i32,
    b_len: i32,
    in_count: i64,
    in_used: i64,
    out_count: i64,
    out_gen: i64,
    buffer: Vec<f32>,
}

impl SincStereo {
    /// 创建并清零内部缓冲（等价 `src_new` + `sinc_filter_new` + `sinc_reset`）。
    #[allow(
        clippy::arithmetic_side_effects,
        clippy::cast_possible_truncation,
        reason = "The coefficients are fixed compile-time constants and this allocation formula mirrors upstream SRC_SINC_FASTEST sizing."
    )]
    pub fn new() -> Option<Self> {
        let coeff_half_len = coeffs::COEFF_HALF_LEN;
        let index_inc = coeffs::INCREMENT;
        // b_len = 3 * lrint((coeff_half_len+2)/index_inc * 256 + 1), 下限 4096
        let mut b_len =
            3 * lrint((f64::from(coeff_half_len) + 2.0) / f64::from(index_inc) * 256.0 + 1.0)
                as i32;
        b_len = crate::util::cpp_max(b_len, 4096);
        b_len *= CHANNELS;
        b_len += 1;
        let buffer_len = (b_len + CHANNELS) as usize;
        let buffer = crate::util::try_zeroed_f32(buffer_len)?;
        let mut state = Self {
            last_ratio: 0.0,
            last_position: 0.0,
            coeff_half_len,
            index_inc,
            b_current: 0,
            b_end: 0,
            b_len,
            in_count: 0,
            in_used: 0,
            out_count: 0,
            out_gen: 0,
            buffer,
        };
        state.reset();
        Some(state)
    }

    /// `src_reset`：清空滤波状态与缓冲（含尾部 0xAA 哨兵区）。
    pub fn reset(&mut self) {
        self.b_current = 0;
        self.b_end = 0;
        self.last_ratio = 0.0;
        self.last_position = 0.0;
        for sample in self.buffer.iter_mut() {
            *sample = 0.0;
        }
    }

    /// 内部环形缓冲长度（诊断/对拍探针）。
    #[inline]
    pub fn buffer_len(&self) -> i32 {
        self.b_len
    }

    /// `src_process` + `sinc_stereo_vari_process`。
    ///
    /// 返回 `(input_frames_used, output_frames_gen)`，单位是帧（非采样点）。
    /// 输入/输出都是交错立体声，长度必须是偶数。
    #[allow(
        clippy::arithmetic_side_effects,
        clippy::cast_possible_truncation,
        reason = "The fixed-point phase arithmetic is the upstream sinc algorithm; ratio, buffer, and output bounds are checked around this kernel."
    )]
    pub fn process(&mut self, data_in: &[f32], data_out: &mut [f32], src_ratio: f64) -> (u32, u32) {
        // 对应 src_process 的入参校验：ratio 必须落在 [1/256, 256]。
        if !(1.0 / 256.0..=256.0).contains(&src_ratio) {
            return (0, 0);
        }
        let channels = CHANNELS as usize;
        let data_in_len = (data_in.len() / channels) * channels;
        let Some(data_in) = data_in.get(..data_in_len) else {
            return (0, 0);
        };
        let data_out_len = (data_out.len() / channels) * channels;
        if data_out_len == 0 {
            return (0, 0);
        }
        self.in_count = data_in.len() as i64;
        self.out_count = data_out_len as i64;
        self.in_used = 0;
        self.out_gen = 0;

        // state->last_ratio 未初始化时的特例。
        if self.last_ratio < 1.0 / 256.0 {
            self.last_ratio = src_ratio;
        }

        let mut ratio = self.last_ratio;
        if !(1.0 / 256.0..=256.0).contains(&ratio) {
            return (0, 0);
        }

        // 滤波器长度相对缓冲长度的约束。
        let mut count = (f64::from(self.coeff_half_len) + 2.0) / f64::from(self.index_inc);
        let ratio_floor = if self.last_ratio < src_ratio {
            self.last_ratio
        } else {
            src_ratio
        };
        if ratio_floor < 1.0 {
            count /= ratio_floor;
        }
        let half_filter_chan_len = CHANNELS * (lrint(count) as i32 + 1);

        let mut input_index = self.last_position;
        let rem = fmod_one(input_index);
        let saved_b_current = self.b_current;
        self.b_current = (self.b_current + CHANNELS * lrint(input_index - rem) as i32) % self.b_len;
        input_index = rem;

        while self.out_gen < self.out_count {
            let mut samples_in_hand = (self.b_end - self.b_current + self.b_len) % self.b_len;
            if samples_in_hand <= half_filter_chan_len {
                if self.prepare_data(data_in, half_filter_chan_len) != 0 {
                    self.b_current = saved_b_current;
                    return (0, 0);
                }
                samples_in_hand = (self.b_end - self.b_current + self.b_len) % self.b_len;
                if samples_in_hand <= half_filter_chan_len {
                    break;
                }
            }

            if self.out_count > 0 && (self.last_ratio - src_ratio).abs() > 1e-10 {
                ratio = self.last_ratio
                    + (self.out_gen as f64) * (src_ratio - self.last_ratio)
                        / (self.out_count as f64);
            }

            let ratio_for_increment = if ratio < 1.0 { ratio } else { 1.0 };
            let float_increment = f64::from(self.index_inc) * ratio_for_increment;
            let increment = double_to_fp(float_increment);
            let start_filter_index = double_to_fp(input_index * float_increment);

            self.calc_output_stereo(
                increment,
                start_filter_index,
                float_increment / f64::from(self.index_inc),
                data_out,
            );
            self.out_gen += 2;

            input_index += 1.0 / ratio;
            let rem = fmod_one(input_index);
            self.b_current =
                (self.b_current + CHANNELS * lrint(input_index - rem) as i32) % self.b_len;
            input_index = rem;
        }

        self.last_position = input_index;
        self.last_ratio = ratio;

        (
            u32::try_from(self.in_used / i64::from(CHANNELS)).unwrap_or(u32::MAX),
            u32::try_from(self.out_gen / i64::from(CHANNELS)).unwrap_or(u32::MAX),
        )
    }

    /// `calc_output_stereo`（src_sinc.c L530–584）。
    #[allow(
        clippy::arithmetic_side_effects,
        clippy::cast_possible_truncation,
        reason = "The accumulator is intentionally narrowed to the public f32 audio format and filter indexes follow a bounded fixed-point loop."
    )]
    fn calc_output_stereo(
        &self,
        increment: i32,
        start_filter_index: i32,
        scale: f64,
        output: &mut [f32],
    ) {
        let max_filter_index = int_to_fp(self.coeff_half_len);

        // ---- 左半滤波器 ----
        let mut filter_index = start_filter_index;
        let mut coeff_count = (max_filter_index - filter_index) / increment;
        filter_index += coeff_count * increment;
        let mut data_index = self.b_current - CHANNELS * coeff_count;

        if data_index < 0 {
            let steps = int_div_ceil(-data_index, CHANNELS);
            filter_index -= increment * steps;
            data_index += steps * CHANNELS;
        }

        let mut left = [0.0_f64; 2];
        while filter_index >= 0 {
            let fraction = fp_to_double(filter_index);
            let indx = fp_to_int(filter_index);
            let icoeff = self.coefficient(indx, fraction);
            for (channel, accumulator) in left.iter_mut().enumerate() {
                *accumulator += icoeff * self.sample(data_index + channel as i32);
            }
            filter_index -= increment;
            data_index += CHANNELS;
        }

        // ---- 右半滤波器 ----
        filter_index = increment - start_filter_index;
        coeff_count = (max_filter_index - filter_index) / increment;
        filter_index += coeff_count * increment;
        data_index = self.b_current + CHANNELS * (1 + coeff_count);

        let mut right = [0.0_f64; 2];
        loop {
            let fraction = fp_to_double(filter_index);
            let indx = fp_to_int(filter_index);
            let icoeff = self.coefficient(indx, fraction);
            for (channel, accumulator) in right.iter_mut().enumerate() {
                *accumulator += icoeff * self.sample(data_index + channel as i32);
            }
            filter_index -= increment;
            data_index -= CHANNELS;
            if filter_index <= 0 {
                break;
            }
        }

        for (channel, (left_sum, right_sum)) in left.iter().zip(right.iter()).enumerate() {
            let value = (scale * (left_sum + right_sum)) as f32;
            if let Some(slot) = output.get_mut(self.out_gen as usize + channel) {
                *slot = value;
            }
        }
    }

    /// `coeffs[indx] + fraction * (coeffs[indx+1] - coeffs[indx])`。
    ///
    /// 注意：C++ 的 `coeffs[indx+1] - coeffs[indx]` 是 **float** 减法，
    /// 之后才提升为 double 与 fraction 相乘。这里逐位保持该顺序。
    #[inline]
    fn coefficient(&self, indx: i32, fraction: f64) -> f64 {
        let index = indx.max(0) as usize;
        debug_assert!(index.saturating_add(1) < coeffs::COEFFS.len());
        let first = coeffs::COEFFS.get(index).copied().unwrap_or(0.0);
        let second = coeffs::COEFFS
            .get(index.saturating_add(1))
            .copied()
            .unwrap_or(0.0);
        let delta = second - first;
        f64::from(first) + fraction * f64::from(delta)
    }

    #[inline]
    fn sample(&self, index: i32) -> f64 {
        if index < 0 {
            return 0.0;
        }
        debug_assert!((index as usize) < self.buffer.len());
        f64::from(self.buffer.get(index as usize).copied().unwrap_or(0.0))
    }

    /// `prepare_data`（src_sinc.c L1158–1226）；流式输入不设置 end-of-input。
    #[allow(
        clippy::arithmetic_side_effects,
        clippy::cast_possible_truncation,
        reason = "Buffer indexes and counts are derived from validated internal positions and the caller-provided input slice."
    )]
    fn prepare_data(&mut self, data_in: &[f32], half_filter_chan_len: i32) -> i32 {
        let mut len: i32;
        let next_b_current: i32;
        let next_b_end: i32;
        let remaining = i32::try_from(self.in_count - self.in_used).unwrap_or(i32::MAX);
        if self.b_current == 0 {
            // 初始态：先在缓冲开头铺零，再把新数据加载到其后。
            len = self.b_len - 2 * half_filter_chan_len;
            next_b_current = half_filter_chan_len;
            next_b_end = half_filter_chan_len;
        } else if self.b_end + half_filter_chan_len + CHANNELS < self.b_len {
            len = crate::util::cpp_max(self.b_len - self.b_end - half_filter_chan_len, 0);
            next_b_current = self.b_current;
            next_b_end = self.b_end;
        } else {
            let live_len = crate::util::cpp_max(self.b_end - self.b_current, 0);
            next_b_current = half_filter_chan_len;
            next_b_end = next_b_current + live_len;
            len = crate::util::cpp_max(self.b_len - next_b_end - half_filter_chan_len, 0);
        }

        len = cpp_min(remaining, len);
        len -= len % CHANNELS;

        if len < 0 || next_b_end + len > self.b_len {
            return 1;
        }

        if self.b_current != 0 && self.b_end + half_filter_chan_len + CHANNELS >= self.b_len {
            let live_len = crate::util::cpp_max(self.b_end - self.b_current, 0);
            let source_start = self.b_current - half_filter_chan_len;
            let count = half_filter_chan_len + live_len;
            if source_start >= 0 && count >= 0 {
                let (start, amount) = (source_start as usize, count as usize);
                if start.saturating_add(amount) <= self.buffer.len() {
                    self.buffer.copy_within(start..start + amount, 0);
                }
            } else if source_start < 0 {
                // `half_filter_chan_len` grew after a ratio drop: zero-pad the
                // missing left history and shift existing buffer contents right.
                let pad = (-source_start) as usize;
                let existing = crate::util::cpp_max(self.b_end, 0) as usize;
                let max_copy = self.buffer.len().saturating_sub(pad);
                let copy_count = cpp_min(existing, max_copy);
                if copy_count > 0 {
                    self.buffer.copy_within(0..copy_count, pad);
                }
                let zero_end = cpp_min(pad, self.buffer.len());
                if let Some(prefix) = self.buffer.get_mut(..zero_end) {
                    for sample in prefix.iter_mut() {
                        *sample = 0.0;
                    }
                }
            }
        }
        self.b_current = next_b_current;
        self.b_end = next_b_end;

        let source_start = self.in_used as usize;
        let destination_start = self.b_end as usize;
        let count = len as usize;
        if source_start.saturating_add(count) <= data_in.len()
            && destination_start.saturating_add(count) <= self.buffer.len()
        {
            if let (Some(source), Some(destination)) = (
                data_in.get(source_start..source_start + count),
                self.buffer
                    .get_mut(destination_start..destination_start + count),
            ) {
                destination.copy_from_slice(source);
            }
        }

        self.b_end += len;
        self.in_used += i64::from(len);
        0
    }
}

/// `AdaptiveASRC`：固定 `SRC_SINC_FASTEST` + 立体声，pull 模型。
pub struct AdaptiveAsrc {
    state: SincStereo,
    input: Vec<f32>,
    pending_offset: u32,
    pending_frames: u32,
}

impl AdaptiveAsrc {
    /// 控制面创建：`max_input_frames` 在路由准备期选定。
    pub fn new(max_input_frames: u32) -> Option<Self> {
        if max_input_frames == 0 || max_input_frames > MAXIMUM_INPUT_FRAMES {
            return None;
        }
        let state = SincStereo::new()?;
        let input_len = (max_input_frames as usize).checked_mul(CHANNELS as usize)?;
        let input = crate::util::try_zeroed_f32(input_len)?;
        Some(Self {
            state,
            input,
            pending_offset: 0,
            pending_frames: 0,
        })
    }

    /// 清空重采样器与待消费帧。
    pub fn reset(&mut self) {
        self.state.reset();
        self.pending_offset = 0;
        self.pending_frames = 0;
    }

    /// 已从 binding 移除但尚未被重采样器消费的帧数。
    #[inline]
    pub fn pending_frames(&self) -> u32 {
        self.pending_frames
    }

    /// 输入容量（帧）。
    #[inline]
    #[allow(
        clippy::arithmetic_side_effects,
        reason = "A stereo sample buffer length is divided by the fixed channel count."
    )]
    pub fn capacity_frames(&self) -> u32 {
        u32::try_from(self.input.len() / CHANNELS as usize).unwrap_or(u32::MAX)
    }

    /// 产出最多 `output_frames` 帧；余量保持静音。
    #[allow(
        clippy::arithmetic_side_effects,
        clippy::cast_possible_truncation,
        reason = "Requested input is clamped to pending_frames and remaining frame arithmetic is bounded by output_frames."
    )]
    pub fn process(
        &mut self,
        binding: &RouteBinding,
        output: &mut [f32],
        output_frames: u32,
        ratio: f64,
    ) -> u32 {
        if output_frames == 0 {
            return 0;
        }
        let sample_count = (output_frames as usize).saturating_mul(CHANNELS as usize);
        let Some(output_slice) = output.get_mut(..sample_count) else {
            return 0;
        };
        for sample in output_slice.iter_mut() {
            *sample = 0.0;
        }
        if !ratio.is_finite() || !(1.0 / 256.0..=256.0).contains(&ratio) {
            return 0;
        }

        let mut generated: u32 = 0;
        let capacity = self.capacity_frames();
        while generated < output_frames {
            if self.pending_frames == 0 {
                self.pending_offset = 0;
                self.pending_frames = binding.read_unmetered(&mut self.input, capacity);
                if self.pending_frames == 0 {
                    break;
                }
            }
            let remaining_output = output_frames - generated;
            let requested_input =
                (f64::from(remaining_output) / ratio).ceil() + f64::from(FILTER_GUARD_FRAMES);
            let bounded_input = cpp_min(requested_input, f64::from(self.pending_frames)) as u32;
            let input_frames = crate::util::cpp_max(1_u32, bounded_input);

            let input_start = (self.pending_offset as usize).saturating_mul(CHANNELS as usize);
            let input_end = input_start
                .saturating_add((input_frames as usize).saturating_mul(CHANNELS as usize));
            let output_start = (generated as usize).saturating_mul(CHANNELS as usize);

            let (used, produced) = {
                let Self { state, input, .. } = self;
                let Some(input_slice) = input.get(input_start..input_end) else {
                    break;
                };
                let Some(output_target) = output_slice.get_mut(output_start..) else {
                    break;
                };
                state.process(input_slice, output_target, ratio)
            };

            self.pending_offset = self.pending_offset.saturating_add(used);
            self.pending_frames = self.pending_frames.saturating_sub(used);
            generated = generated.saturating_add(produced);
            if used == 0 && produced == 0 {
                break;
            }
        }
        binding.record_underrun(output_frames.saturating_sub(generated));
        generated
    }
}

#[cfg(all(test, not(feature = "loom")))]
mod tests {
    use super::*;

    #[test]
    fn rejects_zero_input_capacity() {
        assert!(AdaptiveAsrc::new(0).is_none());
        assert!(AdaptiveAsrc::new(512).is_some());
    }

    #[test]
    fn sinc_state_allocation_matches_cpp_formula() {
        let state = SincStereo::new().expect("state");
        // 3 * lrint(2464/128*256 + 1) = 3*4929 = 14787; *2 = 29574; +1 = 29575
        assert_eq!(state.buffer_len(), 29_575);
    }

    #[test]
    fn process_moves_the_exact_input_batch_into_the_resampler() {
        let binding = RouteBinding::new(512).expect("binding");
        let mut asrc = AdaptiveAsrc::new(512).expect("asrc");
        let mut input = vec![0.0_f32; 512 * 2];
        for (index, sample) in input.iter_mut().enumerate() {
            *sample = (index as f32) * 1.0e-4;
        }
        assert_eq!(binding.write(&input, 512), 512);
        let mut output = vec![0.0_f32; 480 * 2];
        let produced = asrc.process(&binding, &mut output, 480, 1.0);
        assert_eq!(produced, 480);
        // A full 512-frame batch is accepted by SincStereo for this 480-frame
        // request; neither the binding queue nor the ASRC staging buffer keeps
        // an unaccounted remainder.
        assert_eq!(binding.available_frames(), 0);
        assert_eq!(asrc.pending_frames(), 0);
        assert_eq!(binding.underrun_frames(), 0);
    }

    #[test]
    fn invalid_ratio_writes_silence_and_reports_all_frames() {
        let binding = RouteBinding::new(64).expect("binding");
        let mut asrc = AdaptiveAsrc::new(64).expect("asrc");
        let mut output = vec![1.0_f32; 32];
        assert_eq!(asrc.process(&binding, &mut output, 16, 0.0), 0);
        assert!(output.iter().all(|sample| *sample == 0.0));
        // C++ 在 ratio 非法时直接 return，不记欠载 —— 行为必须照抄。
        assert_eq!(binding.underrun_frames(), 0);
    }

    #[test]
    fn prepare_data_refills_from_buffer_end_like_libsamplerate() {
        let mut state = SincStereo::new().expect("state");
        state.b_len = 1_000;
        state.b_current = 4;
        state.b_end = 100;
        state.in_count = 900;
        state.in_used = 0;
        let input = vec![0.0_f32; 1_800];
        assert_eq!(state.prepare_data(&input, 8), 0);
        assert_eq!(state.b_end, 992);
        assert_eq!(state.in_used, 892);
    }

    #[test]
    fn out_of_range_ratio_returns_silence_without_consuming_or_underrun() {
        let binding = RouteBinding::new(128).expect("binding");
        let input = vec![0.5_f32; 64 * 2];
        assert_eq!(binding.write(&input, 64), 64);
        let mut asrc = AdaptiveAsrc::new(128).expect("asrc");
        let mut output = vec![1.0_f32; 16 * 2];
        assert_eq!(asrc.process(&binding, &mut output, 16, 1_000.0), 0);
        assert!(output.iter().all(|sample| *sample == 0.0));
        assert_eq!(binding.available_frames(), 64);
        assert_eq!(binding.underrun_frames(), 0);
    }

    #[test]
    fn odd_output_slice_is_handled_without_panic() {
        let mut state = SincStereo::new().expect("state");
        let input = vec![0.1_f32; 32 * 2];
        let mut output = vec![0.0_f32; 17];
        let (_used, produced) = state.process(&input, &mut output, 1.0);
        assert!(produced <= 8);
    }

    #[test]
    fn prepare_data_handles_negative_source_start() {
        let mut state = SincStereo::new().expect("state");
        state.b_len = 64;
        state.b_current = 2;
        state.b_end = 56;
        state.in_count = 16;
        state.in_used = 0;
        state.buffer[2] = 0.75;
        let input = vec![0.25_f32; 16 * 2];
        assert_eq!(state.prepare_data(&input, 8), 0);
        assert_eq!(state.b_current, 8);
        assert!(state.buffer[..6].iter().all(|sample| *sample == 0.0));
        assert_eq!(state.buffer[8], 0.75);
        assert!(state.b_end > state.b_current);
    }
}
