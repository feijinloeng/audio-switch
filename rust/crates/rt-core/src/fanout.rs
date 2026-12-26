//! `CaptureFanout`（C++ 464 行 / 15 个导出函数）。
//!
//! 两个独立设施：
//! 1. **不可变绑定快照**：`AtomicPtr<Snapshot>` + 单飞 `CallbackGate` +
//!    `retired_head` 单链表 + 控制面 `acknowledge(generation)` 异步延迟回收。
//! 2. **采集输入队列**：固定容量 SPSC，回调把 `AudioBufferList` 拷进预分配存储。
//!
//! `AudioBufferList` 柔性数组（R3 / M1）：**严禁 `Vec<u8>` 强转**。这里用
//! `std::alloc::Layout::from_size_align(offset_of + n * size_of::<AudioBuffer>(),
//! align_of::<AudioBufferList>())` 严格对齐分配。

use core::alloc::Layout;
use core::mem::{offset_of, size_of};
use core::ptr;
use std::sync::Mutex;

use objc2_core_audio_types::{AudioBuffer, AudioBufferList};

use crate::binding::RouteBinding;
use crate::gate::CallbackGate;
use crate::sync::{AtomicPtr, AtomicU32, AtomicU64, Ordering};

/// 一个不可变绑定快照。
struct Snapshot {
    generation: u64,
    bindings: Vec<*mut RouteBinding>,
    retired_next: *mut Snapshot,
}

/// 采集侧扇出器。
pub struct CaptureFanout {
    current: AtomicPtr<Snapshot>,
    callback_gate: CallbackGate,
    control: Mutex<FanoutControlState>,
}

struct FanoutControlState {
    retired_head: *mut Snapshot,
    is_shutting_down: bool,
    is_shutdown: bool,
}

// SAFETY: the raw pointer is only inspected or changed while `control` is held.
unsafe impl Send for FanoutControlState {}

fn bindings_are_valid(bindings: &[*mut RouteBinding]) -> bool {
    for (index, binding) in bindings.iter().enumerate() {
        if binding.is_null() {
            return false;
        }
        for prior in bindings.iter().take(index) {
            if prior == binding {
                return false;
            }
        }
    }
    true
}

impl CaptureFanout {
    /// 控制面创建。
    pub fn new() -> Option<Self> {
        let initial = Box::into_raw(crate::util::try_box(Snapshot {
            generation: 0,
            bindings: Vec::new(),
            retired_next: ptr::null_mut(),
        })?);
        Some(Self {
            current: AtomicPtr::new(initial),
            callback_gate: CallbackGate::new(),
            control: Mutex::new(FanoutControlState {
                retired_head: ptr::null_mut(),
                is_shutting_down: false,
                is_shutdown: false,
            }),
        })
    }

    /// 关闭闸门、丢弃当前与全部退休快照。
    pub fn destroy(&mut self) {
        let _ = self.callback_gate.close_and_wait();
        let current = self.current.swap(ptr::null_mut(), Ordering::AcqRel);
        if !current.is_null() {
            // SAFETY: 控制面独占，且已 close_and_wait。
            unsafe { drop(Box::from_raw(current)) };
        }
        let state = self
            .control
            .get_mut()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        // SAFETY: exclusive `&mut self` and the closed callback gate grant
        // control-plane ownership of the retirement list.
        unsafe {
            let mut snapshot = state.retired_head;
            while !snapshot.is_null() {
                let next = (*snapshot).retired_next;
                drop(Box::from_raw(snapshot));
                snapshot = next;
            }
        }
        state.retired_head = ptr::null_mut();
    }

    /// 控制面发布新快照。
    ///
    /// # Safety
    /// Every binding must remain alive until its snapshot has been
    /// acknowledged or this fanout is destroyed.
    pub unsafe fn publish(&self, bindings: &[*mut RouteBinding], generation: u64) -> bool {
        let mut state = self
            .control
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if state.is_shutdown
            || state.is_shutting_down
            || generation == 0
            || !bindings_are_valid(bindings)
        {
            return false;
        }
        let prior = self.current.load(Ordering::Acquire);
        if prior.is_null() {
            return false;
        }
        // SAFETY: 控制面独占读取当前快照的代际。
        if generation <= unsafe { (*prior).generation } {
            return false;
        }

        let mut snapshot_bindings: Vec<*mut RouteBinding> = Vec::new();
        if snapshot_bindings.try_reserve_exact(bindings.len()).is_err() {
            return false;
        }
        snapshot_bindings.extend_from_slice(bindings);
        let Some(replacement) = crate::util::try_box(Snapshot {
            generation,
            bindings: snapshot_bindings,
            retired_next: ptr::null_mut(),
        }) else {
            return false;
        };
        let replacement = Box::into_raw(replacement);

        let prior = self.current.swap(replacement, Ordering::AcqRel);
        // SAFETY: `state` serializes control-plane publication and retirement.
        unsafe {
            (*prior).retired_next = state.retired_head;
        }
        state.retired_head = prior;
        true
    }

