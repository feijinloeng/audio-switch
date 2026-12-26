//! C ABI 导出层：107 个稳定函数（`ypq_*`），另含 1 个仅 `test-support`
//! feature 编译的测试辅助导出函数。
//!
//! 契约（§5.2）：
//! 1. 不透明类型固定写法 `#[repr(C)] pub struct ypq_x { _private: [u8; 0] }`，
//!    实体在 rt-core，用 `Box::into_raw` / `Box::from_raw` 转换。
//! 2. 所有 `*_create` 分配失败返回 `null_mut()`（对齐 C++ `new (std::nothrow)`）。
//! 3. 空指针检查行为与 C++ 逐函数对照，不做「改进」。
//! 4. 回调路径零分配、零锁、零日志、零阻塞、零 panic。
//!
//! 头文件权威副本在 `include/`（Phase 0–8 冻结，cbindgen 不得原地覆盖）。

#![allow(non_camel_case_types)]
#![allow(clippy::missing_safety_doc)]
#![cfg_attr(test, allow(clippy::expect_used))]

use core::cell::UnsafeCell;
#[cfg(feature = "test-support")]
use core::ffi::c_void;
use core::ptr;
use core::slice;
use core::sync::atomic::{fence, AtomicBool, AtomicU64, Ordering};

use rt_core::asrc::AdaptiveAsrc;
use rt_core::binding::RouteBinding;
use rt_core::clock::ClockBridge;
use rt_core::clock_trait::MonotonicClock;
use rt_core::core_audio_types::AudioBufferList;
use rt_core::fanout::{CaptureFanout, CaptureInputQueue};
use rt_core::gate::CallbackGate;
use rt_core::limit::BusLimiter;
use rt_core::mix;
use rt_core::ring::RingBuffer;
use rt_core::session::{DeviceRenderHost, DeviceRenderSession};

/// 立体声通道数。
const CHANNELS: usize = 2;

// ---------------------------------------------------------------------------
// 不透明类型（与 C 头文件一一对应）
// ---------------------------------------------------------------------------

/// `struct ypq_ring_buffer`
#[repr(C)]
pub struct ypq_ring_buffer {
    _private: [u8; 0],
}
/// `struct ypq_callback_gate`
#[repr(C)]
pub struct ypq_callback_gate {
    _private: [u8; 0],
}
/// `struct ypq_bus_limiter`
#[repr(C)]
pub struct ypq_bus_limiter {
    _private: [u8; 0],
}
/// `struct ypq_clock_bridge`
#[repr(C)]
pub struct ypq_clock_bridge {
    _private: [u8; 0],
}
/// `struct ypq_route_binding`
#[repr(C)]
pub struct ypq_route_binding {
    _private: [u8; 0],
}
/// `struct ypq_adaptive_asrc`
#[repr(C)]
pub struct ypq_adaptive_asrc {
    _private: [u8; 0],
}
/// `struct ypq_capture_fanout`
#[repr(C)]
pub struct ypq_capture_fanout {
    _private: [u8; 0],
}
/// `struct ypq_capture_input_queue`
#[repr(C)]
pub struct ypq_capture_input_queue {
    _private: [u8; 0],
}
/// `struct ypq_device_render_session`
#[repr(C)]
pub struct ypq_device_render_session {
    _private: [u8; 0],
}
/// `struct ypq_device_render_host`
#[repr(C)]
pub struct ypq_device_render_host {
    _private: [u8; 0],
}

/// 快照访客回调（`ypq_capture_fanout_snapshot_visitor`）。
#[cfg(feature = "test-support")]
pub type ypq_capture_fanout_snapshot_visitor = Option<
    unsafe extern "C" fn(
        context: *mut c_void,
        bindings: *const *mut ypq_route_binding,
        binding_count: u32,
        generation: u64,
    ),
>;

// ---------------------------------------------------------------------------
// 内部辅助
// ---------------------------------------------------------------------------

#[inline]
fn opaque<T>(value: T) -> *mut T {
    rt_core::util::try_box(value)
        .map(Box::into_raw)
        .unwrap_or(ptr::null_mut())
}

/// A nonblocking exclusive cell for standalone stateful C handles. Every
/// operation, including diagnostic reads, takes the same lease so a shared
/// FFI reference can never overlap an interior mutable reference.
struct ExclusiveCell<T> {
    busy: AtomicBool,
    value: UnsafeCell<T>,
}

unsafe impl<T: Send> Sync for ExclusiveCell<T> {}

impl<T> ExclusiveCell<T> {
    fn new(value: T) -> Self {
        Self {
            busy: AtomicBool::new(false),
            value: UnsafeCell::new(value),
        }
    }

    fn with_mut<R>(&self, operation: impl FnOnce(&mut T) -> R) -> Option<R> {
        self.with_exclusive(|value| operation(value))
    }

    fn with_exclusive<R>(&self, operation: impl FnOnce(&mut T) -> R) -> Option<R> {
        if self
            .busy
            .compare_exchange(false, true, Ordering::Acquire, Ordering::Relaxed)
            .is_err()
        {
            return None;
        }
        struct Release<'a>(&'a AtomicBool);
        impl Drop for Release<'_> {
            fn drop(&mut self) {
                self.0.store(false, Ordering::Release);
            }
        }
        let _release = Release(&self.busy);
        // SAFETY: the successful CAS gives this call exclusive access until
        // `_release` drops. All reads and writes use this same gate.
        Some(operation(unsafe { &mut *self.value.get() }))
    }
}

/// Standalone wrapper for `ypq_device_render_session` handles so concurrent
/// control-plane calls (e.g., `set_delay_frames`, atomic stats getters,
/// `acknowledge_snapshot_removal`) never form overlapping `&` / `&mut`
/// references with `render` / `configure_delay` / `prime_delay`.
struct RenderSessionHandle {
    gate: CallbackGate,
    readers: AtomicU64,
    session: *mut DeviceRenderSession,
}

// SAFETY: `session` is exclusively owned by this handle until ownership is
// transferred into `DeviceRenderHost` (setting `session` to null) or dropped.
// Mutable access requires holding `gate`; shared atomic access requires `readers`.
unsafe impl Send for RenderSessionHandle {}
unsafe impl Sync for RenderSessionHandle {}

impl RenderSessionHandle {
    fn new(session: *mut DeviceRenderSession) -> Self {
        Self {
            gate: CallbackGate::new(),
            readers: AtomicU64::new(0),
            session,
        }
    }

    fn enter_reader(&self) -> bool {
        if !self.gate.is_open() {
            return false;
        }
        self.readers.fetch_add(1, Ordering::SeqCst);
        if !self.gate.is_open() {
            self.readers.fetch_sub(1, Ordering::Release);
            return false;
        }
        true
    }

    fn leave_reader(&self) {
        self.readers.fetch_sub(1, Ordering::Release);
    }

    fn with_shared<R>(&self, read: impl FnOnce(&DeviceRenderSession) -> R, fallback: R) -> R {
        if !self.enter_reader() {
            return fallback;
        }
        let result = if self.session.is_null() {
            fallback
        } else {
            // SAFETY: `enter_reader` prevents `take_session` / drop, and only
            // atomic / lock-free operations are invoked through `&DeviceRenderSession`.
            read(unsafe { &*self.session })
        };
        self.leave_reader();
        result
    }

    fn with_mut<R>(&self, write: impl FnOnce(&mut DeviceRenderSession) -> R, fallback: R) -> R {
        if !self.gate.try_enter() {
            return fallback;
        }
        let result = if self.session.is_null() {
            fallback
        } else {
            // SAFETY: `gate.try_enter()` enforces single-flight mutable access.
            write(unsafe { &mut *self.session })
        };
        self.gate.leave(0);
        result
    }

    fn with_mut_exclusive<R>(
        &self,
        write: impl FnOnce(&mut DeviceRenderSession) -> R,
        fallback: R,
    ) -> R {
        if !self.gate.begin_replacing() {
            return fallback;
        }
        fence(Ordering::SeqCst);
        let started = std::time::Instant::now();
        let timeout = std::time::Duration::from_millis(50);
        while !self.gate.is_replacing_quiescent() || self.readers.load(Ordering::Acquire) != 0 {
            if started.elapsed() >= timeout {
                let _ = self.gate.reopen();
                return fallback;
            }
            std::thread::yield_now();
        }
        let result = if self.session.is_null() {
            fallback
        } else {
            // SAFETY: `Replacing` + zero callbacks/readers grant exclusive access.
            write(unsafe { &mut *self.session })
        };
        let _ = self.gate.reopen();
        result
    }

    fn close_and_take(&self) -> *mut DeviceRenderSession {
        let _ = self.gate.close_and_wait();
        fence(Ordering::SeqCst);
        while self.readers.load(Ordering::Acquire) != 0 {
            std::thread::yield_now();
        }
        self.session
    }
}

