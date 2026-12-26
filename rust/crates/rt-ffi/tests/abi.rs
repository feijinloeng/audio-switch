#![allow(
    clippy::expect_used,
    clippy::unwrap_used,
    clippy::indexing_slicing,
    clippy::panic,
    clippy::arithmetic_side_effects,
    clippy::while_let_on_iterator,
    clippy::undocumented_unsafe_blocks
)]

//! ABI 守卫测试（§5.2.5 / M1 / Spike 2）。
//!
//! 断言：
//! 1. 所有不透明类型的 `size_of` / `align_of` 与 C 头文件的空结构等价；
//! 2. `AudioBufferList` / `AudioBuffer` 的字段偏移与 Apple 头文件一致；
//! 3. 所有导出符号与 `include/*.h` 的声明一一对应；
//! 4. 柔性数组布局满足 `offset_of + n * size_of::<AudioBuffer>()`。

use core::mem::{align_of, offset_of, size_of};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::process::Command;

use objc2_core_audio_types::{AudioBuffer, AudioBufferList};

use rt_ffi::*;

#[test]
fn opaque_types_are_zero_sized_like_c_forward_declarations() {
    assert_eq!(size_of::<ypq_ring_buffer>(), 0);
    assert_eq!(size_of::<ypq_callback_gate>(), 0);
    assert_eq!(size_of::<ypq_bus_limiter>(), 0);
    assert_eq!(size_of::<ypq_clock_bridge>(), 0);
    assert_eq!(size_of::<ypq_route_binding>(), 0);
    assert_eq!(size_of::<ypq_adaptive_asrc>(), 0);
    assert_eq!(size_of::<ypq_capture_fanout>(), 0);
    assert_eq!(size_of::<ypq_capture_input_queue>(), 0);
    assert_eq!(size_of::<ypq_device_render_session>(), 0);
    assert_eq!(size_of::<ypq_device_render_host>(), 0);
    assert_eq!(align_of::<ypq_ring_buffer>(), 1);
    assert_eq!(align_of::<ypq_device_render_host>(), 1);
}

#[test]
fn audio_buffer_layout_matches_apple_header() {
    // struct AudioBuffer { UInt32 mNumberChannels; UInt32 mDataByteSize; void *mData; }
    assert_eq!(offset_of!(AudioBuffer, mNumberChannels), 0);
    assert_eq!(offset_of!(AudioBuffer, mDataByteSize), 4);
    assert_eq!(offset_of!(AudioBuffer, mData), 8);
    assert_eq!(size_of::<AudioBuffer>(), 16);
    assert_eq!(align_of::<AudioBuffer>(), 8);
}

#[test]
fn audio_buffer_list_flexible_array_layout_is_usable() {
    // struct AudioBufferList { UInt32 mNumberBuffers; AudioBuffer mBuffers[1]; }
    assert_eq!(offset_of!(AudioBufferList, mNumberBuffers), 0);
    assert_eq!(offset_of!(AudioBufferList, mBuffers), 8);
    assert_eq!(size_of::<AudioBufferList>(), 24);
    assert_eq!(align_of::<AudioBufferList>(), 8);

    // M1 / R3：柔性数组大小必须由 offset + n*size 计算，且按 AudioBufferList 对齐。
    for count in [1_usize, 2, 4, 8] {
        let bytes = offset_of!(AudioBufferList, mBuffers) + count * size_of::<AudioBuffer>();
        assert_eq!(bytes, 8 + count * 16);
        assert_eq!(bytes % align_of::<AudioBufferList>(), 0);
    }
}