    /// Process Tap 回调：把帧写到当前快照的每个 binding。
    ///
    /// # Safety
    /// Every binding in the published snapshot must remain alive while this
    /// call holds the callback gate lease.
    pub unsafe fn write(&self, interleaved_stereo_frames: &[f32], frame_count: u32) -> u32 {
        if frame_count == 0 || !self.callback_gate.try_enter() {
            return 0;
        }
        let snapshot = self.current.load(Ordering::Acquire);
        let mut generation = 0;
        if !snapshot.is_null() {
            // SAFETY: 快照只在 acknowledge 证明回调空闲后才会被回收；
            // 本回调持有 gate 租约，因此快照在此期间有效。
            unsafe {
                generation = (*snapshot).generation;
                for binding in (*snapshot).bindings.iter() {
                    if !binding.is_null() {
                        (*(*binding)).write(interleaved_stereo_frames, frame_count);
                    }
                }
            }
        }
        self.callback_gate.leave(generation);
        if snapshot.is_null() {
            0
        } else {
            frame_count
        }
    }

    /// 把采集时间戳发布到同一不可变目标域里的每个 binding。
    ///
    /// # Safety
    /// Every binding in the published snapshot must remain alive while this
    /// call holds the callback gate lease.
    pub unsafe fn record_producer_timestamp(&self, sample_time: f64, host_time: u64) {
        if !self.callback_gate.try_enter() {
            return;
        }
        let snapshot = self.current.load(Ordering::Acquire);
        let mut generation = 0;
        if !snapshot.is_null() {
            // SAFETY: 同 `write`。
            unsafe {
                generation = (*snapshot).generation;
                for binding in (*snapshot).bindings.iter() {
                    if !binding.is_null() {
                        (&**binding).record_producer_timestamp(sample_time, host_time);
                    }
                }
            }
        }
        self.callback_gate.leave(generation);
    }

    /// 回收早于 `generation` 的快照（需要已完成回调的代际确认）。
    pub fn acknowledge(&self, generation: u64) -> bool {
        let mut state = self
            .control
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if generation == 0 || state.is_shutting_down {
            return false;
        }
        let current = self.current.load(Ordering::Acquire);
        if current.is_null() {
            return false;
        }
        // SAFETY: 控制面独占。
        if generation > unsafe { (*current).generation } {
            return false;
        }
        if !self.callback_gate.has_idle_acknowledgement(generation) {
            return false;
        }

        // SAFETY: the mutex serializes retirement-list mutation.
        unsafe {
            let mut link: *mut *mut Snapshot = &mut state.retired_head;
            while !(*link).is_null() {
                let snapshot = *link;
                if (*snapshot).generation < generation {
                    *link = (*snapshot).retired_next;
                    drop(Box::from_raw(snapshot));
                } else {
                    link = &mut (*snapshot).retired_next;
                }
            }
        }
        true
    }

    /// 注销 IOProc 前的控制面关闭：拒绝新回调，等待在飞回调，开始退休。
    pub fn begin_shutdown(&self) -> bool {
        {
            let mut state = self
                .control
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if state.is_shutdown {
                return true;
            }
            // Reject new publishes/acknowledgements while waiting outside the
            // mutex so concurrent control-plane calls do not stall for 1s and
            // cannot free snapshots before `begin_retirement()` runs on them.
            state.is_shutting_down = true;
        }
        if !self
            .callback_gate
            .close_and_wait_timeout(std::time::Duration::from_secs(1))
        {
            return false;
        }
        let mut state = self
            .control
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if state.is_shutdown {
            return true;
        }
        state.is_shutdown = true;
        let current = self.current.load(Ordering::Acquire);
        Self::for_each_borrowed_binding_locked(current, state.retired_head, |binding| {
            binding.begin_retirement();
        });
        true
    }

    /// IOProc 注销后：把仍被借用的 binding 标记为生产者已脱离。
    pub fn mark_producer_detached(&self) {
        let state = self
            .control
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if !state.is_shutdown {
            return;
        }
        let current = self.current.load(Ordering::Acquire);
        Self::for_each_borrowed_binding_locked(current, state.retired_head, |binding| {
            binding.mark_producer_detached();
        });
    }

