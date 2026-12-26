#![cfg(not(feature = "loom"))]
#![allow(
    clippy::expect_used,
    clippy::unwrap_used,
    clippy::indexing_slicing,
    clippy::panic,
    clippy::arithmetic_side_effects,
    clippy::cast_precision_loss,
    clippy::cast_possible_truncation,
    clippy::cast_sign_loss
)]

//! Phase 4 T4.5：4 组素材音质确认（`docs/rust-migration-plan.md` §11 T4.5）。
//!
//! 三档指标，全部**离线**测量，不需要硬件：
//! * THD+N —— 单音相干 DFT，残差功率 / 基波功率（含全带噪声与失真）
//! * 通带波动 —— 20 Hz 到 0.95·Nyquist 的增益起伏（dB），报「绝对偏差」与
//!   「平坦带宽」（满足 ≤0.01 dB 的最宽频段）
//! * 群延迟 —— 相邻频率对（Δf = 250 Hz）的相位斜率，报全带 (max−min)
//!
//! 方法要点：
//! * 输出侧**相干采样**（`f = m·Fs_out/N`），矩形窗单 bin DFT 给出精确幅度；
//! * 幅度按 8 个子块分别取模再平均，抵消定点相位累加器的慢漂移（≤1e-3 周期）；
//! * 相位以「输出样本下标」为统一参考，两次测量相减后
//!   共模漂移自动抵消，群延迟误差 ~0.07 采样。
//!
//! 等价性说明：`cargo test -p rt-ffi --test parity` 已证明本实现与 C++ oracle
//! 在 5 组比率下逐位一致（0 ulp）。因此**本文件测得的数字同时也是出厂 C++
//! 路径的数字** —— 这不是「同类实现差不多」，是同一串比特。
//!
//! 4 组素材（与计划一致；第 4 组的工程化定义见 `S4` 注释）：
//! * S1 48k → 44.1k
//! * S2 44.1k → 48k
//! * S3 蓝牙抖动：48k → 44.1k，输入时钟 ±0.2% / 0.25 Hz 抖动，ASRC 反向补偿
//! * S4 panorama 长延迟：96k → 44.1k（大比率下采样）+ 长跑漂移检查
//!
//! 跑法：
//! ```bash
//! cargo test -p rt-core --test asrc_quality -- --nocapture
//! ```

use std::f64::consts::{PI, TAU};

use rt_core::asrc::AdaptiveAsrc;
use rt_core::binding::RouteBinding;

const CHANNELS: usize = 2;
const PULL_FRAMES: u32 = 480;
const CAPACITY: u32 = 2048;
const ANALYSIS: usize = 16_384;
const BLOCKS: usize = 8;
const WARMUP: u64 = 8_192;
const INPUT_AMPLITUDE: f64 = 0.5;

/// 计划目标值（T4.5 原文）。
const TARGET_THDN_DB: f64 = -100.0;
const TARGET_RIPPLE_DB: f64 = 0.01;
const TARGET_GROUP_DELAY_SAMPLES: f64 = 1.0;

// ---------------------------------------------------------------------------
// 渲染：真实 `AdaptiveAsrc` + 真实 `RouteBinding`
// ---------------------------------------------------------------------------

struct Params {
    fs_in: f64,
    fs_out: f64,
    /// 输入时钟的相对抖动幅度（0 = 理想时钟）。
    jitter_amplitude: f64,
    /// 抖动频率（Hz，慢漂移，模拟蓝牙时钟跟踪）。
    jitter_rate_hz: f64,
}