impl Drop for RenderSessionHandle {
    fn drop(&mut self) {
        let session = self.session;
        self.session = ptr::null_mut();
        if !session.is_null() {
            // SAFETY: exclusive `&mut self` owns `session`.
            drop(unsafe { Box::from_raw(session) });
        }
    }
}

/// 从 `*const` 建立不可变引用；空或未对齐指针返回 `None`。
#[inline]
unsafe fn as_ref<'a, O, T>(pointer: *const O) -> Option<&'a T> {
    let cast = pointer.cast::<T>();
    if cast.is_null() || !cast.is_aligned() {
        None
    } else {
        // SAFETY: 调用方保证指针来自对应的 `*_create`，且已检查非空和对齐。
        Some(unsafe { &*cast })
    }
}

/// 校验切片元素数与字节数不超过 `isize::MAX`。
#[inline]
fn valid_slice_len<T>(count: usize) -> bool {
    count
        .checked_mul(core::mem::size_of::<T>())
        .is_some_and(|bytes| bytes <= isize::MAX as usize)
}

/// 构造交错立体声只读切片；空或未对齐指针返回 `None`（等价 C++ 的 nullptr 检查）。
#[inline]
unsafe fn stereo_slice<'a>(pointer: *const f32, frame_count: u32) -> Option<&'a [f32]> {
    if frame_count == 0 {
        return Some(&[]);
    }
    if pointer.is_null() || !pointer.is_aligned() {
        return None;
    }
    let len = (frame_count as usize).checked_mul(CHANNELS)?;
    if !valid_slice_len::<f32>(len) {
        return None;
    }
    // SAFETY: 调用方按 ABI 契约保证 buffer 覆盖 frame_count 帧，且已校验非空与对齐。
    Some(unsafe { slice::from_raw_parts(pointer, len) })
}

/// 构造交错立体声可写切片。
#[inline]
unsafe fn stereo_slice_mut<'a>(pointer: *mut f32, frame_count: u32) -> Option<&'a mut [f32]> {
    if frame_count == 0 {
        return Some(&mut []);
    }
    if pointer.is_null() || !pointer.is_aligned() {
        return None;
    }
    let len = (frame_count as usize).checked_mul(CHANNELS)?;
    if !valid_slice_len::<f32>(len) {
        return None;
    }
    // SAFETY: 同上。
    Some(unsafe { slice::from_raw_parts_mut(pointer, len) })
}

// ===========================================================================
// RealtimeRingBuffer.h —— 7 个函数
// ===========================================================================

/// `ypq_ring_buffer_create`
#[no_mangle]
pub extern "C" fn ypq_ring_buffer_create(capacity_frames: u32) -> *mut ypq_ring_buffer {
    match RingBuffer::new(capacity_frames) {
        Some(buffer) => opaque(buffer).cast::<ypq_ring_buffer>(),
        None => ptr::null_mut(),
    }
}

/// `ypq_ring_buffer_destroy`
#[no_mangle]
pub unsafe extern "C" fn ypq_ring_buffer_destroy(buffer: *mut ypq_ring_buffer) {
    if buffer.is_null() {
        return;
    }
    // SAFETY: 指针来自 `ypq_ring_buffer_create`。
    drop(unsafe { Box::from_raw(buffer.cast::<RingBuffer>()) });
}

/// `ypq_ring_buffer_write`
#[no_mangle]
pub unsafe extern "C" fn ypq_ring_buffer_write(
    buffer: *mut ypq_ring_buffer,
    interleaved_stereo_frames: *const f32,
    frame_count: u32,
) -> u32 {
    let Some(ring) = (unsafe { as_ref::<ypq_ring_buffer, RingBuffer>(buffer) }) else {
        return 0;
    };
    if interleaved_stereo_frames.is_null() || frame_count == 0 {
        return 0;
    }
    let Some(source) = (unsafe { stereo_slice(interleaved_stereo_frames, frame_count) }) else {
        return 0;
    };
    // SAFETY: ABI caller upholds SPSC single-producer contract on `buffer`.
    unsafe { ring.write(source, frame_count) }
}

/// `ypq_ring_buffer_read`
#[no_mangle]
pub unsafe extern "C" fn ypq_ring_buffer_read(
    buffer: *mut ypq_ring_buffer,
    interleaved_stereo_frames: *mut f32,
    frame_count: u32,
) -> u32 {
    let Some(ring) = (unsafe { as_ref::<ypq_ring_buffer, RingBuffer>(buffer) }) else {
        return 0;
    };
    if interleaved_stereo_frames.is_null() || frame_count == 0 {
        return 0;
    }
    let Some(destination) = (unsafe { stereo_slice_mut(interleaved_stereo_frames, frame_count) })
    else {
        return 0;
    };
    // SAFETY: ABI caller upholds SPSC single-consumer contract on `buffer`.
    unsafe { ring.read(destination, frame_count) }
}

/// `ypq_ring_buffer_available_to_read`
#[no_mangle]
pub unsafe extern "C" fn ypq_ring_buffer_available_to_read(buffer: *const ypq_ring_buffer) -> u32 {
    match unsafe { as_ref::<ypq_ring_buffer, RingBuffer>(buffer) } {
        Some(ring) => ring.available_to_read(),
        None => 0,
    }
}

/// `ypq_ring_buffer_available_to_write`
#[no_mangle]
pub unsafe extern "C" fn ypq_ring_buffer_available_to_write(buffer: *const ypq_ring_buffer) -> u32 {
    match unsafe { as_ref::<ypq_ring_buffer, RingBuffer>(buffer) } {
        Some(ring) => ring.available_to_write(),
        None => 0,
    }
}

/// `ypq_ring_buffer_discard_all`
#[no_mangle]
pub unsafe extern "C" fn ypq_ring_buffer_discard_all(buffer: *mut ypq_ring_buffer) -> u32 {
    match unsafe { as_ref::<ypq_ring_buffer, RingBuffer>(buffer) } {
        // SAFETY: ABI caller guarantees quiescence on both SPSC ends before `discard_all`.
        Some(ring) => unsafe { ring.discard_all() },
        None => 0,
    }
}

// ===========================================================================
// RealtimeCallbackGate.h —— 10 个函数
// ===========================================================================

/// `ypq_callback_gate_create`
#[no_mangle]
pub extern "C" fn ypq_callback_gate_create() -> *mut ypq_callback_gate {
    opaque(CallbackGate::new()).cast::<ypq_callback_gate>()
}

/// `ypq_callback_gate_destroy`
#[no_mangle]
pub unsafe extern "C" fn ypq_callback_gate_destroy(gate: *mut ypq_callback_gate) {
    if gate.is_null() {
        return;
    }
    // SAFETY: 指针来自 `ypq_callback_gate_create`。
    drop(unsafe { Box::from_raw(gate.cast::<CallbackGate>()) });
}

/// `ypq_callback_gate_try_enter`
#[no_mangle]
pub unsafe extern "C" fn ypq_callback_gate_try_enter(gate: *mut ypq_callback_gate) -> bool {
    match unsafe { as_ref::<ypq_callback_gate, CallbackGate>(gate) } {
        Some(gate) => gate.try_enter(),
        None => false,
    }
}

/// `ypq_callback_gate_leave`
#[no_mangle]
pub unsafe extern "C" fn ypq_callback_gate_leave(
    gate: *mut ypq_callback_gate,
    generation_ack: u64,
) {
    if let Some(gate) = unsafe { as_ref::<ypq_callback_gate, CallbackGate>(gate) } {
        gate.leave(generation_ack);
    }
}

/// `ypq_callback_gate_begin_closing`
#[no_mangle]
pub unsafe extern "C" fn ypq_callback_gate_begin_closing(gate: *mut ypq_callback_gate) -> bool {
    match unsafe { as_ref::<ypq_callback_gate, CallbackGate>(gate) } {
        Some(gate) => gate.begin_closing(),
        None => false,
    }
}

/// `ypq_callback_gate_is_quiescent`
#[no_mangle]
pub unsafe extern "C" fn ypq_callback_gate_is_quiescent(gate: *const ypq_callback_gate) -> bool {
    match unsafe { as_ref::<ypq_callback_gate, CallbackGate>(gate) } {
        Some(gate) => gate.is_quiescent(),
        None => false,
    }
}

/// `ypq_callback_gate_finish_closing`
#[no_mangle]
pub unsafe extern "C" fn ypq_callback_gate_finish_closing(gate: *mut ypq_callback_gate) -> bool {
    match unsafe { as_ref::<ypq_callback_gate, CallbackGate>(gate) } {
        Some(gate) => gate.finish_closing(),
        None => false,
    }
}