    /// 生命周期测试缝：持有与 `write` 相同的准入与快照租约执行 `visitor`。
    #[cfg(any(test, feature = "test-support"))]
    pub fn visit_current_snapshot_for_testing(
        &self,
        mut visitor: impl FnMut(&[*mut RouteBinding], u64),
    ) -> bool {
        struct LeaveGuard<'a> {
            gate: &'a CallbackGate,
            generation: u64,
        }
        impl Drop for LeaveGuard<'_> {
            fn drop(&mut self) {
                self.gate.leave(self.generation);
            }
        }
        if !self.callback_gate.try_enter() {
            return false;
        }
        let mut guard = LeaveGuard {
            gate: &self.callback_gate,
            generation: 0,
        };
        let snapshot = self.current.load(Ordering::Acquire);
        if !snapshot.is_null() {
            // SAFETY: 同 `write`；`LeaveGuard` 保证即便 visitor panic 也会释放租约。
            unsafe {
                guard.generation = (*snapshot).generation;
                visitor(&(*snapshot).bindings, guard.generation);
            }
        }
        !snapshot.is_null()
    }

    fn for_each_borrowed_binding_locked(
        current: *mut Snapshot,
        retired_head: *mut Snapshot,
        mut operation: impl FnMut(&RouteBinding),
    ) {
        // SAFETY: caller holds `self.control`, protecting the retirement list,
        // and published bindings remain alive until acknowledgement.
        unsafe {
            if !current.is_null() {
                for binding in (*current).bindings.iter() {
                    if !binding.is_null() {
                        operation(&**binding);
                    }
                }
            }
            let mut snapshot = retired_head;
            while !snapshot.is_null() {
                for binding in (*snapshot).bindings.iter() {
                    if !binding.is_null() {
                        operation(&**binding);
                    }
                }
                snapshot = (*snapshot).retired_next;
            }
        }
    }

    /// 探针：当前快照代际。
    pub fn current_generation(&self) -> u64 {
        let _state = self
            .control
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let snapshot = self.current.load(Ordering::Acquire);
        if snapshot.is_null() {
            0
        } else {
            // SAFETY: 控制面读代际；回调只会写 binding 不会动代际字段。
            unsafe { (*snapshot).generation }
        }
    }

    /// 探针：退休链表长度。
    #[allow(
        clippy::arithmetic_side_effects,
        reason = "The retired count is bounded by the length of an allocated snapshot list."
    )]
    pub fn retired_snapshot_count(&self) -> usize {
        let state = self
            .control
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut count = 0;
        let mut snapshot = state.retired_head;
        // SAFETY: the state mutex serializes retirement-list access.
        unsafe {
            while !snapshot.is_null() {
                count += 1;
                snapshot = (*snapshot).retired_next;
            }
        }
        count
    }
}

impl Drop for CaptureFanout {
    /// 与 C++ 析构等价：关闭闸门并释放当前 + 退休快照。
    /// 显式 `destroy()` 之后调用是幂等的（指针已置空），因此 FFI 层
    /// 「先 destroy 再 Box::from_raw」不会重复释放。
    fn drop(&mut self) {
        self.destroy();
    }
}

impl Default for CaptureFanout {
    fn default() -> Self {
        // 构造函数失败（分配失败）时返回一个"已关闭"的空扇出，永不 panic。
        match Self::new() {
            Some(fanout) => fanout,
            None => {
                let callback_gate = CallbackGate::new();
                let _ = callback_gate.close_and_wait();
                Self {
                    current: AtomicPtr::new(ptr::null_mut()),
                    callback_gate,
                    control: Mutex::new(FanoutControlState {
                        retired_head: ptr::null_mut(),
                        is_shutting_down: true,
                        is_shutdown: true,
                    }),
                }
            }
        }
    }
}

/// 一个 `AudioBufferList` 槽位：柔性数组 + 样本存储，都按 `Layout` 分配。
struct InputSlot {
    list: *mut AudioBufferList,
    list_layout: Layout,
    samples: *mut u8,
    samples_layout: Layout,
}

// SAFETY: 槽位只由 SPSC 的单一生产者/消费者按队列纪律访问。
unsafe impl Send for InputSlot {}

impl Drop for InputSlot {
    fn drop(&mut self) {
        // SAFETY: 指针与 layout 来自同一对 alloc_zeroed，且只析构一次。
        unsafe {
            if !self.list.is_null() {
                std::alloc::dealloc(self.list.cast::<u8>(), self.list_layout);
                self.list = ptr::null_mut();
            }
            if !self.samples.is_null() {
                std::alloc::dealloc(self.samples, self.samples_layout);
                self.samples = ptr::null_mut();
            }
        }
    }
}