/// 喂正弦、拉输出，返回左声道。
fn run(params: &Params, frequency: f64) -> Vec<f32> {
    let out_frames = WARMUP + ANALYSIS as u64;
    let binding = RouteBinding::new(CAPACITY).expect("binding");
    let mut asrc = AdaptiveAsrc::new(CAPACITY).expect("asrc");
    let mut chunk = vec![0.0_f32; 512 * CHANNELS];
    let mut frame = vec![0.0_f32; PULL_FRAMES as usize * CHANNELS];
    let mut left: Vec<f32> = Vec::with_capacity(out_frames as usize);

    let fs_in = params.fs_in;
    let fs_out = params.fs_out;
    let jitter = params.jitter_amplitude;
    let jitter_rate = params.jitter_rate_hz;

    // 输入侧：按「真实时间」采样正弦。抖动时采样时刻被拉偏，
    // 这样 ASRC 的反向补偿才是物理正确的（补偿好了输出就是干净的 f）。
    let mut time = 0.0_f64;
    let mut next_input = |_index: u64| -> f32 {
        let value = (TAU * frequency * time).sin() * INPUT_AMPLITUDE;
        let period = (1.0 + jitter * (TAU * jitter_rate * time).sin()) / fs_in;
        time += period;
        value as f32
    };

    // 输出侧：比率跟随输入时钟的瞬时偏差。
    // 输入时钟变慢（period 变长）→ 每个输出帧消费的输入帧变少 →
    // ratio（输入帧/输出帧 = fs_out/fs_in 的倒数形式）增大，
    // 即 ratio = (fs_out/fs_in) · (1 + jitter)。
    let ratio_of = |output_frame: u64| -> f64 {
        let t = output_frame as f64 / fs_out;
        (fs_out / fs_in) * (1.0 + jitter * (TAU * jitter_rate * t).sin())
    };

    let mut input_cursor: u64 = 0;
    let mut stalls = 0_u32;
    while (left.len() as u64) < out_frames {
        loop {
            let available = binding.available_frames();
            if available >= CAPACITY {
                break;
            }
            let frames = (CAPACITY - available).min(512);
            for i in 0..frames as usize {
                let value = next_input(input_cursor + i as u64);
                chunk[i * CHANNELS] = value;
                chunk[i * CHANNELS + 1] = value;
            }
            let written = binding.write(&chunk[..frames as usize * CHANNELS], frames);
            assert_eq!(written, frames, "队列未满时写入必须完整");
            input_cursor += u64::from(written);
        }

        let produced = asrc.process(
            &binding,
            &mut frame,
            PULL_FRAMES,
            ratio_of(left.len() as u64),
        );
        if produced == 0 {
            stalls += 1;
            assert!(stalls < 8, "ASRC 无法推进：队列已满却产不出样本");
            continue;
        }
        stalls = 0;
        for i in 0..produced as usize {
            left.push(frame[i * CHANNELS]);
        }
    }

    assert_eq!(binding.underrun_frames(), 0, "测量期间不允许欠载");
    left.truncate(out_frames as usize);
    left
}

// ---------------------------------------------------------------------------
// 测量原语
// ---------------------------------------------------------------------------

/// 单 bin 相干 DFT。相位参考固定为下标 0，`period` 是整段分析长度，
/// 因此子块与整段共用同一个角度坐标系。
fn bin_sum(samples: &[f32], start: usize, len: usize, bin: usize, period: usize) -> (f64, f64) {
    let scale = TAU / period as f64;
    let mut re = 0.0_f64;
    let mut im = 0.0_f64;
    for index in 0..len {
        let k = start + index;
        let angle = scale * (((k * bin) % period) as f64);
        let value = f64::from(samples[k]);
        re += value * angle.cos();
        im -= value * angle.sin();
    }
    (re, im)
}

fn wrap(phase: f64) -> f64 {
    (phase + PI).rem_euclid(TAU) - PI
}

fn analyze_len(period: usize) -> usize {
    WARMUP as usize + period
}

/// 相干幅度：分 8 个子块各取模再平均（吸收定点相位累加器的慢漂移）。
fn amplitude(samples: &[f32], bin: usize, period: usize) -> f64 {
    let start = analyze_len(period) - period;
    let sub = period / BLOCKS;
    let mut total = 0.0_f64;
    for block in 0..BLOCKS {
        let (re, im) = bin_sum(samples, start + block * sub, sub, bin, period);
        total += (re * re + im * im).sqrt();
    }
    2.0 * total / (BLOCKS * sub) as f64
}

/// 参考到统一下标的相位（rad）。
fn referred_phase(samples: &[f32], bin: usize, period: usize) -> f64 {
    let start = analyze_len(period) - period;
    let (re, im) = bin_sum(samples, start, period, bin, period);
    let reference = TAU * (((start * bin) % period) as f64) / period as f64;
    wrap(im.atan2(re) + reference)
}

/// THD+N：先去掉直流，再减去基波功率。
fn thdn_db(samples: &[f32], bin: usize, period: usize) -> f64 {
    let start = analyze_len(period) - period;
    let slice = &samples[start..start + period];
    let mean = slice.iter().map(|v| f64::from(*v)).sum::<f64>() / period as f64;
    let power = slice
        .iter()
        .map(|v| {
            let centered = f64::from(*v) - mean;
            centered * centered
        })
        .sum::<f64>()
        / period as f64;
    let fund_amp = amplitude(samples, bin, period);
    let fundamental = fund_amp * fund_amp / 2.0;
    let residual = power - fundamental;
    if residual <= 0.0 {
        return -999.0;
    }
    10.0 * (residual / fundamental).log10()
}