/// `ypq_callback_gate_close_and_wait`
#[no_mangle]
pub unsafe extern "C" fn ypq_callback_gate_close_and_wait(gate: *mut ypq_callback_gate) -> bool {
    match unsafe { as_ref::<ypq_callback_gate, CallbackGate>(gate) } {
        Some(gate) => gate.close_and_wait_timeout(std::time::Duration::from_secs(1)),
        None => false,
    }
}

/// `ypq_callback_gate_has_idle_acknowledgement`
#[no_mangle]
pub unsafe extern "C" fn ypq_callback_gate_has_idle_acknowledgement(
    gate: *const ypq_callback_gate,
    generation: u64,
) -> bool {
    match unsafe { as_ref::<ypq_callback_gate, CallbackGate>(gate) } {
        Some(gate) => gate.has_idle_acknowledgement(generation),
        None => false,
    }
}

/// `ypq_callback_gate_last_ack_generation`
#[no_mangle]
pub unsafe extern "C" fn ypq_callback_gate_last_ack_generation(
    gate: *const ypq_callback_gate,
) -> u64 {
    match unsafe { as_ref::<ypq_callback_gate, CallbackGate>(gate) } {
        Some(gate) => gate.last_ack_generation(),
        None => 0,
    }
}

// ===========================================================================
// RealtimeMixer.h —— 1 个函数
// ===========================================================================

/// `ypq_realtime_mixer_mix`
#[no_mangle]
pub unsafe extern "C" fn ypq_realtime_mixer_mix(
    sources: *const *const f32,
    gains: *const f32,
    source_count: u32,
    output_interleaved_stereo: *mut f32,
    frame_count: u32,
) {
    if output_interleaved_stereo.is_null() || frame_count == 0 {
        return;
    }
    let Some(output) = (unsafe { stereo_slice_mut(output_interleaved_stereo, frame_count) }) else {
        return;
    };
    if source_count == 0 {
        output.fill(0.0);
        return;
    }
    let count = source_count as usize;
    let source_slice: &[*const f32] = if sources.is_null() {
        &[]
    } else if !sources.is_aligned() || !valid_slice_len::<*const f32>(count) {
        output.fill(0.0);
        return;
    } else {
        // SAFETY: 调用方按 ABI 保证 sources 对齐且有 source_count 项。
        unsafe { slice::from_raw_parts(sources, count) }
    };
    let gain_slice: &[f32] = if gains.is_null() {
        &[]
    } else if !gains.is_aligned() || !valid_slice_len::<f32>(count) {
        output.fill(0.0);
        return;
    } else {
        // SAFETY: 同上。
        unsafe { slice::from_raw_parts(gains, count) }
    };
    // SAFETY: all source pointers and their sample lengths are supplied by the
    // ABI caller under the documented FFI buffer-length contract.
    unsafe { mix::mix(source_slice, gain_slice, source_count, output, frame_count) };
}

// ===========================================================================
// RealtimeBusLimiter.h —— 3 个函数
// ===========================================================================

/// `ypq_bus_limiter_create`
#[no_mangle]
pub extern "C" fn ypq_bus_limiter_create(
    sample_rate: f32,
    threshold: f32,
    max_reduction_db: f32,
) -> *mut ypq_bus_limiter {
    match BusLimiter::new(sample_rate, threshold, max_reduction_db) {
        Some(limiter) => opaque(ExclusiveCell::new(limiter)).cast::<ypq_bus_limiter>(),
        None => ptr::null_mut(),
    }
}

/// `ypq_bus_limiter_destroy`
#[no_mangle]
pub unsafe extern "C" fn ypq_bus_limiter_destroy(limiter: *mut ypq_bus_limiter) {
    if limiter.is_null() {
        return;
    }
    // SAFETY: 指针来自 `ypq_bus_limiter_create`。
    drop(unsafe { Box::from_raw(limiter.cast::<ExclusiveCell<BusLimiter>>()) });
}

/// `ypq_bus_limiter_process`
#[no_mangle]
pub unsafe extern "C" fn ypq_bus_limiter_process(
    limiter: *mut ypq_bus_limiter,
    interleaved_stereo: *mut f32,
    frame_count: u32,
) {
    if limiter.is_null() || interleaved_stereo.is_null() || frame_count == 0 {
        return;
    }
    let Some(limiter) = (unsafe { as_ref::<ypq_bus_limiter, ExclusiveCell<BusLimiter>>(limiter) })
    else {
        return;
    };
    let Some(bus) = (unsafe { stereo_slice_mut(interleaved_stereo, frame_count) }) else {
        return;
    };
    let _ = limiter.with_mut(|limiter| limiter.process(bus, frame_count));
}

// ===========================================================================
// ClockDomainBridge.h —— 5 个函数
// ===========================================================================

/// `ypq_clock_bridge_create`
#[no_mangle]
pub extern "C" fn ypq_clock_bridge_create(
    target_nominal_rate: f64,
    target_fill_frames: u32,
    proportional_gain: f64,
    integral_gain: f64,
) -> *mut ypq_clock_bridge {
    match ClockBridge::new(
        target_nominal_rate,
        target_fill_frames,
        proportional_gain,
        integral_gain,
    ) {
        Some(bridge) => opaque(ExclusiveCell::new(bridge)).cast::<ypq_clock_bridge>(),
        None => ptr::null_mut(),
    }
}

/// `ypq_clock_bridge_destroy`
#[no_mangle]
pub unsafe extern "C" fn ypq_clock_bridge_destroy(bridge: *mut ypq_clock_bridge) {
    if bridge.is_null() {
        return;
    }
    // SAFETY: 指针来自 `ypq_clock_bridge_create`。
    drop(unsafe { Box::from_raw(bridge.cast::<ExclusiveCell<ClockBridge>>()) });
}

/// `ypq_clock_bridge_reset`
#[no_mangle]
pub unsafe extern "C" fn ypq_clock_bridge_reset(bridge: *mut ypq_clock_bridge) {
    if let Some(bridge) = unsafe { as_ref::<ypq_clock_bridge, ExclusiveCell<ClockBridge>>(bridge) }
    {
        let _ = bridge.with_mut(ClockBridge::reset);
    }
}

/// `ypq_clock_bridge_update`
#[no_mangle]
pub unsafe extern "C" fn ypq_clock_bridge_update(
    bridge: *mut ypq_clock_bridge,
    current_fill_frames: u32,
    recovering: bool,
) -> f64 {
    match unsafe { as_ref::<ypq_clock_bridge, ExclusiveCell<ClockBridge>>(bridge) } {
        Some(bridge) => bridge
            .with_mut(|bridge| bridge.update(current_fill_frames, recovering))
            .unwrap_or(0.0),
        None => 0.0,
    }
}

/// `ypq_clock_bridge_update_for_frames`
#[no_mangle]
pub unsafe extern "C" fn ypq_clock_bridge_update_for_frames(
    bridge: *mut ypq_clock_bridge,
    current_fill_frames: u32,
    recovering: bool,
    output_frames: u32,
) -> f64 {
    match unsafe { as_ref::<ypq_clock_bridge, ExclusiveCell<ClockBridge>>(bridge) } {
        Some(bridge) => bridge
            .with_mut(|bridge| {
                bridge.update_for_frames(current_fill_frames, recovering, output_frames)
            })
            .unwrap_or(0.0),
        None => 0.0,
    }
}

// ===========================================================================
// RouteBinding.h —— 23 个函数
// ===========================================================================

/// `ypq_route_binding_create`
#[no_mangle]
pub extern "C" fn ypq_route_binding_create(capacity_frames: u32) -> *mut ypq_route_binding {
    match RouteBinding::new(capacity_frames) {
        Some(binding) => opaque(binding).cast::<ypq_route_binding>(),
        None => ptr::null_mut(),
    }
}

/// `ypq_route_binding_destroy`
#[no_mangle]
pub unsafe extern "C" fn ypq_route_binding_destroy(binding: *mut ypq_route_binding) {
    if binding.is_null() {
        return;
    }
    // SAFETY: 指针来自 `ypq_route_binding_create`。
    drop(unsafe { Box::from_raw(binding.cast::<RouteBinding>()) });
}

/// `ypq_route_binding_write`
#[no_mangle]
pub unsafe extern "C" fn ypq_route_binding_write(
    binding: *mut ypq_route_binding,
    interleaved_stereo_frames: *const f32,
    frame_count: u32,
) -> u32 {
    let Some(binding) = (unsafe { as_ref::<ypq_route_binding, RouteBinding>(binding) }) else {
        return 0;
    };
    if frame_count == 0 || interleaved_stereo_frames.is_null() {
        // 空输入不是溢出；不得让 binding.write(empty, frame_count) 虚增 overrun。
        return 0;
    }
    let Some(source) = (unsafe { stereo_slice(interleaved_stereo_frames, frame_count) }) else {
        return 0;
    };
    binding.write(source, frame_count)
}

