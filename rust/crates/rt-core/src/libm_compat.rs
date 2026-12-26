//! libm 逐位对齐（§5.4 铁律 / GLM R-02 建议 1）。
//!
//! oracle 与 Rust 链接的是同一份 libSystem（macOS 上 `libm` 符号在 libSystem
//! 内），因此优先 `extern "C"` 直接调用同名函数，白送 bit-exact；只有非
//! macOS 构建才退回 Rust 内置实现（此时按 B 档 ulp 预算判定）。
//!
//! 舍入模式配对（§5.4）：
//! * C `std::lround`（half away from zero）↔ `f64::round`
//! * C `lrint`（banker's rounding）    ↔ `f64::round_ties_even`

#[cfg(all(target_os = "macos", not(miri)))]
extern "C" {
    fn expf(x: f32) -> f32;
    fn powf(x: f32, y: f32) -> f32;
}

/// `std::exp(float)`（C++ 单精度重载 → `expf`）。
#[inline]
pub fn exp_f32(x: f32) -> f32 {
    #[cfg(all(target_os = "macos", not(miri)))]
    {
        // SAFETY: 纯数学函数，无副作用，输入输出按值传递。
        unsafe { expf(x) }
    }
    // Miri 不支持 foreign function 调用；此时退回纯 Rust 实现（只用于 UB 检查，
    // 不参与 oracle 逐位对拍）。
    #[cfg(any(not(target_os = "macos"), miri))]
    {
        x.exp()
    }
}

/// `std::pow(float, float)` → `powf`。
#[inline]
pub fn pow_f32(x: f32, y: f32) -> f32 {
    #[cfg(all(target_os = "macos", not(miri)))]
    {
        // SAFETY: 同上。
        unsafe { powf(x, y) }
    }
    #[cfg(any(not(target_os = "macos"), miri))]
    {
        x.powf(y)
    }
}

/// `std::lround(double)`：四舍五入、半数远离零。
#[inline]
#[allow(
    clippy::cast_possible_truncation,
    reason = "Rust's float-to-int cast saturates and supplies defined boundary behavior for this rounding wrapper."
)]
pub fn lround(x: f64) -> i64 {
    x.round() as i64
}

/// `lrint(double)`：四舍五入、半数取偶（IEEE 默认舍入）。
#[inline]
#[allow(
    clippy::cast_possible_truncation,
    reason = "Rust's float-to-int cast saturates; ASRC callers keep rounded phases within the validated filter range."
)]
pub fn lrint(x: f64) -> i64 {
    x.round_ties_even() as i64
}

/// 次正规数收敛保护（M4/R6）。
///
/// 只把**真正的次正规数**压成 0，不碰任何正规数——因此与 oracle 的
/// 逐位对拍在全部正规数区间完全不变，同时消除 x86_64 上静音后的
/// 次正规计算尖峰。阈值取 `f32::MIN_POSITIVE` 而非计划里的 1e-12，
/// 理由见 docs/oracle-findings.md（1e-12 会改写可对拍的正常数值）。
#[inline]
pub fn flush_subnormal(value: f32) -> f32 {
    if value != 0.0 && value.abs() < f32::MIN_POSITIVE {
        0.0_f32.copysign(value)
    } else {
        value
    }
}