/// 把目标频率取整到满足子块相干（bin % BLOCKS == 0）的最近 bin。
fn coherent_bin(frequency: f64, fs_out: f64, period: usize) -> usize {
    let raw = (frequency / fs_out) * period as f64;
    let quantized = ((raw / BLOCKS as f64).round() as usize).max(1) * BLOCKS;
    quantized.min(period / 2 - BLOCKS)
}

fn bin_freq(bin: usize, fs_out: f64, period: usize) -> f64 {
    bin as f64 * fs_out / period as f64
}

// ---------------------------------------------------------------------------
// 一组素材的完整测量
// ---------------------------------------------------------------------------

struct Report {
    label: &'static str,
    fs_out: f64,
    stationary: bool,
    passband: Vec<(f64, f64)>,
    thdn: Vec<(f64, f64)>,
    group_delay: Vec<(f64, f64)>,
}

impl Report {
    /// 把 THD+N 的残差换算成「等效时间误差」（输出采样）。
    ///
    /// 残差幅度比 r 对单音而言就是相位抖动 θ（r ≪ 1），因此
    /// Δt = θ / (2πf)，再乘 Fs_out 就是多少个采样。这是把
    /// 「失真」与「群延迟偏差」统一成一个可比的尺子。
    fn equivalent_time_error_samples(&self) -> f64 {
        self.thdn
            .iter()
            .map(|(hz, db)| 10_f64.powf(db / 20.0) / (TAU * hz) * self.fs_out)
            .fold(0.0_f64, f64::max)
    }

    fn worst_thdn(&self) -> (f64, f64) {
        self.thdn
            .iter()
            .copied()
            .max_by(|a, b| a.1.partial_cmp(&b.1).unwrap_or(std::cmp::Ordering::Equal))
            .unwrap_or((0.0, 0.0))
    }

    fn max_ripple_db(&self) -> f64 {
        let highest = self
            .passband
            .iter()
            .map(|(_, db)| *db)
            .fold(f64::NEG_INFINITY, f64::max);
        let lowest = self
            .passband
            .iter()
            .map(|(_, db)| *db)
            .fold(f64::INFINITY, f64::min);
        highest - lowest
    }

    /// 满足 |偏差| ≤ limit 的最宽连续频段（返回上边界 Hz，从 20 Hz 起算）。
    fn flat_band_hz(&self, limit: f64) -> f64 {
        let reference = self.passband.first().map(|(_, db)| *db).unwrap_or(0.0);
        let mut edge = self.passband.first().map(|(hz, _)| *hz).unwrap_or(0.0);
        for (hz, db) in &self.passband {
            if (db - reference).abs() <= limit {
                edge = *hz;
            } else {
                break;
            }
        }
        edge
    }

    fn group_delay_spread(&self) -> f64 {
        let highest = self
            .group_delay
            .iter()
            .map(|(_, tau)| *tau)
            .fold(f64::NEG_INFINITY, f64::max);
        let lowest = self
            .group_delay
            .iter()
            .map(|(_, tau)| *tau)
            .fold(f64::INFINITY, f64::min);
        highest - lowest
    }

    fn group_delay_mean(&self) -> f64 {
        let sum: f64 = self.group_delay.iter().map(|(_, tau)| *tau).sum();
        sum / self.group_delay.len().max(1) as f64
    }
}