/// `ypq_route_binding_read`
#[no_mangle]
pub unsafe extern "C" fn ypq_route_binding_read(
    binding: *mut ypq_route_binding,
    interleaved_stereo_frames: *mut f32,
    frame_count: u32,
) -> u32 {
    if frame_count == 0 {
        return 0;
    }
    let Some(binding) = (unsafe { as_ref::<ypq_route_binding, RouteBinding>(binding) }) else {
        return 0;
    };
    let Some(destination) = (unsafe { stereo_slice_mut(interleaved_stereo_frames, frame_count) })
    else {
        return 0;
    };
    binding.read(destination, frame_count)
}

/// `ypq_route_binding_read_unmetered`
#[no_mangle]
pub unsafe extern "C" fn ypq_route_binding_read_unmetered(
    binding: *mut ypq_route_binding,
    interleaved_stereo_frames: *mut f32,
    frame_count: u32,
) -> u32 {
    if frame_count == 0 {
        return 0;
    }
    let Some(binding) = (unsafe { as_ref::<ypq_route_binding, RouteBinding>(binding) }) else {
        return 0;
    };
    let Some(destination) = (unsafe { stereo_slice_mut(interleaved_stereo_frames, frame_count) })
    else {
        return 0;
    };
    binding.read_unmetered(destination, frame_count)
}

/// `ypq_route_binding_record_underrun`
#[no_mangle]
pub unsafe extern "C" fn ypq_route_binding_record_underrun(
    binding: *mut ypq_route_binding,
    frame_count: u32,
) {
    if let Some(binding) = unsafe { as_ref::<ypq_route_binding, RouteBinding>(binding) } {
        binding.record_underrun(frame_count);
    }
}

/// `ypq_route_binding_overrun_frames`
#[no_mangle]
pub unsafe extern "C" fn ypq_route_binding_overrun_frames(
    binding: *const ypq_route_binding,
) -> u64 {
    match unsafe { as_ref::<ypq_route_binding, RouteBinding>(binding) } {
        Some(binding) => binding.overrun_frames(),
        None => 0,
    }
}

/// `ypq_route_binding_underrun_frames`
#[no_mangle]
pub unsafe extern "C" fn ypq_route_binding_underrun_frames(
    binding: *const ypq_route_binding,
) -> u64 {
    match unsafe { as_ref::<ypq_route_binding, RouteBinding>(binding) } {
        Some(binding) => binding.underrun_frames(),
        None => 0,
    }
}

/// `ypq_route_binding_producer_callback_count`
#[no_mangle]
pub unsafe extern "C" fn ypq_route_binding_producer_callback_count(
    binding: *const ypq_route_binding,
) -> u64 {
    match unsafe { as_ref::<ypq_route_binding, RouteBinding>(binding) } {
        Some(binding) => binding.producer_callback_count(),
        None => 0,
    }
}

/// `ypq_route_binding_produced_frames`
#[no_mangle]
pub unsafe extern "C" fn ypq_route_binding_produced_frames(
    binding: *const ypq_route_binding,
) -> u64 {
    match unsafe { as_ref::<ypq_route_binding, RouteBinding>(binding) } {
        Some(binding) => binding.produced_frames(),
        None => 0,
    }
}

/// `ypq_route_binding_record_producer_timestamp`
#[no_mangle]
pub unsafe extern "C" fn ypq_route_binding_record_producer_timestamp(
    binding: *mut ypq_route_binding,
    sample_time: f64,
    host_time: u64,
) {
    if let Some(binding) = unsafe { as_ref::<ypq_route_binding, RouteBinding>(binding) } {
        binding.record_producer_timestamp(sample_time, host_time);
    }
}

/// `ypq_route_binding_last_producer_sample_time`
///
/// 每个 getter 都在 seqlock 内读取完整时间戳对，不会读到半写入字段。冻结的
/// 函数 ABI 将 sample/host 分成两次调用，因此诊断端先后调用两个 getter
/// 时仍可能分别落在相邻回调上；该轻微跨调用差异仅用于调试诊断，不参与控制。
#[no_mangle]
pub unsafe extern "C" fn ypq_route_binding_last_producer_sample_time(
    binding: *const ypq_route_binding,
) -> f64 {
    match unsafe { as_ref::<ypq_route_binding, RouteBinding>(binding) } {
        Some(binding) => binding.last_producer_sample_time(),
        None => 0.0,
    }
}

/// `ypq_route_binding_last_producer_host_time`
#[no_mangle]
pub unsafe extern "C" fn ypq_route_binding_last_producer_host_time(
    binding: *const ypq_route_binding,
) -> u64 {
    match unsafe { as_ref::<ypq_route_binding, RouteBinding>(binding) } {
        Some(binding) => binding.last_producer_host_time(),
        None => 0,
    }
}

/// `ypq_route_binding_available_frames`
#[no_mangle]
pub unsafe extern "C" fn ypq_route_binding_available_frames(
    binding: *const ypq_route_binding,
) -> u32 {
    match unsafe { as_ref::<ypq_route_binding, RouteBinding>(binding) } {
        Some(binding) => binding.available_frames(),
        None => 0,
    }
}

/// `ypq_route_binding_publish_controls`
#[no_mangle]
pub unsafe extern "C" fn ypq_route_binding_publish_controls(
    binding: *mut ypq_route_binding,
    gain: f32,
    muted: bool,
) {
    if let Some(binding) = unsafe { as_ref::<ypq_route_binding, RouteBinding>(binding) } {
        binding.publish_controls(gain, muted);
    }
}

/// `ypq_route_binding_published_gain`
#[no_mangle]
pub unsafe extern "C" fn ypq_route_binding_published_gain(
    binding: *const ypq_route_binding,
) -> f32 {
    match unsafe { as_ref::<ypq_route_binding, RouteBinding>(binding) } {
        Some(binding) => binding.published_gain(),
        None => 1.0,
    }
}

/// `ypq_route_binding_published_muted`
#[no_mangle]
pub unsafe extern "C" fn ypq_route_binding_published_muted(
    binding: *const ypq_route_binding,
) -> bool {
    match unsafe { as_ref::<ypq_route_binding, RouteBinding>(binding) } {
        Some(binding) => binding.published_muted(),
        None => false,
    }
}

/// `ypq_route_binding_begin_retirement`
#[no_mangle]
pub unsafe extern "C" fn ypq_route_binding_begin_retirement(
    binding: *mut ypq_route_binding,
) -> bool {
    match unsafe { as_ref::<ypq_route_binding, RouteBinding>(binding) } {
        Some(binding) => binding.begin_retirement(),
        None => false,
    }
}

/// `ypq_route_binding_mark_producer_detached`
#[no_mangle]
pub unsafe extern "C" fn ypq_route_binding_mark_producer_detached(binding: *mut ypq_route_binding) {
    if let Some(binding) = unsafe { as_ref::<ypq_route_binding, RouteBinding>(binding) } {
        binding.mark_producer_detached();
    }
}

/// `ypq_route_binding_acknowledge_snapshot_removal`
#[no_mangle]
pub unsafe extern "C" fn ypq_route_binding_acknowledge_snapshot_removal(
    binding: *mut ypq_route_binding,
    snapshot_generation: u64,
) {
    if let Some(binding) = unsafe { as_ref::<ypq_route_binding, RouteBinding>(binding) } {
        binding.acknowledge_snapshot_removal(snapshot_generation);
    }
}

/// `ypq_route_binding_discard_sealed_tail`
#[no_mangle]
pub unsafe extern "C" fn ypq_route_binding_discard_sealed_tail(
    binding: *mut ypq_route_binding,
) -> bool {
    match unsafe { as_ref::<ypq_route_binding, RouteBinding>(binding) } {
        Some(binding) => binding.discard_sealed_tail(),
        None => false,
    }
}

/// `ypq_route_binding_ready_to_reclaim`
#[no_mangle]
pub unsafe extern "C" fn ypq_route_binding_ready_to_reclaim(
    binding: *const ypq_route_binding,
    required_snapshot_generation: u64,
) -> bool {
    match unsafe { as_ref::<ypq_route_binding, RouteBinding>(binding) } {
        Some(binding) => binding.ready_to_reclaim(required_snapshot_generation),
        None => false,
    }
}

/// `ypq_route_binding_finish_retirement`
#[no_mangle]
pub unsafe extern "C" fn ypq_route_binding_finish_retirement(
    binding: *mut ypq_route_binding,
) -> bool {
    match unsafe { as_ref::<ypq_route_binding, RouteBinding>(binding) } {
        Some(binding) => binding.finish_retirement(),
        None => false,
    }
}

// ===========================================================================
// AdaptiveASRC.h —— 5 个函数
// ===========================================================================