/// 返回 `AudioBufferList` 尾部柔性数组的首元素指针。
///
/// `objc2_core_audio_types::AudioBufferList::mBuffers` 在 Rust 类型中声明为
/// 长度 1 的数组，通过该字段取第 2 个及之后的元素会越过数组边界，构成
/// 未定义行为。这里始终从 `list` 原始字节偏移 `offset_of!(mBuffers)` 计算
/// 元素基址，再由调用方在已校验的 `mNumberBuffers` 范围内索引。
#[inline]
fn buffers_base(list: *mut AudioBufferList) -> *mut AudioBuffer {
    // SAFETY: 非空 `AudioBufferList` 的分配至少覆盖 mBuffers 的起始偏移。
    unsafe {
        list.cast::<u8>()
            .add(offset_of!(AudioBufferList, mBuffers))
            .cast::<AudioBuffer>()
    }
}

/// 只读版本的柔性数组基址计算。
#[inline]
fn buffers_base_const(list: *const AudioBufferList) -> *const AudioBuffer {
    // SAFETY: 非空 `AudioBufferList` 的分配至少覆盖 mBuffers 的起始偏移。
    unsafe {
        list.cast::<u8>()
            .add(offset_of!(AudioBufferList, mBuffers))
            .cast::<AudioBuffer>()
    }
}

/// 固定容量 SPSC 的 Process Tap 输入块队列。
pub struct CaptureInputQueue {
    maximum_frames_per_block: u32,
    bytes_per_frame: u32,
    maximum_buffer_count: u32,
    slot_count: u32,
    bytes_per_buffer: u32,
    slots: Vec<InputSlot>,
    write_index: AtomicU32,
    read_index: AtomicU32,
    dropped_blocks: AtomicU64,
}

// SAFETY: SPSC 纪律由 producer/consumer 回调保证；索引交换是原子操作。
unsafe impl Send for CaptureInputQueue {}
// SAFETY: 同上。
unsafe impl Sync for CaptureInputQueue {}

#[allow(
    clippy::arithmetic_side_effects,
    reason = "The division guards the subsequent queue-size products against overflow."
)]
fn queue_limits_are_valid(
    maximum_frames_per_block: u32,
    bytes_per_frame: u32,
    maximum_buffer_count: u32,
    capacity_blocks: u32,
) -> bool {
    if maximum_frames_per_block == 0
        || bytes_per_frame == 0
        || maximum_buffer_count == 0
        || capacity_blocks == 0
        || capacity_blocks == u32::MAX
    {
        return false;
    }
    maximum_frames_per_block <= u32::MAX / bytes_per_frame
}

const MAXIMUM_INPUT_QUEUE_TOTAL_BYTES: usize = 64 * 1024 * 1024;