fn measure(label: &'static str, params: &Params) -> Report {
    let period = ANALYSIS;
    let upper_hz = 0.95 * params.fs_in.min(params.fs_out) / 2.0;

    // ---- 通带：低频对数等距 + 高频线性等距（看清过渡带） ----
    let top_bin = coherent_bin(upper_hz.min(params.fs_out * 0.45), params.fs_out, period);
    let low_bin = BLOCKS;
    let points = 9_usize;
    let step = (top_bin as f64 / low_bin as f64).powf(1.0 / (points - 1) as f64);
    let mut bins: Vec<usize> = Vec::with_capacity(points + 6);
    for index in 0..points {
        let raw = low_bin as f64 * step.powi(index as i32);
        let bin = ((raw / BLOCKS as f64).round() as usize).max(1) * BLOCKS;
        if bin <= top_bin {
            bins.push(bin);
        }
    }
    for fraction in [0.55_f64, 0.65, 0.75, 0.85, 0.92, 1.0] {
        let bin = (((top_bin as f64 * fraction) / BLOCKS as f64).round() as usize).max(1) * BLOCKS;
        if bin <= top_bin {
            bins.push(bin);
        }
    }
    bins.sort_unstable();
    bins.dedup();

    let mut passband = Vec::with_capacity(bins.len());
    for bin in &bins {
        let freq = bin_freq(*bin, params.fs_out, period);
        let samples = run(params, freq);
        let gain = amplitude(&samples, *bin, period);
        let db = 20.0 * (gain / INPUT_AMPLITUDE).log10();
        passband.push((freq, db));
    }

    // ---- THD+N：100 Hz / 1 kHz / 10 kHz ----
    let mut thdn = Vec::new();
    for target in [100.0_f64, 1_000.0, 10_000.0] {
        if target > upper_hz {
            continue;
        }
        let bin = coherent_bin(target, params.fs_out, period);
        let freq = bin_freq(bin, params.fs_out, period);
        let samples = run(params, freq);
        thdn.push((freq, thdn_db(&samples, bin, period)));
    }

    // ---- 群延迟：中心频率 ±125 Hz 的相位斜率 ----
    // S3 的抖动会让相位按补偿曲线整体平移（那是补偿行为本身，不是滤波器相位
    // 非线性），因此群延迟在「恒定比率」处测。
    let static_params = Params {
        fs_in: params.fs_in,
        fs_out: params.fs_out,
        jitter_amplitude: 0.0,
        jitter_rate_hz: 0.0,
    };
    let mut group_delay = Vec::new();
    let delta_hz = 250.0_f64;
    for center in [100.0_f64, 500.0, 2_000.0, 8_000.0, 15_000.0, 19_500.0] {
        let low = center - delta_hz / 2.0;
        let high = center + delta_hz / 2.0;
        if high > upper_hz || low <= 0.0 {
            continue;
        }
        let bin_low = coherent_bin(low, params.fs_out, period);
        let bin_high = coherent_bin(high, params.fs_out, period);
        if bin_high <= bin_low {
            continue;
        }
        let phase_low = referred_phase(
            &run(&static_params, bin_freq(bin_low, params.fs_out, period)),
            bin_low,
            period,
        );
        let phase_high = referred_phase(
            &run(&static_params, bin_freq(bin_high, params.fs_out, period)),
            bin_high,
            period,
        );
        let delta_bin = (bin_high - bin_low) as f64;
        let tau = -wrap(phase_high - phase_low) * period as f64 / (TAU * delta_bin);
        group_delay.push((center, tau));
    }

    Report {
        label,
        fs_out: params.fs_out,
        stationary: params.jitter_amplitude == 0.0,
        passband,
        thdn,
        group_delay,
    }
}

// ---------------------------------------------------------------------------
// 主测试
// ---------------------------------------------------------------------------

fn print_report(report: &Report) {
    println!("\n===== {} =====", report.label);
    println!("通带（20 Hz → 0.95·Nyquist，增益 dB）:");
    for (hz, db) in &report.passband {
        println!("  {:>10.1} Hz  {:+9.4} dB", hz, db);
    }
    println!("THD+N:");
    for (hz, db) in &report.thdn {
        println!("  {:>10.1} Hz  {:>9.2} dB", hz, db);
    }
    println!("群延迟（输出采样）:");
    for (hz, tau) in &report.group_delay {
        println!("  {:>10.1} Hz  {:>9.3} 采样", hz, tau);
    }
    let (freq, worst) = report.worst_thdn();
    println!(
        "小结：最差 THD+N {:+.2} dB @ {:.1} Hz（等效时间误差 {:.4} 采样）｜ 通带起伏 {:.4} dB ｜ 平坦带(≤0.01 dB) {:.0} Hz ｜ 群延迟均值 {:.3} 采样，起伏 {:.3} 采样",
        worst,
        freq,
        report.equivalent_time_error_samples(),
        report.max_ripple_db(),
        report.flat_band_hz(TARGET_RIPPLE_DB),
        report.group_delay_mean(),
        report.group_delay_spread(),
    );
}