/// `ypq_adaptive_asrc_create`
#[no_mangle]
pub extern "C" fn ypq_adaptive_asrc_create(max_input_frames: u32) -> *mut ypq_adaptive_asrc {
    match AdaptiveAsrc::new(max_input_frames) {
        Some(asrc) => opaque(ExclusiveCell::new(asrc)).cast::<ypq_adaptive_asrc>(),
        None => ptr::null_mut(),
    }
}

/// `ypq_adaptive_asrc_destroy`
#[no_mangle]
pub unsafe extern "C" fn ypq_adaptive_asrc_destroy(bridge: *mut ypq_adaptive_asrc) {
    if bridge.is_null() {
        return;
    }
    // SAFETY: 指针来自 `ypq_adaptive_asrc_create`。
    drop(unsafe { Box::from_raw(bridge.cast::<ExclusiveCell<AdaptiveAsrc>>()) });
}

/// `ypq_adaptive_asrc_reset`
#[no_mangle]
pub unsafe extern "C" fn ypq_adaptive_asrc_reset(bridge: *mut ypq_adaptive_asrc) {
    if let Some(asrc) = unsafe { as_ref::<ypq_adaptive_asrc, ExclusiveCell<AdaptiveAsrc>>(bridge) }
    {
        let _ = asrc.with_mut(AdaptiveAsrc::reset);
    }
}

/// `ypq_adaptive_asrc_pending_frames`
#[no_mangle]
pub unsafe extern "C" fn ypq_adaptive_asrc_pending_frames(bridge: *const ypq_adaptive_asrc) -> u32 {
    match unsafe { as_ref::<ypq_adaptive_asrc, ExclusiveCell<AdaptiveAsrc>>(bridge) } {
        Some(asrc) => asrc
            .with_exclusive(|asrc| asrc.pending_frames())
            .unwrap_or(0),
        None => 0,
    }
}

/// `ypq_adaptive_asrc_process`
#[no_mangle]
pub unsafe extern "C" fn ypq_adaptive_asrc_process(
    bridge: *mut ypq_adaptive_asrc,
    binding: *mut ypq_route_binding,
    interleaved_stereo_output: *mut f32,
    output_frames: u32,
    ratio: f64,
) -> u32 {
    if interleaved_stereo_output.is_null() || output_frames == 0 {
        return 0;
    }
    let Some(asrc) = (unsafe { as_ref::<ypq_adaptive_asrc, ExclusiveCell<AdaptiveAsrc>>(bridge) })
    else {
        // 与 C++ 对齐：先清零输出再返回 0。
        if let Some(output) = unsafe { stereo_slice_mut(interleaved_stereo_output, output_frames) }
        {
            for sample in output.iter_mut() {
                *sample = 0.0;
            }
        }
        return 0;
    };
    let Some(output) = (unsafe { stereo_slice_mut(interleaved_stereo_output, output_frames) })
    else {
        return 0;
    };
    let Some(binding) = (unsafe { as_ref::<ypq_route_binding, RouteBinding>(binding) }) else {
        for sample in output.iter_mut() {
            *sample = 0.0;
        }
        return 0;
    };
    asrc.with_mut(|asrc| asrc.process(binding, output, output_frames, ratio))
        .unwrap_or_else(|| {
            output.fill(0.0);
            0
        })
}

// ===========================================================================
// CaptureFanout.h —— 14 个函数
// ===========================================================================

/// `ypq_capture_fanout_create`
#[no_mangle]
pub extern "C" fn ypq_capture_fanout_create() -> *mut ypq_capture_fanout {
    match CaptureFanout::new() {
        Some(fanout) => opaque(fanout).cast::<ypq_capture_fanout>(),
        None => ptr::null_mut(),
    }
}

/// `ypq_capture_fanout_destroy`
#[no_mangle]
pub unsafe extern "C" fn ypq_capture_fanout_destroy(fanout: *mut ypq_capture_fanout) {
    if fanout.is_null() {
        return;
    }
    // SAFETY: 指针来自 `ypq_capture_fanout_create`。
    let mut boxed = unsafe { Box::from_raw(fanout.cast::<CaptureFanout>()) };
    boxed.destroy();
    drop(boxed);
}

/// `ypq_capture_fanout_publish`
#[no_mangle]
pub unsafe extern "C" fn ypq_capture_fanout_publish(
    fanout: *mut ypq_capture_fanout,
    bindings: *const *mut ypq_route_binding,
    binding_count: u32,
    generation: u64,
) -> bool {
    let Some(fanout) = (unsafe { as_ref::<ypq_capture_fanout, CaptureFanout>(fanout) }) else {
        return false;
    };
    if binding_count != 0 && bindings.is_null() {
        return false;
    }
    let slice: &[*mut RouteBinding] = if binding_count == 0 {
        &[]
    } else if !bindings.is_aligned()
        || !valid_slice_len::<*mut RouteBinding>(binding_count as usize)
    {
        return false;
    } else {
        // SAFETY: 调用方按 ABI 保证数组对齐且长度有效。
        unsafe {
            slice::from_raw_parts(bindings.cast::<*mut RouteBinding>(), binding_count as usize)
        }
    };
    unsafe { fanout.publish(slice, generation) }
}

/// `ypq_capture_fanout_write`
#[no_mangle]
pub unsafe extern "C" fn ypq_capture_fanout_write(
    fanout: *mut ypq_capture_fanout,
    interleaved_stereo_frames: *const f32,
    frame_count: u32,
) -> u32 {
    let Some(fanout) = (unsafe { as_ref::<ypq_capture_fanout, CaptureFanout>(fanout) }) else {
        return 0;
    };
    if interleaved_stereo_frames.is_null() || frame_count == 0 {
        return 0;
    }
    let Some(source) = (unsafe { stereo_slice(interleaved_stereo_frames, frame_count) }) else {
        return 0;
    };
    unsafe { fanout.write(source, frame_count) }
}

/// `ypq_capture_fanout_record_producer_timestamp`
#[no_mangle]
pub unsafe extern "C" fn ypq_capture_fanout_record_producer_timestamp(
    fanout: *mut ypq_capture_fanout,
    sample_time: f64,
    host_time: u64,
) {
    if let Some(fanout) = unsafe { as_ref::<ypq_capture_fanout, CaptureFanout>(fanout) } {
        unsafe { fanout.record_producer_timestamp(sample_time, host_time) };
    }
}

/// `ypq_capture_fanout_acknowledge`
#[no_mangle]
pub unsafe extern "C" fn ypq_capture_fanout_acknowledge(
    fanout: *mut ypq_capture_fanout,
    generation: u64,
) -> bool {
    match unsafe { as_ref::<ypq_capture_fanout, CaptureFanout>(fanout) } {
        Some(fanout) => fanout.acknowledge(generation),
        None => false,
    }
}

/// `ypq_capture_fanout_begin_shutdown`
#[no_mangle]
pub unsafe extern "C" fn ypq_capture_fanout_begin_shutdown(
    fanout: *mut ypq_capture_fanout,
) -> bool {
    match unsafe { as_ref::<ypq_capture_fanout, CaptureFanout>(fanout) } {
        Some(fanout) => fanout.begin_shutdown(),
        None => false,
    }
}

/// `ypq_capture_fanout_mark_producer_detached`
#[no_mangle]
pub unsafe extern "C" fn ypq_capture_fanout_mark_producer_detached(
    fanout: *mut ypq_capture_fanout,
) {
    if let Some(fanout) = unsafe { as_ref::<ypq_capture_fanout, CaptureFanout>(fanout) } {
        fanout.mark_producer_detached();
    }
}

/// `ypq_capture_fanout_visit_current_snapshot_for_testing`
#[cfg(feature = "test-support")]
#[no_mangle]
pub unsafe extern "C" fn ypq_capture_fanout_visit_current_snapshot_for_testing(
    fanout: *mut ypq_capture_fanout,
    visitor: ypq_capture_fanout_snapshot_visitor,
    context: *mut c_void,
) -> bool {
    let Some(fanout) = (unsafe { as_ref::<ypq_capture_fanout, CaptureFanout>(fanout) }) else {
        return false;
    };
    let Some(callback) = visitor else {
        return false;
    };
    fanout.visit_current_snapshot_for_testing(|bindings, generation| {
        let Ok(count) = u32::try_from(bindings.len()) else {
            return;
        };
        let cast = bindings.as_ptr().cast::<*mut ypq_route_binding>();
        // SAFETY: 访客在 gate 租约内同步执行，指针只在调用期间有效（C++ 语义）。
        unsafe {
            callback(context, cast, count, generation);
        }
    })
}

/// `ypq_capture_input_queue_create`
#[no_mangle]
pub extern "C" fn ypq_capture_input_queue_create(
    maximum_frames_per_block: u32,
    bytes_per_frame: u32,
    maximum_buffer_count: u32,
    capacity_blocks: u32,
) -> *mut ypq_capture_input_queue {
    match CaptureInputQueue::new(
        maximum_frames_per_block,
        bytes_per_frame,
        maximum_buffer_count,
        capacity_blocks,
    ) {
        Some(queue) => opaque(queue).cast::<ypq_capture_input_queue>(),
        None => ptr::null_mut(),
    }
}

