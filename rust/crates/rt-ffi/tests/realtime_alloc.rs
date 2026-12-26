#![allow(
    clippy::expect_used,
    clippy::unwrap_used,
    clippy::indexing_slicing,
    clippy::panic,
    clippy::undocumented_unsafe_blocks
)]

//! 实时安全夹具（T1.5 / §5.3）：
//! 回调路径零分配、零锁。
//!
//! 做法：注册自定义 `GlobalAlloc`，用 `#[cfg(test)]` 的 **thread_local 标志**
//! 标记「当前在回调里」。生产代码禁 `thread_local!`，测试夹具例外（§5.3）。
//! 标志用 `Cell<bool>` + const 初始化，首次访存不分配。

use std::alloc::{GlobalAlloc, Layout, System};
use std::cell::Cell;

use objc2_core_audio_types::{AudioBuffer, AudioBufferList};
use rt_ffi::*;

thread_local! {
    static IN_CALLBACK: Cell<bool> = const { Cell::new(false) };
    static VIOLATIONS: Cell<usize> = const { Cell::new(0) };
}

struct TrackingAllocator;

fn record_allocation() {
    let inside = IN_CALLBACK.with(|flag| flag.get());
    if inside {
        VIOLATIONS.with(|violations| {
            violations.set(violations.get().saturating_add(1));
        });
    }
}

unsafe impl GlobalAlloc for TrackingAllocator {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        record_allocation();
        // SAFETY: 直接转发给系统分配器。
        unsafe { System.alloc(layout) }
    }

    unsafe fn dealloc(&self, pointer: *mut u8, layout: Layout) {
        // SAFETY: 直接转发给系统分配器。
        unsafe { System.dealloc(pointer, layout) }
    }

    unsafe fn realloc(&self, pointer: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        record_allocation();
        // SAFETY: 直接转发给系统分配器。
        unsafe { System.realloc(pointer, layout, new_size) }
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        record_allocation();
        // SAFETY: 直接转发给系统分配器。
        unsafe { System.alloc_zeroed(layout) }
    }
}

#[global_allocator]
static ALLOCATOR: TrackingAllocator = TrackingAllocator;

fn begin_callback() {
    VIOLATIONS.with(|violations| violations.set(0));
    IN_CALLBACK.with(|flag| flag.set(true));
}

fn end_callback() -> usize {
    IN_CALLBACK.with(|flag| flag.set(false));
    VIOLATIONS.with(|violations| violations.get())
}

const FRAMES: u32 = 480;

#[test]
fn ring_write_read_never_allocates() {
    // 容量必须放得下 FRAMES（环形缓冲按容量截断短写，这是 C++ 语义）
    let ring = ypq_ring_buffer_create(1024);
    assert!(!ring.is_null());
    let source = vec![0.5_f32; FRAMES as usize * 2];
    let mut destination = vec![0.0_f32; FRAMES as usize * 2];
    begin_callback();
    let written = unsafe { ypq_ring_buffer_write(ring, source.as_ptr(), FRAMES) };
    let read = unsafe { ypq_ring_buffer_read(ring, destination.as_mut_ptr(), FRAMES) };
    let allocations = end_callback();
    assert_eq!(written, FRAMES);
    assert_eq!(read, FRAMES);
    assert_eq!(allocations, 0, "ring 回调路径发生分配");
    unsafe { ypq_ring_buffer_destroy(ring) };
}

#[test]
fn binding_callbacks_never_allocate() {
    let binding = ypq_route_binding_create(512);
    assert!(!binding.is_null());
    let source = vec![0.25_f32; 512 * 2];
    let mut destination = vec![0.0_f32; 512 * 2];
    begin_callback();
    unsafe {
        ypq_route_binding_write(binding, source.as_ptr(), 512);
        ypq_route_binding_read(binding, destination.as_mut_ptr(), 512);
        ypq_route_binding_publish_controls(binding, 0.5, false);
        ypq_route_binding_record_producer_timestamp(binding, 1.0, 2);
        ypq_route_binding_record_underrun(binding, 1);
    }
    let allocations = end_callback();
    assert_eq!(allocations, 0, "binding 回调路径发生分配");
    unsafe { ypq_route_binding_destroy(binding) };
}

#[test]
fn limiter_and_mixer_never_allocate() {
    let limiter = ypq_bus_limiter_create(48_000.0, 0.944, 12.0);
    assert!(!limiter.is_null());
    let mut bus = vec![0.6_f32; FRAMES as usize * 2];
    let source = vec![0.1_f32; FRAMES as usize * 2];
    let sources = [source.as_ptr()];
    let gains = [1.0_f32];
    begin_callback();
    unsafe {
        ypq_realtime_mixer_mix(
            sources.as_ptr(),
            gains.as_ptr(),
            1,
            bus.as_mut_ptr(),
            FRAMES,
        );
        ypq_bus_limiter_process(limiter, bus.as_mut_ptr(), FRAMES);
    }
    let allocations = end_callback();
    assert_eq!(allocations, 0, "mixer/limiter 回调路径发生分配");
    unsafe { ypq_bus_limiter_destroy(limiter) };
}

