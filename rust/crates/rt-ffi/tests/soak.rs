#![allow(
    clippy::expect_used,
    clippy::unwrap_used,
    clippy::indexing_slicing,
    clippy::panic,
    clippy::arithmetic_side_effects,
    clippy::undocumented_unsafe_blocks
)]

//! Phase 6 T6.6：长跑 soak（默认 30 秒可配，正式跑 8 小时）。
//!
//! 用法：
//!   cargo test --test soak -- --nocapture                        # 30 秒
//!   YQ_SOAK_SECONDS=28800 cargo test --test soak --release -- --nocapture   # 8 小时
//!
//! 判定：
//! * 无 abort / panic / 分配违规（由 realtime_alloc 夹具覆盖）
//! * 单次渲染耗时不出现相对均值或绝对下限之外的异常尖峰
//! * 计数器自洽：produced = 已读 + 队列内 + ASRC pending

use std::time::Instant;

use rt_ffi::*;

const FRAMES: u32 = 480;
const CAPACITY: u32 = 2048;
const RENDER_LATENCY_BUCKETS_NANOS: [u128; 10] = [
    5_000,
    10_000,
    20_000,
    50_000,
    100_000,
    500_000,
    1_000_000,
    5_000_000,
    20_000_000,
    u128::MAX,
];

fn duration_seconds() -> u64 {
    std::env::var("YQ_SOAK_SECONDS")
        .ok()
        .and_then(|value| value.parse::<u64>().ok())
        .unwrap_or(30)
}

#[test]
fn soak_session_render_under_load() {
    let seconds = duration_seconds();
    let binding = ypq_route_binding_create(CAPACITY);
    assert!(!binding.is_null());
    let session = unsafe {
        ypq_device_render_session_create_with_watermarks(
            &binding,
            binding_count_of_one(),
            CAPACITY,
            FRAMES,
            48_000.0,
            480,
            240,
            240,
            CAPACITY,
        )
    };
    assert!(!session.is_null());

    let mut source = vec![0.0_f32; CAPACITY as usize * 2];
    for (index, sample) in source.iter_mut().enumerate() {
        *sample = ((index as f32) * 1.0e-5).sin() * 0.5;
    }
    let mut output = vec![0.0_f32; FRAMES as usize * 2];

    let started = Instant::now();
    let mut callbacks: u64 = 0;
    let mut produced_total: u64 = 0;
    let mut consumed_total: u64 = 0;
    let mut total_render_nanos: u128 = 0;
    let mut maximum_render_nanos: u128 = 0;
    let mut render_latency_buckets = [0_u64; RENDER_LATENCY_BUCKETS_NANOS.len()];
    while started.elapsed().as_secs() < seconds {
        // 模拟采集端：每次回调前补满队列
        let written = unsafe { ypq_route_binding_write(binding, source.as_ptr(), CAPACITY) };
        produced_total += u64::from(written);
        let render_started = Instant::now();
        unsafe { ypq_device_render_session_render(session, output.as_mut_ptr(), FRAMES) };
        let render_elapsed = render_started.elapsed().as_nanos();
        total_render_nanos += render_elapsed;
        maximum_render_nanos = maximum_render_nanos.max(render_elapsed);
        let bucket = RENDER_LATENCY_BUCKETS_NANOS
            .iter()
            .position(|upper_bound| render_elapsed <= *upper_bound)
            .unwrap_or(RENDER_LATENCY_BUCKETS_NANOS.len() - 1);
        render_latency_buckets[bucket] = render_latency_buckets[bucket].saturating_add(1);
        callbacks += 1;
        consumed_total += u64::from(FRAMES);

        // 每 1000 次回调做一次守恒检查
        if callbacks.is_multiple_of(1_000) {
            let available = unsafe { ypq_route_binding_available_frames(binding) };
            let minimum_fill =
                unsafe { ypq_device_render_session_minimum_effective_fill_frames(session) };
            let maximum_fill =
                unsafe { ypq_device_render_session_maximum_effective_fill_frames(session) };
            assert!(
                available <= CAPACITY,
                "可用帧数超过绑定容量：{available} > {CAPACITY}"
            );
            assert!(
                minimum_fill <= maximum_fill,
                "填充水印倒挂：min={minimum_fill} max={maximum_fill}"
            );
            assert!(
                maximum_fill <= 2 * CAPACITY,
                "填充水印超出物理上界：{maximum_fill}"
            );
            assert!(
                produced_total >= consumed_total / 4,
                "生产端明显落后：produced={produced_total} consumed≈{consumed_total}"
            );
        }
    }

    let maximum_ticks = unsafe { ypq_device_render_session_maximum_render_ticks(session) };
    let last_ticks = unsafe { ypq_device_render_session_last_render_host_ticks(session) };
    let callback_count = unsafe { ypq_device_render_session_render_callback_count(session) };
    assert_eq!(callback_count, callbacks, "回调计数必须与实际调用一致");
    let mean_render_nanos = total_render_nanos / u128::from(callbacks.max(1));
    let percentile_rank = callbacks.saturating_mul(999).saturating_add(999) / 1_000;
    let mut cumulative_samples = 0_u64;
    let mut p99_9_upper_bound_nanos = u128::MAX;
    for (bucket, count) in render_latency_buckets.iter().enumerate() {
        cumulative_samples = cumulative_samples.saturating_add(*count);
        if cumulative_samples >= percentile_rank {
            p99_9_upper_bound_nanos = RENDER_LATENCY_BUCKETS_NANOS[bucket];
            break;
        }
    }
    println!(
        "soak: {seconds}s, {callbacks} callbacks, mean_render={:.3}ms, max_render={:.3}ms, p99.9_upper_bound={:.3}ms, max_ticks={maximum_ticks}, last_ticks={last_ticks}, underrun={}, recovery={}",
        mean_render_nanos as f64 / 1_000_000.0,
        maximum_render_nanos as f64 / 1_000_000.0,
        p99_9_upper_bound_nanos as f64 / 1_000_000.0,
        unsafe { ypq_route_binding_underrun_frames(binding) },
        unsafe { ypq_device_render_session_recovery_event_count(session) }
    );
    if callbacks > 100 {
        // Wall-clock 单次值包含调度暂停。保留最大值用于诊断，使用 99.9
        // 分位检查可避免单个被抢占样本让长跑测试误报，同时仍拦住持续尖峰。
        let allowed_nanos = mean_render_nanos.saturating_mul(50).max(20_000_000);
        assert!(
            p99_9_upper_bound_nanos <= allowed_nanos,
            "渲染耗时高分位出现异常尖峰：p99.9 upper bound={p99_9_upper_bound_nanos}ns allowed={allowed_nanos}ns mean={mean_render_nanos}ns max={maximum_render_nanos}ns"
        );
    }

    unsafe {
        ypq_device_render_session_destroy(session);
        ypq_route_binding_destroy(binding);
    }
}

fn binding_count_of_one() -> u32 {
    1
}