/// `ypq_capture_input_queue_destroy`
#[no_mangle]
pub unsafe extern "C" fn ypq_capture_input_queue_destroy(queue: *mut ypq_capture_input_queue) {
    if queue.is_null() {
        return;
    }
    // SAFETY: 指针来自 `ypq_capture_input_queue_create`。
    drop(unsafe { Box::from_raw(queue.cast::<CaptureInputQueue>()) });
}

/// `ypq_capture_input_queue_enqueue`
#[no_mangle]
pub unsafe extern "C" fn ypq_capture_input_queue_enqueue(
    queue: *mut ypq_capture_input_queue,
    input: *const AudioBufferList,
) -> bool {
    match unsafe { as_ref::<ypq_capture_input_queue, CaptureInputQueue>(queue) } {
        Some(queue) => unsafe { queue.enqueue(input) },
        None => false,
    }
}

/// `ypq_capture_input_queue_begin_read`
#[no_mangle]
pub unsafe extern "C" fn ypq_capture_input_queue_begin_read(
    queue: *mut ypq_capture_input_queue,
    frame_count: *mut u32,
) -> *const AudioBufferList {
    let Some(queue) = (unsafe { as_ref::<ypq_capture_input_queue, CaptureInputQueue>(queue) })
    else {
        return ptr::null();
    };
    let mut frames = 0_u32;
    let list = unsafe { queue.begin_read(&mut frames) };
    if !list.is_null() && !frame_count.is_null() && frame_count.is_aligned() {
        // SAFETY: 调用方按 ABI 保证可写且已检查对齐；空队列与 C++ 一致不写 frame_count。
        unsafe { *frame_count = frames };
    }
    list
}

/// `ypq_capture_input_queue_end_read`
#[no_mangle]
pub unsafe extern "C" fn ypq_capture_input_queue_end_read(queue: *mut ypq_capture_input_queue) {
    if let Some(queue) = unsafe { as_ref::<ypq_capture_input_queue, CaptureInputQueue>(queue) } {
        unsafe { queue.end_read() };
    }
}

/// `ypq_capture_input_queue_dropped_blocks`
#[no_mangle]
pub unsafe extern "C" fn ypq_capture_input_queue_dropped_blocks(
    queue: *const ypq_capture_input_queue,
) -> u64 {
    match unsafe { as_ref::<ypq_capture_input_queue, CaptureInputQueue>(queue) } {
        Some(queue) => queue.dropped_blocks(),
        None => 0,
    }
}

// ===========================================================================
// DeviceRenderSession.h —— 39 个函数
// ===========================================================================

/// macOS 单调时钟注入（§5.5）。
pub struct MachClock;

impl MonotonicClock for MachClock {
    #[inline]
    fn now_ticks(&self) -> u64 {
        // SAFETY: mach_absolute_time 无参数、无副作用。
        unsafe { mach_absolute_time() }
    }
}

extern "C" {
    fn mach_absolute_time() -> u64;
}

/// 从 `*const *mut ypq_route_binding` 构造 binding 指针切片。
unsafe fn binding_pointers<'a>(
    bindings: *const *mut ypq_route_binding,
    binding_count: u32,
) -> Option<&'a [*mut RouteBinding]> {
    if binding_count == 0 || bindings.is_null() || !bindings.is_aligned() {
        return None;
    }
    let count = binding_count as usize;
    if !valid_slice_len::<*mut RouteBinding>(count) {
        return None;
    }
    // SAFETY: 调用方按 ABI 保证数组对齐且长度有效。
    Some(unsafe { slice::from_raw_parts(bindings.cast::<*mut RouteBinding>(), count) })
}

fn wrap_session_handle(session: DeviceRenderSession) -> *mut ypq_device_render_session {
    let Some(session_box) = rt_core::util::try_box(session) else {
        return ptr::null_mut();
    };
    let session_ptr = Box::into_raw(session_box);
    match rt_core::util::try_box(RenderSessionHandle::new(session_ptr)) {
        Some(handle) => Box::into_raw(handle).cast::<ypq_device_render_session>(),
        None => {
            // SAFETY: `session_ptr` was just allocated here and has not escaped.
            drop(unsafe { Box::from_raw(session_ptr) });
            ptr::null_mut()
        }
    }
}

/// `ypq_device_render_session_create`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_session_create(
    bindings: *const *mut ypq_route_binding,
    binding_count: u32,
    binding_capacity_frames: u32,
    max_callback_frames: u32,
    target_nominal_rate: f64,
    target_fill_frames: u32,
    pre_roll_frames: u32,
) -> *mut ypq_device_render_session {
    // C++ 对 bindings == nullptr 直接返回 nullptr（binding_count 为 0 时也一样）。
    let Some(pointers) = (unsafe { binding_pointers(bindings, binding_count) }) else {
        return ptr::null_mut();
    };
    let Some(clock) = rt_core::util::try_box(MachClock) else {
        return ptr::null_mut();
    };
    match unsafe {
        DeviceRenderSession::create(
            pointers,
            binding_capacity_frames,
            max_callback_frames,
            target_nominal_rate,
            target_fill_frames,
            pre_roll_frames,
            clock,
        )
    } {
        Some(session) => wrap_session_handle(session),
        None => ptr::null_mut(),
    }
}

/// `ypq_device_render_session_create_with_watermarks`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_session_create_with_watermarks(
    bindings: *const *mut ypq_route_binding,
    binding_count: u32,
    binding_capacity_frames: u32,
    max_callback_frames: u32,
    target_nominal_rate: f64,
    target_fill_frames: u32,
    pre_roll_frames: u32,
    low_frames: u32,
    high_frames: u32,
) -> *mut ypq_device_render_session {
    let Some(pointers) = (unsafe { binding_pointers(bindings, binding_count) }) else {
        return ptr::null_mut();
    };
    let Some(clock) = rt_core::util::try_box(MachClock) else {
        return ptr::null_mut();
    };
    match unsafe {
        DeviceRenderSession::create_with_watermarks(
            pointers,
            binding_capacity_frames,
            max_callback_frames,
            target_nominal_rate,
            target_fill_frames,
            pre_roll_frames,
            low_frames,
            high_frames,
            clock,
        )
    } {
        Some(session) => wrap_session_handle(session),
        None => ptr::null_mut(),
    }
}

/// `ypq_device_render_session_destroy`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_session_destroy(
    session: *mut ypq_device_render_session,
) {
    if session.is_null() {
        return;
    }
    let handle_ptr = session.cast::<RenderSessionHandle>();
    let _ = unsafe { (&*handle_ptr).close_and_take() };
    // SAFETY: 指针来自 `ypq_device_render_session_create*`，`Drop` 会销毁 `session`。
    drop(unsafe { Box::from_raw(handle_ptr) });
}

/// `ypq_device_render_session_render`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_session_render(
    session: *mut ypq_device_render_session,
    interleaved_stereo_output: *mut f32,
    frame_count: u32,
) {
    // C++ 顺序：先看 output/frame_count，再看 session/max_frames。
    if interleaved_stereo_output.is_null() || frame_count == 0 {
        return;
    }
    let Some(output) = (unsafe { stereo_slice_mut(interleaved_stereo_output, frame_count) }) else {
        return;
    };
    let Some(handle) =
        (unsafe { as_ref::<ypq_device_render_session, RenderSessionHandle>(session) })
    else {
        output.fill(0.0);
        return;
    };
    handle.with_mut(|session| session.render(output, frame_count), ());
}

/// `ypq_device_render_session_configure_delay`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_session_configure_delay(
    session: *mut ypq_device_render_session,
    maximum_delay_frames: u32,
    initial_delay_frames: u32,
    transition_frames: u32,
) -> bool {
    match unsafe { as_ref::<ypq_device_render_session, RenderSessionHandle>(session) } {
        Some(handle) => handle.with_mut_exclusive(
            |session| {
                session.configure_delay(
                    maximum_delay_frames,
                    initial_delay_frames,
                    transition_frames,
                )
            },
            false,
        ),
        None => false,
    }
}

/// `ypq_device_render_session_prime_delay`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_session_prime_delay(
    session: *mut ypq_device_render_session,
    frame_count: u32,
) -> bool {
    match unsafe { as_ref::<ypq_device_render_session, RenderSessionHandle>(session) } {
        Some(handle) => {
            handle.with_mut_exclusive(|session| session.prime_delay(frame_count), false)
        }
        None => false,
    }
}