#[test]
fn asrc_callback_never_allocates() {
    let asrc = ypq_adaptive_asrc_create(512);
    let binding = ypq_route_binding_create(512);
    assert!(!asrc.is_null() && !binding.is_null());
    let source = vec![0.1_f32; 512 * 2];
    let mut output = vec![0.0_f32; 512 * 2];
    unsafe { ypq_route_binding_write(binding, source.as_ptr(), 512) };
    begin_callback();
    let produced =
        unsafe { ypq_adaptive_asrc_process(asrc, binding, output.as_mut_ptr(), FRAMES, 1.0) };
    let allocations = end_callback();
    assert!(produced > 0);
    assert_eq!(allocations, 0, "asrc 回调路径发生分配");
    unsafe {
        ypq_adaptive_asrc_destroy(asrc);
        ypq_route_binding_destroy(binding);
    }
}

#[test]
fn session_render_never_allocates() {
    let binding = ypq_route_binding_create(1024);
    assert!(!binding.is_null());
    let session = unsafe {
        ypq_device_render_session_create_with_watermarks(
            &binding, 1, 1024, FRAMES, 48_000.0, 480, 240, 240, 1024,
        )
    };
    assert!(!session.is_null());
    let mut source = vec![0.2_f32; 1024 * 2];
    unsafe { ypq_route_binding_write(binding, source.as_ptr(), 1024) };
    let mut output = vec![0.0_f32; FRAMES as usize * 2];
    begin_callback();
    unsafe { ypq_device_render_session_render(session, output.as_mut_ptr(), FRAMES) };
    let allocations = end_callback();
    assert_eq!(allocations, 0, "session.render 回调路径发生分配");
    source[0] = 0.0;
    unsafe {
        ypq_device_render_session_destroy(session);
        ypq_route_binding_destroy(binding);
    }
}

#[test]
fn host_and_fanout_callbacks_never_allocate() {
    let binding = ypq_route_binding_create(512);
    let fanout = ypq_capture_fanout_create();
    let session = unsafe {
        ypq_device_render_session_create_with_watermarks(
            &binding, 1, 512, FRAMES, 48_000.0, 480, 240, 240, 512,
        )
    };
    let host = unsafe { ypq_device_render_host_create(session) };
    assert!(!binding.is_null() && !fanout.is_null() && !host.is_null());
    unsafe { ypq_capture_fanout_publish(fanout, &binding, 1, 1) };

    let source = vec![0.3_f32; 512 * 2];
    let mut output = vec![0.0_f32; FRAMES as usize * 2];
    begin_callback();
    unsafe {
        ypq_capture_fanout_write(fanout, source.as_ptr(), 256);
        ypq_device_render_host_render(host, output.as_mut_ptr(), FRAMES);
        ypq_device_render_host_record_callback_timestamp(host, 1.0, 2);
        ypq_capture_fanout_record_producer_timestamp(fanout, 1.0, 2);
    }
    let allocations = end_callback();
    assert_eq!(allocations, 0, "host/fanout 回调路径发生分配");
    unsafe {
        ypq_device_render_host_destroy(host);
        ypq_capture_fanout_destroy(fanout);
        ypq_route_binding_destroy(binding);
    }
}

#[repr(C)]
struct TwoBufferList {
    number_buffers: u32,
    buffers: [AudioBuffer; 2],
}

#[test]
fn capture_input_queue_callbacks_never_allocate() {
    let queue = ypq_capture_input_queue_create(512, 8, 2, 4);
    assert!(!queue.is_null());
    let mut left = vec![0.25_f32; 1024];
    let mut right = vec![0.5_f32; 1024];
    let source = TwoBufferList {
        number_buffers: 2,
        buffers: [
            AudioBuffer {
                mNumberChannels: 1,
                mDataByteSize: 4096,
                mData: left.as_mut_ptr().cast(),
            },
            AudioBuffer {
                mNumberChannels: 1,
                mDataByteSize: 4096,
                mData: right.as_mut_ptr().cast(),
            },
        ],
    };
    let input = (&source as *const TwoBufferList).cast::<AudioBufferList>();
    let mut frames = 0_u32;
    begin_callback();
    let enqueued = unsafe { ypq_capture_input_queue_enqueue(queue, input) };
    let read = unsafe { ypq_capture_input_queue_begin_read(queue, &mut frames) };
    unsafe { ypq_capture_input_queue_end_read(queue) };
    let allocations = end_callback();
    assert!(enqueued);
    assert!(!read.is_null());
    assert_eq!(frames, 512);
    assert_eq!(allocations, 0, "capture input queue 回调路径发生分配");
    assert_eq!(unsafe { ypq_capture_input_queue_dropped_blocks(queue) }, 0);
    unsafe { ypq_capture_input_queue_destroy(queue) };
    left[0] = 0.0;
    right[0] = 0.0;
}