/// 头文件里的 107 个函数名。
const ABI_FUNCTIONS: [&str; 107] = [
    // RealtimeRingBuffer.h (7)
    "ypq_ring_buffer_create",
    "ypq_ring_buffer_destroy",
    "ypq_ring_buffer_write",
    "ypq_ring_buffer_read",
    "ypq_ring_buffer_available_to_read",
    "ypq_ring_buffer_available_to_write",
    "ypq_ring_buffer_discard_all",
    // RealtimeCallbackGate.h (10)
    "ypq_callback_gate_create",
    "ypq_callback_gate_destroy",
    "ypq_callback_gate_try_enter",
    "ypq_callback_gate_leave",
    "ypq_callback_gate_begin_closing",
    "ypq_callback_gate_is_quiescent",
    "ypq_callback_gate_finish_closing",
    "ypq_callback_gate_close_and_wait",
    "ypq_callback_gate_has_idle_acknowledgement",
    "ypq_callback_gate_last_ack_generation",
    // RealtimeMixer.h (1)
    "ypq_realtime_mixer_mix",
    // RealtimeBusLimiter.h (3)
    "ypq_bus_limiter_create",
    "ypq_bus_limiter_destroy",
    "ypq_bus_limiter_process",
    // ClockDomainBridge.h (5)
    "ypq_clock_bridge_create",
    "ypq_clock_bridge_destroy",
    "ypq_clock_bridge_reset",
    "ypq_clock_bridge_update",
    "ypq_clock_bridge_update_for_frames",
    // RouteBinding.h (23)
    "ypq_route_binding_create",
    "ypq_route_binding_destroy",
    "ypq_route_binding_write",
    "ypq_route_binding_read",
    "ypq_route_binding_read_unmetered",
    "ypq_route_binding_record_underrun",
    "ypq_route_binding_overrun_frames",
    "ypq_route_binding_underrun_frames",
    "ypq_route_binding_producer_callback_count",
    "ypq_route_binding_produced_frames",
    "ypq_route_binding_record_producer_timestamp",
    "ypq_route_binding_last_producer_sample_time",
    "ypq_route_binding_last_producer_host_time",
    "ypq_route_binding_available_frames",
    "ypq_route_binding_publish_controls",
    "ypq_route_binding_published_gain",
    "ypq_route_binding_published_muted",
    "ypq_route_binding_begin_retirement",
    "ypq_route_binding_mark_producer_detached",
    "ypq_route_binding_acknowledge_snapshot_removal",
    "ypq_route_binding_discard_sealed_tail",
    "ypq_route_binding_ready_to_reclaim",
    "ypq_route_binding_finish_retirement",
    // AdaptiveASRC.h (5)
    "ypq_adaptive_asrc_create",
    "ypq_adaptive_asrc_destroy",
    "ypq_adaptive_asrc_reset",
    "ypq_adaptive_asrc_pending_frames",
    "ypq_adaptive_asrc_process",
    // CaptureFanout.h (14)
    "ypq_capture_fanout_create",
    "ypq_capture_fanout_destroy",
    "ypq_capture_fanout_publish",
    "ypq_capture_fanout_write",
    "ypq_capture_fanout_record_producer_timestamp",
    "ypq_capture_fanout_acknowledge",
    "ypq_capture_fanout_begin_shutdown",
    "ypq_capture_fanout_mark_producer_detached",
    "ypq_capture_input_queue_create",
    "ypq_capture_input_queue_destroy",
    "ypq_capture_input_queue_enqueue",
    "ypq_capture_input_queue_begin_read",
    "ypq_capture_input_queue_end_read",
    "ypq_capture_input_queue_dropped_blocks",
    // DeviceRenderSession.h (39)
    "ypq_device_render_session_create",
    "ypq_device_render_session_create_with_watermarks",
    "ypq_device_render_session_destroy",
    "ypq_device_render_session_render",
    "ypq_device_render_session_configure_delay",
    "ypq_device_render_session_prime_delay",
    "ypq_device_render_session_set_delay_frames",
    "ypq_device_render_session_current_delay_frames",
    "ypq_device_render_session_render_callback_count",
    "ypq_device_render_session_maximum_render_ticks",
    "ypq_device_render_session_last_render_host_ticks",
    "ypq_device_render_session_maximum_callback_frames",
    "ypq_device_render_session_low_watermark_event_count",
    "ypq_device_render_session_recovery_event_count",
    "ypq_device_render_session_partial_underrun_frames",
    "ypq_device_render_session_minimum_effective_fill_frames",
    "ypq_device_render_session_maximum_effective_fill_frames",
    "ypq_device_render_session_acknowledge_snapshot_removal",
    "ypq_device_render_session_ready_to_reclaim",
    "ypq_device_render_session_finish_retirement",
    "ypq_device_render_host_create",
    "ypq_device_render_host_destroy",
    "ypq_device_render_host_render",
    "ypq_device_render_host_set_delay_frames",
    "ypq_device_render_host_set_initial_gain",
    "ypq_device_render_host_replace",
    "ypq_device_render_host_render_callback_count",
    "ypq_device_render_host_maximum_render_ticks",
    "ypq_device_render_host_last_render_host_ticks",
    "ypq_device_render_host_maximum_callback_frames",
    "ypq_device_render_host_low_watermark_event_count",
    "ypq_device_render_host_recovery_event_count",
    "ypq_device_render_host_partial_underrun_frames",
    "ypq_device_render_host_minimum_effective_fill_frames",
    "ypq_device_render_host_maximum_effective_fill_frames",
    "ypq_device_render_host_record_callback_timestamp",
    "ypq_device_render_host_last_callback_sample_time",
    "ypq_device_render_host_last_callback_host_time",
    "ypq_device_render_host_acknowledge_snapshot_removal",
];