/// `ypq_device_render_session_set_delay_frames`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_session_set_delay_frames(
    session: *mut ypq_device_render_session,
    delay_frames: u32,
) {
    if let Some(handle) =
        unsafe { as_ref::<ypq_device_render_session, RenderSessionHandle>(session) }
    {
        handle.with_shared(|session| session.set_delay_frames(delay_frames), ());
    }
}

/// `ypq_device_render_session_current_delay_frames`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_session_current_delay_frames(
    session: *const ypq_device_render_session,
) -> u32 {
    match unsafe { as_ref::<ypq_device_render_session, RenderSessionHandle>(session) } {
        Some(handle) => handle.with_shared(DeviceRenderSession::current_delay_frames, 0),
        None => 0,
    }
}

/// `ypq_device_render_session_render_callback_count`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_session_render_callback_count(
    session: *const ypq_device_render_session,
) -> u64 {
    match unsafe { as_ref::<ypq_device_render_session, RenderSessionHandle>(session) } {
        Some(handle) => handle.with_shared(|session| session.stats().render_callback_count(), 0),
        None => 0,
    }
}

/// `ypq_device_render_session_maximum_render_ticks`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_session_maximum_render_ticks(
    session: *const ypq_device_render_session,
) -> u64 {
    match unsafe { as_ref::<ypq_device_render_session, RenderSessionHandle>(session) } {
        Some(handle) => handle.with_shared(|session| session.stats().maximum_render_ticks(), 0),
        None => 0,
    }
}

/// `ypq_device_render_session_last_render_host_ticks`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_session_last_render_host_ticks(
    session: *const ypq_device_render_session,
) -> u64 {
    match unsafe { as_ref::<ypq_device_render_session, RenderSessionHandle>(session) } {
        Some(handle) => handle.with_shared(|session| session.stats().last_render_host_ticks(), 0),
        None => 0,
    }
}

/// `ypq_device_render_session_maximum_callback_frames`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_session_maximum_callback_frames(
    session: *const ypq_device_render_session,
) -> u32 {
    match unsafe { as_ref::<ypq_device_render_session, RenderSessionHandle>(session) } {
        Some(handle) => handle.with_shared(|session| session.stats().maximum_callback_frames(), 0),
        None => 0,
    }
}

/// `ypq_device_render_session_low_watermark_event_count`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_session_low_watermark_event_count(
    session: *const ypq_device_render_session,
) -> u64 {
    match unsafe { as_ref::<ypq_device_render_session, RenderSessionHandle>(session) } {
        Some(handle) => {
            handle.with_shared(|session| session.stats().low_watermark_event_count(), 0)
        }
        None => 0,
    }
}

/// `ypq_device_render_session_recovery_event_count`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_session_recovery_event_count(
    session: *const ypq_device_render_session,
) -> u64 {
    match unsafe { as_ref::<ypq_device_render_session, RenderSessionHandle>(session) } {
        Some(handle) => handle.with_shared(|session| session.stats().recovery_event_count(), 0),
        None => 0,
    }
}

/// `ypq_device_render_session_partial_underrun_frames`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_session_partial_underrun_frames(
    session: *const ypq_device_render_session,
) -> u64 {
    match unsafe { as_ref::<ypq_device_render_session, RenderSessionHandle>(session) } {
        Some(handle) => handle.with_shared(|session| session.stats().partial_underrun_frames(), 0),
        None => 0,
    }
}

/// `ypq_device_render_session_minimum_effective_fill_frames`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_session_minimum_effective_fill_frames(
    session: *const ypq_device_render_session,
) -> u32 {
    match unsafe { as_ref::<ypq_device_render_session, RenderSessionHandle>(session) } {
        Some(handle) => {
            handle.with_shared(|session| session.stats().minimum_effective_fill_frames(), 0)
        }
        None => 0,
    }
}

/// `ypq_device_render_session_maximum_effective_fill_frames`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_session_maximum_effective_fill_frames(
    session: *const ypq_device_render_session,
) -> u32 {
    match unsafe { as_ref::<ypq_device_render_session, RenderSessionHandle>(session) } {
        Some(handle) => {
            handle.with_shared(|session| session.stats().maximum_effective_fill_frames(), 0)
        }
        None => 0,
    }
}

/// `ypq_device_render_session_acknowledge_snapshot_removal`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_session_acknowledge_snapshot_removal(
    session: *mut ypq_device_render_session,
    snapshot_generation: u64,
) {
    if let Some(handle) =
        unsafe { as_ref::<ypq_device_render_session, RenderSessionHandle>(session) }
    {
        handle.with_shared(
            |session| {
                // SAFETY: 调用方持有有效会话（快照代际协议保证 binding 存活）。
                unsafe { session.acknowledge_snapshot_removal(snapshot_generation) };
            },
            (),
        );
    }
}

/// `ypq_device_render_session_ready_to_reclaim`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_session_ready_to_reclaim(
    session: *const ypq_device_render_session,
    required_snapshot_generation: u64,
) -> bool {
    match unsafe { as_ref::<ypq_device_render_session, RenderSessionHandle>(session) } {
        Some(handle) => handle.with_shared(
            |session| {
                // SAFETY: 调用方持有有效会话（快照代际协议保证 binding 存活）。
                unsafe { session.ready_to_reclaim(required_snapshot_generation) }
            },
            false,
        ),
        None => false,
    }
}

/// `ypq_device_render_session_finish_retirement`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_session_finish_retirement(
    session: *mut ypq_device_render_session,
) -> bool {
    match unsafe { as_ref::<ypq_device_render_session, RenderSessionHandle>(session) } {
        Some(handle) => handle.with_shared(
            |session| {
                // SAFETY: 调用方持有有效会话（快照代际协议保证 binding 存活）。
                unsafe { session.finish_retirement() }
            },
            false,
        ),
        None => false,
    }
}

/// `ypq_device_render_host_create`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_host_create(
    initial: *mut ypq_device_render_session,
) -> *mut ypq_device_render_host {
    if initial.is_null() || !initial.is_aligned() {
        return ptr::null_mut();
    }
    let handle_ptr = initial.cast::<RenderSessionHandle>();
    let session_ptr = unsafe { (*handle_ptr).session };
    if session_ptr.is_null() {
        return ptr::null_mut();
    }
    let Some(host) = (unsafe { DeviceRenderHost::new(session_ptr) }) else {
        return ptr::null_mut();
    };
    let host_ptr = opaque(host).cast::<ypq_device_render_host>();
    if host_ptr.is_null() {
        // Leave `initial` completely intact so the caller retains ownership.
        return ptr::null_mut();
    }
    // Ownership of `session_ptr` transferred to `host`; drop the empty wrapper.
    unsafe {
        (*handle_ptr).session = ptr::null_mut();
        drop(Box::from_raw(handle_ptr));
    }
    host_ptr
}

/// `ypq_device_render_host_destroy`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_host_destroy(host: *mut ypq_device_render_host) {
    if host.is_null() {
        return;
    }
    let host = host.cast::<DeviceRenderHost>();
    let session = unsafe {
        // 共享引用只在关闭与取出会话的范围内存在；Box::from_raw 前必须结束。
        let host_ref = &*host;
        // `close_and_wait` is an unbounded quiescence barrier and currently
        // cannot fail. Always take ownership before releasing the host box.
        let _ = host_ref.close_and_wait();
        host_ref.take_session()
    };
    if !session.is_null() {
        // SAFETY: 会话所有权回到这里。
        drop(unsafe { Box::from_raw(session) });
    }
    // SAFETY: 指针来自 `ypq_device_render_host_create`，已静默且无存活借用。
    drop(unsafe { Box::from_raw(host) });
}

/// `ypq_device_render_host_render`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_host_render(
    host: *mut ypq_device_render_host,
    interleaved_stereo_output: *mut f32,
    frame_count: u32,
) {
    if frame_count == 0 {
        return;
    }
    let Some(host) = (unsafe { as_ref::<ypq_device_render_host, DeviceRenderHost>(host) }) else {
        if !interleaved_stereo_output.is_null() {
            if let Some(output) =
                unsafe { stereo_slice_mut(interleaved_stereo_output, frame_count) }
            {
                output.fill(0.0);
            }
        }
        return;
    };
    let Some(output) = (unsafe { stereo_slice_mut(interleaved_stereo_output, frame_count) }) else {
        // C++ 在这里仍会走 host_try_enter，然后由 session_render 处置 nullptr；
        // 我们直接按"空输出"短路，行为等价（不写内存）。
        host.render(&mut [], frame_count);
        return;
    };
    host.render(output, frame_count);
}

/// `ypq_device_render_host_set_delay_frames`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_host_set_delay_frames(
    host: *mut ypq_device_render_host,
    delay_frames: u32,
) {
    if let Some(host) = unsafe { as_ref::<ypq_device_render_host, DeviceRenderHost>(host) } {
        host.set_delay_frames(delay_frames);
    }
}