impl CaptureInputQueue {
    /// 控制面创建：所有存储一次分配完成。
    #[allow(
        clippy::arithmetic_side_effects,
        reason = "The buffer pointer offset is bounded by checked buffer-size and slot-layout allocations."
    )]
    pub fn new(
        maximum_frames_per_block: u32,
        bytes_per_frame: u32,
        maximum_buffer_count: u32,
        capacity_blocks: u32,
    ) -> Option<Self> {
        if !queue_limits_are_valid(
            maximum_frames_per_block,
            bytes_per_frame,
            maximum_buffer_count,
            capacity_blocks,
        ) {
            return None;
        }
        let bytes_per_buffer = maximum_frames_per_block.checked_mul(bytes_per_frame)?;
        // Align each plane's stride up to 8 bytes so every `mData` stays aligned
        // even for odd frame counts or packed 24-bit audio formats.
        let aligned_buffer_stride = (bytes_per_buffer as usize).checked_add(7)? & !7;
        let list_size = offset_of!(AudioBufferList, mBuffers)
            .checked_add(size_of::<AudioBuffer>().checked_mul(maximum_buffer_count as usize)?)?;
        let list_layout =
            Layout::from_size_align(list_size, core::mem::align_of::<AudioBufferList>()).ok()?;
        let samples_size = aligned_buffer_stride.checked_mul(maximum_buffer_count as usize)?;
        let samples_layout = Layout::from_size_align(samples_size, 8).ok()?;

        let slot_count = capacity_blocks.checked_add(1)?;
        let per_slot_bytes = list_size.checked_add(samples_size)?;
        let total_bytes = per_slot_bytes.checked_mul(slot_count as usize)?;
        if total_bytes > MAXIMUM_INPUT_QUEUE_TOTAL_BYTES {
            return None;
        }
        let mut slots: Vec<InputSlot> = Vec::new();
        slots.try_reserve_exact(slot_count as usize).ok()?;

        for _ in 0..slot_count {
            // SAFETY: layout 非零且对齐合法。
            let list = unsafe { std::alloc::alloc_zeroed(list_layout) } as *mut AudioBufferList;
            if list.is_null() {
                return None;
            }
            // SAFETY: 同上。
            let samples = unsafe { std::alloc::alloc_zeroed(samples_layout) };
            if samples.is_null() {
                // SAFETY: list 刚由 alloc_zeroed 分配。
                unsafe { std::alloc::dealloc(list.cast::<u8>(), list_layout) };
                return None;
            }
            // SAFETY: list 至少有 offset_of(mBuffers) + n*size_of(AudioBuffer) 字节，
            // 且按 align_of::<AudioBufferList>() 对齐 —— 柔性数组布局成立。
            unsafe {
                (*list).mNumberBuffers = maximum_buffer_count;
                let buffers = buffers_base(list);
                for index in 0..maximum_buffer_count as usize {
                    let buffer = &mut *buffers.add(index);
                    buffer.mNumberChannels = 0;
                    buffer.mDataByteSize = 0;
                    buffer.mData = samples
                        .add(index * aligned_buffer_stride)
                        .cast::<core::ffi::c_void>();
                }
            }
            slots.push(InputSlot {
                list,
                list_layout,
                samples,
                samples_layout,
            });
        }

        Some(Self {
            maximum_frames_per_block,
            bytes_per_frame,
            maximum_buffer_count,
            slot_count,
            bytes_per_buffer,
            slots,
            write_index: AtomicU32::new(0),
            read_index: AtomicU32::new(0),
            dropped_blocks: AtomicU64::new(0),
        })
    }

    /// 单生产者回调：输入在返回前已被完整拷贝。
    ///
    /// # Safety
    /// - `input` 必须对齐且指向一个合法的 `AudioBufferList`，其 `mBuffers` 长度至少为 `mNumberBuffers`。
    /// - 每个 `mData` 必须指向至少 `mDataByteSize` 个已初始化字节，不得与队列内部槽位重叠，且在调用期间不得被并发修改。
    /// - 必须遵守 SPSC 单生产者契约。
    #[allow(
        clippy::arithmetic_side_effects,
        reason = "Queue slot and buffer offsets are bounded by capacities validated at construction."
    )]
    pub unsafe fn enqueue(&self, input: *const AudioBufferList) -> bool {
        if input.is_null() || !input.is_aligned() {
            self.dropped_blocks.fetch_add(1, Ordering::Relaxed);
            return false;
        }
        // SAFETY: 调用方保证 `input` 指向合法的 AudioBufferList。
        let number_buffers = unsafe { (*input).mNumberBuffers };
        if number_buffers == 0 || number_buffers > self.maximum_buffer_count {
            self.dropped_blocks.fetch_add(1, Ordering::Relaxed);
            return false;
        }

        let producer_index = self.write_index.load(Ordering::Relaxed);
        let next_index = (producer_index + 1) % self.slot_count;
        if next_index == self.read_index.load(Ordering::Acquire) {
            self.dropped_blocks.fetch_add(1, Ordering::Relaxed);
            return false;
        }

        let Some(slot) = self.slots.get(producer_index as usize) else {
            self.dropped_blocks.fetch_add(1, Ordering::Relaxed);
            return false;
        };

        // Single-pass snapshot/validate/copy prevents TOCTOU double-fetch of
        // caller-owned `AudioBuffer` metadata; `write_index` is only published
        // after every buffer succeeds.
        // SAFETY: slot is exclusively owned by the producer until `write_index`
        // advances, and `input` has at least `number_buffers` elements.
        unsafe {
            let source_buffers = buffers_base_const(input);
            let destination_buffers = buffers_base(slot.list);
            let mut frame_count: u32 = 0;
            for index in 0..number_buffers as usize {
                let source = ptr::read(source_buffers.add(index));
                if source.mData.is_null()
                    || source.mDataByteSize == 0
                    || source.mDataByteSize > self.bytes_per_buffer
                    || source.mDataByteSize % self.bytes_per_frame != 0
                {
                    self.dropped_blocks.fetch_add(1, Ordering::Relaxed);
                    return false;
                }
                let candidate_frames = source.mDataByteSize / self.bytes_per_frame;
                if candidate_frames > self.maximum_frames_per_block
                    || (index != 0 && candidate_frames != frame_count)
                {
                    self.dropped_blocks.fetch_add(1, Ordering::Relaxed);
                    return false;
                }
                frame_count = candidate_frames;
                let destination = &mut *destination_buffers.add(index);
                destination.mNumberChannels = source.mNumberChannels;
                destination.mDataByteSize = source.mDataByteSize;
                ptr::copy_nonoverlapping(
                    source.mData.cast::<u8>(),
                    destination.mData.cast::<u8>(),
                    source.mDataByteSize as usize,
                );
            }
            (*slot.list).mNumberBuffers = number_buffers;
        }
        self.write_index.store(next_index, Ordering::Release);
        true
    }

    /// 单消费者 worker：返回的指针在 `end_read` 前有效，不得长期持有。
    ///
    /// # Safety
    /// 调用方必须遵守 SPSC 纪律：同一时刻只有一个消费者。
    #[allow(
        clippy::arithmetic_side_effects,
        reason = "Buffer byte counts are validated against the preallocated slot layout."
    )]
    pub unsafe fn begin_read(&self, frame_count: &mut u32) -> *const AudioBufferList {
        let consumer_index = self.read_index.load(Ordering::Relaxed);
        if consumer_index == self.write_index.load(Ordering::Acquire) {
            return ptr::null();
        }
        let Some(slot) = self.slots.get(consumer_index as usize) else {
            return ptr::null();
        };
        // SAFETY: 槽位由消费者独占（SPSC）。
        unsafe {
            let buffers = buffers_base_const(slot.list);
            let first = &*buffers;
            *frame_count = first.mDataByteSize / self.bytes_per_frame;
        }
        slot.list
    }

    /// 结束一次读取，释放槽位。
    ///
    /// # Safety
    /// 必须与 `begin_read` 成对调用，且同一时刻只有一个消费者。
    #[allow(
        clippy::arithmetic_side_effects,
        reason = "The consumer index advances modulo the nonzero slot count validated at construction."
    )]
    pub unsafe fn end_read(&self) {
        let consumer_index = self.read_index.load(Ordering::Relaxed);
        if consumer_index == self.write_index.load(Ordering::Acquire) {
            return;
        }
        self.read_index
            .store((consumer_index + 1) % self.slot_count, Ordering::Release);
    }

    /// 丢弃块计数。
    #[inline]
    pub fn dropped_blocks(&self) -> u64 {
        self.dropped_blocks.load(Ordering::Relaxed)
    }

    /// 探针：槽位数。
    #[inline]
    pub fn slot_count(&self) -> u32 {
        self.slot_count
    }
}