#[test]
fn abi_manifest_lists_107_unique_functions() {
    let mut names: Vec<&str> = ABI_FUNCTIONS.to_vec();
    names.sort_unstable();
    names.dedup();
    assert_eq!(names.len(), 107, "ABI 清单必须恰好 107 个唯一函数");
}

/// 与权威头文件逐项核对（运行 `cargo test` 时读取 `include/`）。
#[test]
fn header_declarations_match_abi_manifest() {
    let include = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../include");
    let entries = std::fs::read_dir(&include)
        .unwrap_or_else(|error| panic!("找不到冻结头文件目录 {}：{error}", include.display()));
    let mut declared: Vec<String> = Vec::new();
    for entry in entries {
        let path = entry
            .unwrap_or_else(|error| panic!("读取头文件目录项失败：{error}"))
            .path();
        if path.extension().and_then(|value| value.to_str()) != Some("h") {
            continue;
        }
        let text = std::fs::read_to_string(&path)
            .unwrap_or_else(|error| panic!("读取头文件 {} 失败：{error}", path.display()));
        for line in text.lines() {
            let trimmed = line.trim_start();
            if trimmed.starts_with('#') || trimmed.starts_with("//") {
                continue;
            }
            let bytes = trimmed.as_bytes();
            let mut cursor = 0;
            while let Some(found) = trimmed[cursor..].find("ypq_") {
                let start = cursor + found;
                let mut end = start;
                while end < bytes.len()
                    && (bytes[end].is_ascii_alphanumeric() || bytes[end] == b'_')
                {
                    end += 1;
                }
                // 只有紧接 `(` 的才是函数声明；`typedef ... (*name)(` 会停在 `)`。
                let mut next = end;
                while next < bytes.len() && bytes[next] == b' ' {
                    next += 1;
                }
                if next < bytes.len() && bytes[next] == b'(' {
                    declared.push(trimmed[start..end].to_string());
                }
                cursor = end.max(start + 4);
            }
        }
    }
    declared.sort_unstable();
    declared.dedup();

    let mut manifest: Vec<String> = ABI_FUNCTIONS
        .iter()
        .map(|name| (*name).to_string())
        .collect();
    manifest.sort();

    let missing: Vec<&String> = manifest
        .iter()
        .filter(|name| !declared.contains(name))
        .collect();
    let extra: Vec<&String> = declared
        .iter()
        .filter(|name| !manifest.contains(name))
        .collect();
    assert_eq!(
        declared.len(),
        manifest.len(),
        "头文件声明数 {} 与清单 {} 不一致；缺口={missing:?} 多余={extra:?}",
        declared.len(),
        manifest.len()
    );
    assert!(missing.is_empty(), "清单里缺失于头文件：{missing:?}");
    assert!(extra.is_empty(), "头文件里缺失于清单：{extra:?}");
}

/// 去掉注释与预处理行，把每条函数原型归一化为「返回类型|参数类型,...」。
/// 参数名不参与比较，`struct ` 关键字与空白/指针空格差异也不参与。
fn normalized_declarations(text: &str) -> BTreeMap<String, String> {
    let mut without_comments = String::with_capacity(text.len());
    let mut chars = text.chars().peekable();
    while let Some(ch) = chars.next() {
        if ch == '/' && chars.peek() == Some(&'/') {
            while let Some(next) = chars.next() {
                if next == '\n' {
                    without_comments.push('\n');
                    break;
                }
            }
        } else if ch == '/' && chars.peek() == Some(&'*') {
            chars.next();
            while let Some(next) = chars.next() {
                if next == '*' && chars.peek() == Some(&'/') {
                    chars.next();
                    break;
                }
            }
        } else {
            without_comments.push(ch);
        }
    }
    let filtered: String = without_comments
        .lines()
        .filter(|line| !line.trim_start().starts_with('#'))
        .collect::<Vec<_>>()
        .join("\n");
    let mut declarations = BTreeMap::new();
    for chunk in filtered.split(';') {
        let trimmed = chunk.trim();
        if trimmed.is_empty() || trimmed.contains("typedef") {
            continue;
        }
        let trimmed = trimmed.rsplit(['}', '{']).next().unwrap_or(trimmed).trim();
        let bytes = trimmed.as_bytes();
        let mut cursor = 0;
        while let Some(found) = trimmed[cursor..].find("ypq_") {
            let start = cursor + found;
            let mut end = start;
            while end < bytes.len() && (bytes[end].is_ascii_alphanumeric() || bytes[end] == b'_') {
                end += 1;
            }
            let mut next = end;
            while next < bytes.len() && bytes[next].is_ascii_whitespace() {
                next += 1;
            }
            if next < bytes.len() && bytes[next] == b'(' {
                let name = trimmed[start..end].to_string();
                let return_type = trimmed[..start].trim();
                let rest = &trimmed[next + 1..];
                let Some(close) = rest.rfind(')') else {
                    break;
                };
                let params = &rest[..close];
                declarations.insert(name, normalize_signature(return_type, params));
                break;
            }
            cursor = end.max(start + 4);
        }
    }
    declarations
}