/// `ypq_device_render_host_set_initial_gain`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_host_set_initial_gain(
    host: *mut ypq_device_render_host,
    gain: f32,
) {
    if let Some(host) = unsafe { as_ref::<ypq_device_render_host, DeviceRenderHost>(host) } {
        host.set_initial_gain(gain);
    }
}

/// `ypq_device_render_host_replace`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_host_replace(
    host: *mut ypq_device_render_host,
    replacement: *mut ypq_device_render_session,
    timeout_microseconds: u64,
) -> bool {
    let Some(host) = (unsafe { as_ref::<ypq_device_render_host, DeviceRenderHost>(host) }) else {
        return false;
    };
    if replacement.is_null() || !replacement.is_aligned() {
        return false;
    }
    let handle_ptr = replacement.cast::<RenderSessionHandle>();
    let session_ptr = unsafe { (*handle_ptr).session };
    if session_ptr.is_null() || session_ptr == host.active_session() {
        return false;
    }
    let replaced = unsafe { host.replace(session_ptr, timeout_microseconds) };
    if replaced {
        // Ownership of `session_ptr` transferred to `host`; drop the empty wrapper.
        unsafe {
            (*handle_ptr).session = ptr::null_mut();
            drop(Box::from_raw(handle_ptr));
        }
    }
    replaced
}

/// `ypq_device_render_host_render_callback_count`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_host_render_callback_count(
    host: *const ypq_device_render_host,
) -> u64 {
    match unsafe { as_ref::<ypq_device_render_host, DeviceRenderHost>(host) } {
        Some(host) => host.render_callback_count(),
        None => 0,
    }
}

/// `ypq_device_render_host_maximum_render_ticks`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_host_maximum_render_ticks(
    host: *const ypq_device_render_host,
) -> u64 {
    match unsafe { as_ref::<ypq_device_render_host, DeviceRenderHost>(host) } {
        Some(host) => host.maximum_render_ticks(),
        None => 0,
    }
}

/// `ypq_device_render_host_last_render_host_ticks`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_host_last_render_host_ticks(
    host: *const ypq_device_render_host,
) -> u64 {
    match unsafe { as_ref::<ypq_device_render_host, DeviceRenderHost>(host) } {
        Some(host) => host.last_render_host_ticks(),
        None => 0,
    }
}

/// `ypq_device_render_host_maximum_callback_frames`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_host_maximum_callback_frames(
    host: *const ypq_device_render_host,
) -> u32 {
    match unsafe { as_ref::<ypq_device_render_host, DeviceRenderHost>(host) } {
        Some(host) => host.maximum_callback_frames(),
        None => 0,
    }
}

/// `ypq_device_render_host_low_watermark_event_count`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_host_low_watermark_event_count(
    host: *const ypq_device_render_host,
) -> u64 {
    match unsafe { as_ref::<ypq_device_render_host, DeviceRenderHost>(host) } {
        Some(host) => host.low_watermark_event_count(),
        None => 0,
    }
}

/// `ypq_device_render_host_recovery_event_count`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_host_recovery_event_count(
    host: *const ypq_device_render_host,
) -> u64 {
    match unsafe { as_ref::<ypq_device_render_host, DeviceRenderHost>(host) } {
        Some(host) => host.recovery_event_count(),
        None => 0,
    }
}

/// `ypq_device_render_host_partial_underrun_frames`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_host_partial_underrun_frames(
    host: *const ypq_device_render_host,
) -> u64 {
    match unsafe { as_ref::<ypq_device_render_host, DeviceRenderHost>(host) } {
        Some(host) => host.partial_underrun_frames(),
        None => 0,
    }
}

/// `ypq_device_render_host_minimum_effective_fill_frames`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_host_minimum_effective_fill_frames(
    host: *const ypq_device_render_host,
) -> u32 {
    match unsafe { as_ref::<ypq_device_render_host, DeviceRenderHost>(host) } {
        Some(host) => host.minimum_effective_fill_frames(),
        None => 0,
    }
}

/// `ypq_device_render_host_maximum_effective_fill_frames`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_host_maximum_effective_fill_frames(
    host: *const ypq_device_render_host,
) -> u32 {
    match unsafe { as_ref::<ypq_device_render_host, DeviceRenderHost>(host) } {
        Some(host) => host.maximum_effective_fill_frames(),
        None => 0,
    }
}

/// `ypq_device_render_host_record_callback_timestamp`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_host_record_callback_timestamp(
    host: *mut ypq_device_render_host,
    sample_time: f64,
    host_time: u64,
) {
    if let Some(host) = unsafe { as_ref::<ypq_device_render_host, DeviceRenderHost>(host) } {
        host.record_callback_timestamp(sample_time, host_time);
    }
}

/// `ypq_device_render_host_last_callback_sample_time`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_host_last_callback_sample_time(
    host: *const ypq_device_render_host,
) -> f64 {
    match unsafe { as_ref::<ypq_device_render_host, DeviceRenderHost>(host) } {
        Some(host) => host.last_callback_sample_time(),
        None => 0.0,
    }
}

/// `ypq_device_render_host_last_callback_host_time`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_host_last_callback_host_time(
    host: *const ypq_device_render_host,
) -> u64 {
    match unsafe { as_ref::<ypq_device_render_host, DeviceRenderHost>(host) } {
        Some(host) => host.last_callback_host_time(),
        None => 0,
    }
}

/// `ypq_device_render_host_acknowledge_snapshot_removal`
#[no_mangle]
pub unsafe extern "C" fn ypq_device_render_host_acknowledge_snapshot_removal(
    host: *mut ypq_device_render_host,
    snapshot_generation: u64,
) {
    if let Some(host) = unsafe { as_ref::<ypq_device_render_host, DeviceRenderHost>(host) } {
        host.acknowledge_snapshot_removal(snapshot_generation);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use rt_core::clock_trait::ZeroClock;

    #[test]
    fn destroy_host_after_closing_still_releases_owned_session() {
        let binding = Box::new(RouteBinding::new(64).expect("binding"));
        let pointers = [&*binding as *const RouteBinding as *mut RouteBinding];
        let session = unsafe {
            DeviceRenderSession::create(&pointers, 64, 8, 48_000.0, 4, 4, Box::new(ZeroClock))
        }
        .expect("session");
        let session_pointer = wrap_session_handle(session);
        assert!(!session_pointer.is_null());
        let host_pointer = unsafe { ypq_device_render_host_create(session_pointer) };
        assert!(!host_pointer.is_null());
        unsafe {
            let host = &*host_pointer.cast::<DeviceRenderHost>();
            assert!(host.close_and_wait());
            assert!(host.close_and_wait());
        }
        // 即使 host 已闭合，destroy 仍必须接管并释放 session 与 host。
        unsafe { ypq_device_render_host_destroy(host_pointer) };
        drop(binding);
    }

    #[test]
    fn mixer_zero_sources_zeroes_output_and_unaligned_pointer_is_rejected() {
        let mut output = [1.0_f32; 8];
        unsafe { ypq_realtime_mixer_mix(ptr::null(), ptr::null(), 0, output.as_mut_ptr(), 4) };
        assert!(output.iter().all(|sample| *sample == 0.0));

        let raw = [0_u8; 32];
        let unaligned = unsafe { raw.as_ptr().add(1).cast::<ypq_device_render_session>() };
        assert_eq!(
            unsafe { ypq_device_render_session_render_callback_count(unaligned) },
            0
        );
    }

    #[test]
    fn standalone_render_session_allows_concurrent_stats_and_render() {
        let binding = Box::new(RouteBinding::new(256).expect("binding"));
        let pointers = [&*binding as *const RouteBinding as *mut RouteBinding];
        let session = unsafe {
            DeviceRenderSession::create(&pointers, 256, 64, 48_000.0, 32, 32, Box::new(ZeroClock))
        }
        .expect("session");
        let session_ptr = wrap_session_handle(session);
        assert!(!session_ptr.is_null());
        let addr = session_ptr as usize;
        let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let reader_stop = std::sync::Arc::clone(&stop);
        let reader = std::thread::spawn(move || {
            let ptr = addr as *const ypq_device_render_session;
            while !reader_stop.load(std::sync::atomic::Ordering::Acquire) {
                let _ = unsafe { ypq_device_render_session_render_callback_count(ptr) };
                let _ = unsafe { ypq_device_render_session_partial_underrun_frames(ptr) };
            }
        });
        let mut output = [0.0_f32; 64 * 2];
        for _ in 0..2_000 {
            unsafe { ypq_device_render_session_render(session_ptr, output.as_mut_ptr(), 64) };
        }
        stop.store(true, std::sync::atomic::Ordering::Release);
        reader.join().expect("join reader");
        unsafe { ypq_device_render_session_destroy(session_ptr) };
        drop(binding);
    }
}