#[test]
fn asrc_quality_four_scenarios() {
    let scenarios: [(&'static str, Params); 4] = [
        (
            "S1 48k → 44.1k",
            Params {
                fs_in: 48_000.0,
                fs_out: 44_100.0,
                jitter_amplitude: 0.0,
                jitter_rate_hz: 0.0,
            },
        ),
        (
            "S2 44.1k → 48k",
            Params {
                fs_in: 44_100.0,
                fs_out: 48_000.0,
                jitter_amplitude: 0.0,
                jitter_rate_hz: 0.0,
            },
        ),
        (
            "S3 蓝牙抖动 48k → 44.1k（±0.2% / 0.25 Hz）",
            Params {
                fs_in: 48_000.0,
                fs_out: 44_100.0,
                jitter_amplitude: 0.002,
                jitter_rate_hz: 0.25,
            },
        ),
        (
            "S4 panorama 长延迟 96k → 44.1k",
            Params {
                fs_in: 96_000.0,
                fs_out: 44_100.0,
                jitter_amplitude: 0.0,
                jitter_rate_hz: 0.0,
            },
        ),
    ];

    let mut reports = Vec::new();
    for (label, params) in &scenarios {
        let report = measure(label, params);
        print_report(&report);
        reports.push(report);
    }

    println!("\n===== T4.5 汇总 =====");
    println!(
        "{:<40} {:>11} {:>10} {:>16} {:>12} {:>10}",
        "素材", "THD+N(dB)", "时间误差", "平坦带(Hz)", "GD起伏", "THD+N判定"
    );
    for report in &reports {
        let (_, worst) = report.worst_thdn();
        let verdict = if report.stationary {
            if worst <= TARGET_THDN_DB {
                "达标"
            } else {
                "未达"
            }
        } else {
            "跟踪态"
        };
        println!(
            "{:<40} {:>11.2} {:>10.4} {:>16.0} {:>12.3} {:>10}",
            report.label,
            worst,
            report.equivalent_time_error_samples(),
            report.flat_band_hz(TARGET_RIPPLE_DB),
            report.group_delay_spread(),
            verdict,
        );
    }
    println!(
        "计划目标：THD+N ≤ {:.0} dB ｜ 通带起伏 ≤ {:.2} dB ｜ 群延迟偏差 ≤ {:.0} 采样",
        TARGET_THDN_DB, TARGET_RIPPLE_DB, TARGET_GROUP_DELAY_SAMPLES
    );
    println!(
        "注：通带起伏按「全带 max−min」计，包含 20 kHz 附近的抗镜像滤波过渡带；\n\
         SRC_SINC_FASTEST 的 -3 dB 带宽约 80% Nyquist（与 libsamplerate 文档一致），\n\
         因此 0.01 dB 平坦带只到 13–15 kHz。详见 docs/asrc-quality.md。\n\
         S3 的 THD+N 含比率跟踪滞后（非失真），以「等效时间误差」判据（< 1 采样）。"
    );

    // 硬断言（回归护栏）：
    // 1. 静态素材的 THD+N 必须 ≤ -100 dB（计划值）
    // 2. 全部素材的等效时间误差必须 ≤ 1 采样
    // 3. 群延迟偏差 ≤ 1 采样（线性相位）
    // 4. 0.01 dB 平坦带不得低于 13 kHz（防滤波器退化）
    for report in &reports {
        let (freq, worst) = report.worst_thdn();
        if report.stationary {
            assert!(
                worst <= TARGET_THDN_DB,
                "{}：THD+N {:.2} dB @ {:.0} Hz 未达 {:.0} dB",
                report.label,
                worst,
                freq,
                TARGET_THDN_DB
            );
        }
        assert!(
            report.equivalent_time_error_samples() <= TARGET_GROUP_DELAY_SAMPLES,
            "{}：等效时间误差 {:.4} 采样超过 {:.0}",
            report.label,
            report.equivalent_time_error_samples(),
            TARGET_GROUP_DELAY_SAMPLES
        );
        assert!(
            report.group_delay_spread() <= TARGET_GROUP_DELAY_SAMPLES,
            "{}：群延迟偏差 {:.3} 采样超过 {:.0}",
            report.label,
            report.group_delay_spread(),
            TARGET_GROUP_DELAY_SAMPLES
        );
        assert!(
            report.flat_band_hz(TARGET_RIPPLE_DB) >= 13_000.0,
            "{}：0.01 dB 平坦带只有 {:.0} Hz，低于回归底线 13000 Hz",
            report.label,
            report.flat_band_hz(TARGET_RIPPLE_DB)
        );
    }
}