fn compact_type(raw: &str) -> String {
    let stripped = raw.trim().replace("struct ", "");
    let mut collapsed = String::new();
    let mut last_space = false;
    for ch in stripped.chars() {
        if ch.is_whitespace() {
            if !last_space {
                collapsed.push(' ');
                last_space = true;
            }
        } else {
            collapsed.push(ch);
            last_space = false;
        }
    }
    collapsed
        .replace(" *", "*")
        .replace("* ", "*")
        .trim()
        .to_string()
}

fn normalize_signature(return_type: &str, params: &str) -> String {
    let trimmed = params.trim();
    let parameter_types: Vec<String> = if trimmed.is_empty() || trimmed == "void" {
        Vec::new()
    } else {
        trimmed
            .split(',')
            .map(|param| {
                let compact = compact_type(param);
                if let Some(star) = compact.rfind('*') {
                    compact[..=star].to_string()
                } else if let Some(space) = compact.rfind(' ') {
                    compact[..space].to_string()
                } else {
                    compact
                }
            })
            .collect()
    };
    format!(
        "{}|{}",
        compact_type(return_type),
        parameter_types.join(",")
    )
}

fn parse_header_file(path: &Path) -> BTreeMap<String, String> {
    let text = std::fs::read_to_string(path)
        .unwrap_or_else(|error| panic!("读取头文件 {} 失败：{error}", path.display()));
    normalized_declarations(&text)
}

fn parse_header_directory(directory: &Path) -> BTreeMap<String, String> {
    let mut declarations = BTreeMap::new();
    let entries = std::fs::read_dir(directory)
        .unwrap_or_else(|error| panic!("找不到头文件目录 {}：{error}", directory.display()));
    for entry in entries {
        let path = entry
            .unwrap_or_else(|error| panic!("读取头文件目录项失败：{error}"))
            .path();
        if path.extension().and_then(|value| value.to_str()) != Some("h") {
            continue;
        }
        declarations.extend(parse_header_file(&path));
    }
    declarations
}

fn find_cbindgen() -> Option<PathBuf> {
    if let Ok(explicit) = std::env::var("CBINDGEN") {
        let path = PathBuf::from(explicit);
        if path.is_file() {
            return Some(path);
        }
    }
    if Command::new("cbindgen").arg("--version").output().is_ok() {
        return Some(PathBuf::from("cbindgen"));
    }
    let home = std::env::var("HOME").ok()?;
    let cargo_bin = PathBuf::from(home).join(".cargo/bin/cbindgen");
    cargo_bin.is_file().then_some(cargo_bin)
}

/// Phase 8 方案：用 cbindgen 从 Rust 导出函数重新生成头文件，逐条对比
/// 归一化签名与冻结头文件。参数类型/返回类型任何变化都会让本测试失败。
#[test]
fn generated_header_signatures_match_frozen_headers() {
    let crate_dir = Path::new(env!("CARGO_MANIFEST_DIR"));
    let repo_root = crate_dir.join("../../..");
    let rust_dir = crate_dir.join("../..");
    let output = std::env::temp_dir().join(format!(
        "audio-switch-rt-ffi-abi-{}-{}.h",
        std::process::id(),
        std::thread::current().name().unwrap_or("test")
    ));
    let Some(cbindgen) = find_cbindgen() else {
        eprintln!("跳过 cbindgen ABI 对照：未安装 cbindgen，或未设置 CBINDGEN");
        return;
    };
    let result = Command::new(&cbindgen)
        .args([
            "--config",
            "cbindgen.toml",
            "--crate",
            "rt-ffi",
            "--output",
            output.to_str().expect("utf-8 output path"),
        ])
        .current_dir(&rust_dir)
        .output()
        .expect("run cbindgen");
    assert!(
        result.status.success(),
        "cbindgen 生成失败：{}",
        String::from_utf8_lossy(&result.stderr)
    );

    let frozen = parse_header_directory(&repo_root.join("include"));
    let generated = parse_header_file(&output);
    assert_eq!(
        generated.len(),
        ABI_FUNCTIONS.len(),
        "cbindgen 生成声明数 {} 与 ABI 清单 {} 不一致",
        generated.len(),
        ABI_FUNCTIONS.len()
    );
    for name in ABI_FUNCTIONS {
        let expected = frozen
            .get(name)
            .unwrap_or_else(|| panic!("冻结头文件缺少函数声明：{name}"));
        let actual = generated
            .get(name)
            .unwrap_or_else(|| panic!("cbindgen 输出缺少函数声明：{name}"));
        assert_eq!(
            actual, expected,
            "ABI 签名不一致：{name}\n  冻结头文件: {expected}\n  cbindgen:  {actual}"
        );
    }
    let _ = std::fs::remove_file(output);
}

