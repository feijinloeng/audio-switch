//! `RealtimeMixer`（C++ 37 行 / 1 个导出函数）。
//!
//! 多路 binding 叠加。`source_count == 0` 显式写静音。
//! L34 `output[i] += source[i] * gain` 是 B 档 FMA 收缩判定点 —— oracle 用
//! `-ffp-contract=off` 编译，Rust 默认不收缩，两边一致。

/// 立体声通道数。
const CHANNELS: usize = 2;

/// 把 `source_count` 路立体声源按各自增益叠加进 `output`。
///
/// # Safety
/// - `sources[i]` 非空时必须对齐到 `f32`，且指向同一已初始化分配中至少 `frame_count * 2` 个有效 `f32`。
/// - 任何 `sources[i]`、`sources` 或 `gains` 不得与 `output` 内存区间重叠，且调用期间不得被并发修改。
pub unsafe fn mix(
    sources: &[*const f32],
    gains: &[f32],
    source_count: u32,
    output: &mut [f32],
    frame_count: u32,
) {
    // SAFETY: this wrapper carries the same pointer-length contract.
    unsafe { mix_internal(sources, Some(gains), source_count, output, frame_count) };
}

/// 把 `source_count` 路立体声源按单位增益叠加进 `output`。
///
/// # Safety
/// - `sources[i]` 非空时必须对齐到 `f32`，且指向同一已初始化分配中至少 `frame_count * 2` 个有效 `f32`。
/// - 任何 `sources[i]` 或 `sources` 不得与 `output` 内存区间重叠，且调用期间不得被并发修改。
pub unsafe fn mix_unity(
    sources: &[*const f32],
    source_count: u32,
    output: &mut [f32],
    frame_count: u32,
) {
    // SAFETY: this wrapper carries the same pointer-length contract.
    unsafe { mix_internal(sources, None, source_count, output, frame_count) };
}

unsafe fn mix_internal(
    sources: &[*const f32],
    gains: Option<&[f32]>,
    source_count: u32,
    output: &mut [f32],
    frame_count: u32,
) {
    if frame_count == 0 {
        return;
    }
    let sample_count = (frame_count as usize).saturating_mul(CHANNELS);
    let Some(output_slice) = output.get_mut(..sample_count) else {
        return;
    };
    for sample in output_slice.iter_mut() {
        *sample = 0.0;
    }
    if sources.is_empty() || gains.is_some_and(<[f32]>::is_empty) {
        return;
    }
    let source_total = match gains {
        Some(gains) => crate::util::cpp_min(
            source_count as usize,
            crate::util::cpp_min(sources.len(), gains.len()),
        ),
        None => crate::util::cpp_min(source_count as usize, sources.len()),
    };
    for source_index in 0..source_total {
        let Some(source) = sources.get(source_index) else {
            return;
        };
        if source.is_null() {
            continue;
        }
        let gain = match gains {
            Some(gains) => {
                let Some(gain) = gains.get(source_index).copied() else {
                    return;
                };
                if gain.is_finite() {
                    gain
                } else {
                    0.0
                }
            }
            None => 1.0,
        };
        if !source.is_aligned() {
            continue;
        }
        // SAFETY: 调用方保证非空指针已对齐、不与 output 重叠，且至少覆盖 frame_count * 2 个 f32。
        let source_slice = unsafe { core::slice::from_raw_parts(*source, sample_count) };
        for (destination, value) in output_slice.iter_mut().zip(source_slice.iter()) {
            let sample = if value.is_finite() { *value } else { 0.0 };
            let scaled = sample * gain;
            if scaled.is_finite() {
                let summed = *destination + scaled;
                *destination = if summed.is_finite() {
                    summed
                } else {
                    *destination
                };
            }
        }
    }
}

#[cfg(all(test, not(feature = "loom")))]
mod tests {
    use super::{mix, mix_unity};

    #[test]
    fn zero_sources_writes_silence() {
        let mut output = [1.0_f32; 8];
        unsafe { mix(&[], &[], 0, &mut output, 4) };
        assert_eq!(output, [0.0_f32; 8]);
    }

    #[test]
    fn null_source_is_skipped() {
        let mut output = [0.0_f32; 4];
        let sources = [core::ptr::null()];
        unsafe { mix(&sources, &[1.0], 1, &mut output, 2) };
        assert_eq!(output, [0.0_f32; 4]);
    }

    #[test]
    fn sums_gained_sources() {
        let a = [1.0_f32, 2.0, 3.0, 4.0];
        let b = [0.5_f32, 0.5, 0.5, 0.5];
        let sources = [a.as_ptr(), b.as_ptr()];
        let mut output = [0.0_f32; 4];
        unsafe { mix(&sources, &[1.0, 2.0], 2, &mut output, 2) };
        assert_eq!(output, [2.0_f32, 3.0, 4.0, 5.0]);
    }

    #[test]
    fn unity_mix_matches_unit_gains() {
        let a = [1.0_f32, 2.0, 3.0, 4.0];
        let b = [0.5_f32, 0.25, 0.125, 0.0625];
        let sources = [a.as_ptr(), b.as_ptr()];
        let mut weighted = [0.0_f32; 4];
        let mut unity = [0.0_f32; 4];
        unsafe {
            mix(&sources, &[1.0, 1.0], 2, &mut weighted, 2);
            mix_unity(&sources, 2, &mut unity, 2);
        }
        assert_eq!(unity, weighted);
    }
}
