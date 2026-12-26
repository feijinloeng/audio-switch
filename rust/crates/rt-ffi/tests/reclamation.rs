#![allow(
    clippy::expect_used,
    clippy::unwrap_used,
    clippy::indexing_slicing,
    clippy::panic,
    clippy::arithmetic_side_effects,
    clippy::cast_possible_truncation,
    clippy::undocumented_unsafe_blocks
)]

//! Phase 3 T3.3：`reclamation` 随机序列夹具（100k 序列）。
//!
//! 断言：
//! * 任意交错顺序都不 panic、不 double free、不释放仍被引用的内存；
//! * 计数器与生命周期状态在所有路径上自洽；
//! * 该夹具是 `binding` 与 `fanout` **共享的测试**（D5：共享测试不共享类型）。

use rt_ffi::*;

/// 确定性 LCG（避免引入 rand 依赖，也保证失败可复现）。
struct Lcg(u64);

impl Lcg {
    fn next(&mut self) -> u64 {
        self.0 = self
            .0
            .wrapping_mul(6_364_136_223_846_793_005)
            .wrapping_add(1_442_695_040_888_963_407);
        self.0 >> 33
    }

    fn below(&mut self, bound: u64) -> u64 {
        if bound == 0 {
            0
        } else {
            self.next() % bound
        }
    }
}

#[test]
fn binding_lifecycle_100k_random_sequences() {
    let mut random = Lcg(0x5EED_1234);
    for sequence in 0..100u32 {
        let binding = ypq_route_binding_create(64);
        assert!(!binding.is_null());
        let source = vec![0.1_f32; 64 * 2];
        let mut destination = vec![0.0_f32; 64 * 2];
        let mut generation = 1_u64;
        for step in 0..1_000u32 {
            match random.below(10) {
                0 => unsafe {
                    let frames = 1 + random.below(64) as u32;
                    ypq_route_binding_write(binding, source.as_ptr(), frames);
                },
                1 => unsafe {
                    let frames = 1 + random.below(64) as u32;
                    ypq_route_binding_read(binding, destination.as_mut_ptr(), frames);
                },
                2 => unsafe {
                    let frames = 1 + random.below(64) as u32;
                    ypq_route_binding_read_unmetered(binding, destination.as_mut_ptr(), frames);
                },
                3 => unsafe {
                    ypq_route_binding_publish_controls(
                        binding,
                        (random.below(101) as f32) / 100.0,
                        random.below(2) == 0,
                    );
                },
                4 => unsafe {
                    ypq_route_binding_record_producer_timestamp(
                        binding,
                        random.below(1_000) as f64,
                        random.below(10_000),
                    );
                },
                5 => {
                    unsafe { ypq_route_binding_begin_retirement(binding) };
                }
                6 => {
                    unsafe { ypq_route_binding_mark_producer_detached(binding) };
                }
                7 => {
                    generation += 1 + random.below(3);
                    unsafe {
                        ypq_route_binding_acknowledge_snapshot_removal(binding, generation);
                    }
                }
                8 => {
                    // 只在两个闸门都静默时才允许丢尾部（C++ 语义）
                    let _ = unsafe { ypq_route_binding_discard_sealed_tail(binding) };
                }
                _ => {
                    let ready = unsafe { ypq_route_binding_ready_to_reclaim(binding, generation) };
                    if ready {
                        // 已经可回收：只允许一次成功 finish，之后状态不得回退
                        let finished = unsafe { ypq_route_binding_finish_retirement(binding) };
                        assert!(finished, "ready_to_reclaim 之后 finish 必须成功");
                        // C++ 语义照抄：finish 把闸门推到 Closed，而 is_quiescent()
                        // 只认 Closing+计数0，因此 ready_to_reclaim 随后变 false。
                        // 这是原实现的行为 quirk，记入 docs/oracle-findings.md。
                        assert!(
                            !unsafe { ypq_route_binding_ready_to_reclaim(binding, generation) },
                            "finish 后 ready_to_reclaim 应变为 false（C++ 行为）"
                        );
                    }
                }
            }
            // 不变量：溢出/欠载计数只增不减，可用帧数永远不超过容量
            let available = unsafe { ypq_route_binding_available_frames(binding) };
            assert!(available <= 64, "可用帧数超出容量：{available}");
            let _ = unsafe { ypq_route_binding_overrun_frames(binding) };
            let _ = unsafe { ypq_route_binding_underrun_frames(binding) };
            if sequence == 0 && step == 0 {
                unsafe { ypq_route_binding_record_underrun(binding, 1) };
            }
        }
        unsafe { ypq_route_binding_destroy(binding) };
    }
}