#[cfg(all(test, feature = "loom"))]
mod loom_tests {
    use super::CaptureFanout;
    use loom::thread;

    struct SharedFanout(*const CaptureFanout);
    // SAFETY: 回调线程只调用 `write`（&self 并只经原子量访问共享状态）；
    // 控制面由主线程独占，符合 `CaptureFanout` 的线程契约。
    unsafe impl Send for SharedFanout {}

    /// 控制面 publish/acknowledge 与采集回调 write 的交错模型：
    /// 每次 acknowledge 成功前必须已有一个完成回调观察到该代际，
    /// 成功回收后退休链表必须清零。
    #[test]
    fn loom_publish_write_ack_reclaims() {
        loom::model(|| {
            let mut binding = Box::new(crate::binding::RouteBinding::new(8).expect("binding"));
            let pointer = binding.as_mut() as *mut crate::binding::RouteBinding;
            let fanout = CaptureFanout::new().expect("fanout");
            // SAFETY: `binding` stays owned until after the fanout is dropped.
            assert!(unsafe { fanout.publish(&[pointer], 1) });
            let shared = SharedFanout(&fanout as *const CaptureFanout);
            let callback = thread::spawn(move || {
                let frames = [0.25_f32; 4];
                // SAFETY: `fanout` and `binding` remain owned until join; the
                // callback holds the same lease as the production writer.
                unsafe { (*shared.0).write(&frames, 2) }
            });
            // SAFETY: the borrowed binding remains alive through the model.
            assert!(unsafe { fanout.publish(&[pointer], 2) });
            let acknowledged_early = fanout.acknowledge(2);
            let written = callback.join().expect("join callback");
            assert_eq!(written, 2);
            if acknowledged_early {
                assert_eq!(fanout.retired_snapshot_count(), 0);
            } else {
                // SAFETY: the binding is still alive and held by the snapshot.
                assert_eq!(unsafe { fanout.write(&[0.0_f32; 4], 2) }, 2);
                assert!(fanout.acknowledge(2));
                assert_eq!(fanout.retired_snapshot_count(), 0);
            }
            assert_eq!(fanout.current_generation(), 2);
        });
    }
}

#[cfg(all(test, not(feature = "loom")))]
#[allow(
    clippy::vec_box,
    reason = "Each binding must keep a stable address while its raw pointer is published to the fanout snapshot."
)]
mod tests {
    use super::*;