#[test]
fn null_pointer_behaviour_matches_cpp() {
    unsafe {
        // 每个入口的空指针行为必须与 C++ 逐函数一致，不得「改进」成 panic。
        assert_eq!(ypq_ring_buffer_available_to_read(core::ptr::null()), 0);
        assert_eq!(ypq_ring_buffer_available_to_write(core::ptr::null()), 0);
        assert_eq!(ypq_ring_buffer_discard_all(core::ptr::null_mut()), 0);
        assert_eq!(
            ypq_ring_buffer_write(core::ptr::null_mut(), core::ptr::null(), 4),
            0
        );
        assert!(!ypq_callback_gate_try_enter(core::ptr::null_mut()));
        assert!(!ypq_callback_gate_is_quiescent(core::ptr::null()));
        assert_eq!(ypq_callback_gate_last_ack_generation(core::ptr::null()), 0);
        assert_eq!(ypq_route_binding_published_gain(core::ptr::null()), 1.0);
        assert!(!ypq_route_binding_published_muted(core::ptr::null()));
        assert_eq!(ypq_adaptive_asrc_pending_frames(core::ptr::null()), 0);
        assert_eq!(ypq_capture_input_queue_dropped_blocks(core::ptr::null()), 0);
        assert!(
            ypq_capture_input_queue_begin_read(core::ptr::null_mut(), core::ptr::null_mut())
                .is_null()
        );
        assert_eq!(
            ypq_device_render_session_current_delay_frames(core::ptr::null()),
            0
        );
        assert_eq!(
            ypq_device_render_host_render_callback_count(core::ptr::null()),
            0
        );
        assert!(!ypq_device_render_host_replace(
            core::ptr::null_mut(),
            core::ptr::null_mut(),
            0
        ));
        ypq_ring_buffer_destroy(core::ptr::null_mut());
        ypq_callback_gate_destroy(core::ptr::null_mut());
        ypq_bus_limiter_destroy(core::ptr::null_mut());
        ypq_clock_bridge_destroy(core::ptr::null_mut());
        ypq_route_binding_destroy(core::ptr::null_mut());
        ypq_adaptive_asrc_destroy(core::ptr::null_mut());
        ypq_capture_fanout_destroy(core::ptr::null_mut());
        ypq_capture_input_queue_destroy(core::ptr::null_mut());
        ypq_device_render_session_destroy(core::ptr::null_mut());
        ypq_device_render_host_destroy(core::ptr::null_mut());
    }
}

#[test]
fn create_rejects_invalid_arguments_like_cpp() {
    // 非 2 的幂容量
    assert!(ypq_ring_buffer_create(3).is_null());
    // 零容量
    assert!(ypq_adaptive_asrc_create(0).is_null());
    // 采样率 0 → 时钟桥拒绝
    assert!(ypq_clock_bridge_create(0.0, 480, 0.05, 0.001).is_null());
    // 队列非法上限
    assert!(ypq_capture_input_queue_create(0, 8, 1, 4).is_null());
    assert!(ypq_capture_input_queue_create(64, 8, 1, u32::MAX).is_null());
    // 空 binding 数组 → 会话拒绝
    unsafe {
        assert!(ypq_device_render_session_create(
            core::ptr::null(),
            0,
            512,
            480,
            48_000.0,
            480,
            240
        )
        .is_null());
    }
}

#[test]
fn null_binding_write_source_does_not_count_as_overrun() {
    unsafe {
        let binding = ypq_route_binding_create(64);
        assert!(!binding.is_null());
        assert_eq!(ypq_route_binding_write(binding, core::ptr::null(), 4), 0);
        assert_eq!(ypq_route_binding_overrun_frames(binding), 0);
        assert_eq!(ypq_route_binding_producer_callback_count(binding), 0);
        ypq_route_binding_destroy(binding);
    }
}