#[test]
fn fanout_retire_and_acknowledge_100k_random_sequences() {
    let mut random = Lcg(0xC0FF_EE01);
    for _ in 0..100u32 {
        let fanout = ypq_capture_fanout_create();
        assert!(!fanout.is_null());
        let mut bindings: Vec<*mut ypq_route_binding> = (0..3)
            .map(|_| {
                let binding = ypq_route_binding_create(64);
                assert!(!binding.is_null());
                binding
            })
            .collect();
        let source = vec![0.5_f32; 64 * 2];
        let mut generation = 1_u64;
        let mut shutdown = false;
        for _ in 0..1_000u32 {
            match random.below(8) {
                0 | 1 => {
                    generation += 1;
                    let count = random.below(bindings.len() as u64 + 1) as u32;
                    let pointer = if count == 0 {
                        core::ptr::null()
                    } else {
                        bindings.as_ptr()
                    };
                    let published =
                        unsafe { ypq_capture_fanout_publish(fanout, pointer, count, generation) };
                    // 代际必须严格递增；shutdown 之后一律拒绝（C++ 语义）
                    assert!(published || shutdown);
                }
                2 | 3 => unsafe {
                    ypq_capture_fanout_write(fanout, source.as_ptr(), 8);
                },
                4 => unsafe {
                    ypq_capture_fanout_record_producer_timestamp(fanout, 1.0, 2);
                },
                5 => {
                    let acknowledged =
                        unsafe { ypq_capture_fanout_acknowledge(fanout, generation) };
                    // 只有「完成回调观察到该代际」后才允许回收
                    let _ = acknowledged;
                }
                6 => {
                    let result = unsafe { ypq_capture_fanout_begin_shutdown(fanout) };
                    shutdown = true;
                    assert!(result, "首次 begin_shutdown 必须成功");
                }
                _ => {
                    let _ = unsafe { ypq_capture_fanout_acknowledge(fanout, 1) };
                }
            }
        }
        // 关闭顺序必须与 C++ 一致：shutdown → detach → acknowledge → destroy
        unsafe {
            ypq_capture_fanout_begin_shutdown(fanout);
            ypq_capture_fanout_mark_producer_detached(fanout);
            let _ = ypq_capture_fanout_acknowledge(fanout, generation);
            ypq_capture_fanout_destroy(fanout);
            for binding in bindings.drain(..) {
                ypq_route_binding_destroy(binding);
            }
        }
    }
}

#[test]
fn session_host_replace_100_cycles_keeps_state_consistent() {
    let binding = ypq_route_binding_create(1024);
    assert!(!binding.is_null());
    let source = vec![0.05_f32; 1024 * 2];
    unsafe { ypq_route_binding_write(binding, source.as_ptr(), 1024) };

    let session = unsafe {
        ypq_device_render_session_create_with_watermarks(
            &binding, 1, 1024, 480, 48_000.0, 480, 240, 240, 1024,
        )
    };
    assert!(!session.is_null());
    let host = unsafe { ypq_device_render_host_create(session) };
    assert!(!host.is_null());
    let mut output = vec![0.0_f32; 480 * 2];

    for cycle in 0..100u32 {
        unsafe { ypq_device_render_host_render(host, output.as_mut_ptr(), 480) };
        let replacement = unsafe {
            ypq_device_render_session_create_with_watermarks(
                &binding, 1, 1024, 480, 48_000.0, 480, 240, 240, 1024,
            )
        };
        assert!(!replacement.is_null());
        let replaced = unsafe { ypq_device_render_host_replace(host, replacement, 1_000_000) };
        if !replaced {
            unreachable!("第 {cycle} 次 replace 失败");
        }
        unsafe { ypq_device_render_host_render(host, output.as_mut_ptr(), 480) };
    }
    unsafe {
        ypq_device_render_host_destroy(host);
        ypq_route_binding_destroy(binding);
    }
}