    fn listing(
        generation: u64,
        bindings: &[*mut RouteBinding],
    ) -> (CaptureFanout, Vec<Box<RouteBinding>>) {
        let mut owned: Vec<Box<RouteBinding>> = Vec::new();
        for _ in bindings {
            owned.push(Box::new(RouteBinding::new(64).expect("binding")));
        }
        let fanout = CaptureFanout::new().expect("fanout");
        let pointers: Vec<*mut RouteBinding> = owned
            .iter_mut()
            .map(|binding| binding.as_mut() as *mut RouteBinding)
            .collect();
        assert!(unsafe { fanout.publish(&pointers, generation) });
        (fanout, owned)
    }

    #[test]
    fn publish_requires_increasing_generation() {
        let (fanout, _owned) = listing(5, &[ptr::null_mut()][..0]);
        // SAFETY: all published snapshots are empty.
        assert!(!unsafe { fanout.publish(&[], 5) });
        assert!(!unsafe { fanout.publish(&[], 0) });
        assert!(unsafe { fanout.publish(&[], 6) });
        assert_eq!(fanout.current_generation(), 6);
    }

    #[test]
    fn retire_and_acknowledge_reclaims() {
        let mut owned = [Box::new(RouteBinding::new(64).expect("binding"))];
        let pointers = [owned[0].as_mut() as *mut RouteBinding];
        let fanout = CaptureFanout::new().expect("fanout");
        // SAFETY: `owned` remains alive until the fanout is destroyed below.
        assert!(unsafe { fanout.publish(&pointers, 1) });
        let frames = [0.25_f32; 32];
        // SAFETY: the binding remains alive while present in the snapshot.
        assert_eq!(unsafe { fanout.write(&frames, 16) }, 16);
        // SAFETY: the removed binding remains alive until all generations are
        // acknowledged and the fanout is destroyed.
        assert!(unsafe { fanout.publish(&[], 2) });
        // 初始空快照 + 代际 1 的快照都在退休链表上
        assert_eq!(fanout.retired_snapshot_count(), 2);
        // 必须先有完成回调观察到代际 2，才可能回收（C++ 的证明语义）
        assert!(!fanout.acknowledge(2));
        // SAFETY: the old snapshot's binding is still owned by `owned`.
        assert_eq!(unsafe { fanout.write(&frames, 8) }, 8);
        assert!(fanout.acknowledge(2));
        assert_eq!(fanout.retired_snapshot_count(), 0);
        assert_eq!(owned[0].producer_callback_count(), 1);
        assert_eq!(owned[0].available_frames(), 16);
    }

    #[test]
    fn shutdown_retires_borrowed_bindings() {
        let mut owned = [Box::new(RouteBinding::new(64).expect("binding"))];
        let pointers = [owned[0].as_mut() as *mut RouteBinding];
        let mut fanout = CaptureFanout::new().expect("fanout");
        // SAFETY: `owned` outlives the fanout and its snapshot.
        assert!(unsafe { fanout.publish(&pointers, 1) });
        assert!(fanout.begin_shutdown());
        // SAFETY: `owned` remains alive through shutdown and destruction.
        assert_eq!(unsafe { fanout.write(&[0.0_f32; 8], 4) }, 0);
        fanout.mark_producer_detached();
        // 输出闸门由渲染侧 acknowledge 关闭后才允许丢弃尾部
        assert!(!owned[0].discard_sealed_tail());
        owned[0].acknowledge_snapshot_removal(1);
        assert!(owned[0].discard_sealed_tail());
        assert!(owned[0].ready_to_reclaim(1));
        fanout.destroy();
    }

    #[test]
    fn input_queue_roundtrip() {
        let queue = CaptureInputQueue::new(64, 8, 1, 4).expect("queue");
        // 构造一个合法的 AudioBufferList（单缓冲）
        let samples = [7_u8; 8 * 32];
        let mut buffer = AudioBuffer {
            mNumberChannels: 2,
            mDataByteSize: 32,
            mData: samples.as_ptr() as *mut core::ffi::c_void,
        };
        let list = AudioBufferList {
            mNumberBuffers: 1,
            mBuffers: [buffer],
        };
        assert!(unsafe { queue.enqueue(&list) });
        let mut frames = 0_u32;
        let read = unsafe { queue.begin_read(&mut frames) };
        assert!(!read.is_null());
        assert_eq!(frames, 4);
        // SAFETY: 队列返回的指针在 end_read 前有效。
        unsafe {
            let buffers = (*read).mBuffers.as_ptr();
            let first = &*buffers;
            assert_eq!(first.mDataByteSize, 32);
            let copied = std::slice::from_raw_parts(first.mData.cast::<u8>(), 32);
            assert_eq!(copied, &samples[..32]);
        }
        unsafe { queue.end_read() };
        assert!(unsafe { queue.begin_read(&mut frames) }.is_null());
        assert_eq!(queue.dropped_blocks(), 0);
        buffer.mDataByteSize = 3; // 非整帧 → 丢弃
        let bad = AudioBufferList {
            mNumberBuffers: 1,
            mBuffers: [buffer],
        };
        assert!(!unsafe { queue.enqueue(&bad) });
        assert_eq!(queue.dropped_blocks(), 1);
    }

    #[repr(C)]
    struct TwoBufferList {
        number_buffers: u32,
        buffers: [AudioBuffer; 2],
    }

    #[test]
    fn input_queue_roundtrip_non_interleaved_two_buffers() {
        let queue = CaptureInputQueue::new(64, 8, 2, 4).expect("queue");
        let mut left = [0_u8; 32];
        let mut right = [0_u8; 32];
        for index in 0..left.len() {
            let sample = u8::try_from(index).unwrap_or_default();
            left[index] = sample;
            right[index] = sample.wrapping_add(100);
        }
        let source = TwoBufferList {
            number_buffers: 2,
            buffers: [
                AudioBuffer {
                    mNumberChannels: 1,
                    mDataByteSize: 32,
                    mData: left.as_mut_ptr().cast::<core::ffi::c_void>(),
                },
                AudioBuffer {
                    mNumberChannels: 1,
                    mDataByteSize: 32,
                    mData: right.as_mut_ptr().cast::<core::ffi::c_void>(),
                },
            ],
        };
        let list = (&source as *const TwoBufferList).cast::<AudioBufferList>();
        assert!(unsafe { queue.enqueue(list) });

        let mut frames = 0_u32;
        let read = unsafe { queue.begin_read(&mut frames) };
        assert!(!read.is_null());
        assert_eq!(frames, 4);
        // SAFETY: 队列返回的指针在 end_read 前有效，且两块缓冲均已初始化。
        unsafe {
            let buffers = buffers_base_const(read);
            let first = &*buffers;
            let second = &*buffers.add(1);
            assert_eq!(first.mNumberChannels, 1);
            assert_eq!(second.mNumberChannels, 1);
            let copied_left = std::slice::from_raw_parts(first.mData.cast::<u8>(), 32);
            let copied_right = std::slice::from_raw_parts(second.mData.cast::<u8>(), 32);
            assert_eq!(copied_left, &left[..]);
            assert_eq!(copied_right, &right[..]);
        }
        unsafe { queue.end_read() };
        assert_eq!(queue.dropped_blocks(), 0);
    }

    #[test]
    fn input_queue_rejects_invalid_limits() {
        assert!(CaptureInputQueue::new(0, 8, 1, 4).is_none());
        assert!(CaptureInputQueue::new(64, 0, 1, 4).is_none());
        assert!(CaptureInputQueue::new(64, 8, 0, 4).is_none());
        assert!(CaptureInputQueue::new(64, 8, 1, 0).is_none());
        assert!(CaptureInputQueue::new(64, 8, 1, u32::MAX).is_none());
        assert!(CaptureInputQueue::new(u32::MAX, 2, 1, 4).is_none());
        // Total bytes cap (64 MiB).
        assert!(CaptureInputQueue::new(8 * 1024 * 1024, 1024, 2, 8).is_none());
    }

    #[test]
    fn input_queue_aligns_plane_strides_for_odd_buffer_sizes() {
        let queue = CaptureInputQueue::new(12, 3, 2, 2).expect("queue");
        let mut left = [1_u8; 12];
        let mut right = [2_u8; 12];
        let source = TwoBufferList {
            number_buffers: 2,
            buffers: [
                AudioBuffer {
                    mNumberChannels: 1,
                    mDataByteSize: 12,
                    mData: left.as_mut_ptr().cast::<core::ffi::c_void>(),
                },
                AudioBuffer {
                    mNumberChannels: 1,
                    mDataByteSize: 12,
                    mData: right.as_mut_ptr().cast::<core::ffi::c_void>(),
                },
            ],
        };
        let list = (&source as *const TwoBufferList).cast::<AudioBufferList>();
        assert!(unsafe { queue.enqueue(list) });
        let mut frames = 0_u32;
        let read = unsafe { queue.begin_read(&mut frames) };
        assert!(!read.is_null());
        unsafe {
            let buffers = buffers_base_const(read);
            assert_eq!(((*buffers).mData as usize) % 8, 0);
            assert_eq!(((*buffers.add(1)).mData as usize) % 8, 0);
        }
        unsafe { queue.end_read() };
    }
}
