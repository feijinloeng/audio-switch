//! `RealtimeRingBuffer`（C++ 156 行 / 7 个导出函数）。
//!
//! 立体声交错 f32 的 SPSC 环形缓冲。容量以帧计、必须是 2 的幂。
//! 生产者只写 `write_index`，消费者只写 `read_index`，配对
//! `Release`/`Acquire`；A 档逐位对拍（纯 memcpy 位搬运）。
//!
//! 采样存储用裸指针持有（Box/Vec 泄漏后手工回收）：生产者与消费者是
//! **两个线程同时**读写同一块内存，这是 SPSC 的设计本意，用 `&mut` 表达
//! 会构成 Rust 别名 UB。所有访问都走 `ptr::copy_nonoverlapping`，
//! 与 C++ 的 `std::copy_n` 位搬运等价；Miri 可验证无 UB。

use core::ptr;

use crate::sync::{AtomicU32, Ordering};

/// 通道数：固定立体声。
const CHANNELS: usize = 2;

/// 缓存行对齐封装，避免 SPSC 生产/消费索引伪共享。
#[repr(align(64))]
struct CachePadded<T>(T);

/// 立体声 SPSC 环形缓冲。
pub struct RingBuffer {
    capacity_frames: u32,
    mask: u32,
    samples: *mut f32,
    sample_len: usize,
    sample_capacity: usize,
    write_index: CachePadded<AtomicU32>,
    read_index: CachePadded<AtomicU32>,
}

// SAFETY: SPSC 纪律由调用方（binding 的 producer/output gate）保证；
// 内部索引交换全部是 Acquire/Release 原子操作，采样区按帧分区访问。
unsafe impl Send for RingBuffer {}
// SAFETY: 同上。`&RingBuffer` 只暴露原子索引与裸指针位搬运。
unsafe impl Sync for RingBuffer {}

#[inline]
fn is_power_of_two(value: u32) -> bool {
    value != 0 && (value & value.wrapping_sub(1)) == 0
}

/// 与 `std::copy_n` 等价的位搬运；越界部分静默跳过（回调路径零 panic）。
///
/// # Safety
/// `source` / `destination` 必须各自指向至少 `count` 个有效 `f32`。
#[inline]
unsafe fn copy_range(
    destination: *mut f32,
    destination_offset: usize,
    source: *const f32,
    source_offset: usize,
    count: usize,
    source_len: usize,
    destination_len: usize,
) {
    if count == 0 {
        return;
    }
    let Some(source_end) = source_offset.checked_add(count) else {
        return;
    };
    let Some(destination_end) = destination_offset.checked_add(count) else {
        return;
    };
    if source_end > source_len || destination_end > destination_len {
        return;
    }
    // SAFETY: 上面已用长度证明区间都在界内；两个区间互不重叠（源是调用方
    // 的独立缓冲，目标是环形缓冲私有区）。
    unsafe {
        ptr::copy_nonoverlapping(
            source.add(source_offset),
            destination.add(destination_offset),
            count,
        );
    }
}

impl Drop for RingBuffer {
    fn drop(&mut self) {
        if self.samples.is_null() {
            return;
        }
        // SAFETY: `samples` 由 `Vec::from` 泄漏而来，长度/容量与泄漏时一致。
        unsafe {
            drop(Vec::from_raw_parts(
                self.samples,
                self.sample_len,
                self.sample_capacity,
            ));
        }
        self.samples = ptr::null_mut();
    }
}

impl RingBuffer {
    /// 创建环形缓冲。容量不是 2 的幂或分配失败 → `None`。
    pub fn new(capacity_frames: u32) -> Option<Self> {
        if !is_power_of_two(capacity_frames) {
            return None;
        }
        let sample_count = (capacity_frames as usize).checked_mul(CHANNELS)?;
        let mut buffer = crate::util::try_zeroed_f32(sample_count)?;
        let samples = buffer.as_mut_ptr();
        let sample_capacity = buffer.capacity();
        core::mem::forget(buffer);
        Some(Self {
            capacity_frames,
            mask: capacity_frames.wrapping_sub(1),
            samples,
            sample_len: sample_count,
            sample_capacity,
            write_index: CachePadded(AtomicU32::new(0)),
            read_index: CachePadded(AtomicU32::new(0)),
        })
    }

    /// 容量（帧）。
    #[inline]
    pub fn capacity_frames(&self) -> u32 {
        self.capacity_frames
    }

    /// 生产者写入。返回实际接受的帧数（短写 = 溢出，可观测）。
    ///
    /// # Safety
    /// 必须遵守 SPSC 单生产者契约：不得与另一 `write` 或 `discard_all` 并发调用。
    pub unsafe fn write(&self, source: &[f32], frame_count: u32) -> u32 {
        if frame_count == 0 {
            return 0;
        }
        let available_source_frames = source.len() / CHANNELS;
        let requested = u32::try_from(crate::util::cpp_min(
            frame_count as usize,
            available_source_frames,
        ))
        .unwrap_or(u32::MAX);
        if requested == 0 {
            return 0;
        }
        let write = self.write_index.0.load(Ordering::Relaxed);
        let read = self.read_index.0.load(Ordering::Acquire);
        let used = write.wrapping_sub(read);
        let accepted = crate::util::cpp_min(requested, self.capacity_frames.wrapping_sub(used));

        let first_frame = write & self.mask;
        let first_segment =
            crate::util::cpp_min(accepted, self.capacity_frames.wrapping_sub(first_frame));
        let destination_offset = (first_frame as usize).saturating_mul(CHANNELS);
        // SAFETY: 两段区间都经 copy_range 内部长度证明。
        unsafe {
            copy_range(
                self.samples,
                destination_offset,
                source.as_ptr(),
                0,
                (first_segment as usize).saturating_mul(CHANNELS),
                source.len(),
                self.sample_len,
            );
        }
        let second_segment = accepted.wrapping_sub(first_segment);
        if second_segment != 0 {
            // SAFETY: 同上。
            unsafe {
                copy_range(
                    self.samples,
                    0,
                    source.as_ptr(),
                    (first_segment as usize).saturating_mul(CHANNELS),
                    (second_segment as usize).saturating_mul(CHANNELS),
                    source.len(),
                    self.sample_len,
                );
            }
        }
        self.write_index
            .0
            .store(write.wrapping_add(accepted), Ordering::Release);
        accepted
    }

    /// 消费者读取。返回实际取得的帧数（短读 = 欠载，可观测）。
    ///
    /// # Safety
    /// 必须遵守 SPSC 单消费者契约：不得与另一 `read` 或 `discard_all` 并发调用。
    pub unsafe fn read(&self, destination: &mut [f32], frame_count: u32) -> u32 {
        if frame_count == 0 {
            return 0;
        }
        let available_destination_frames = destination.len() / CHANNELS;
        let requested = u32::try_from(crate::util::cpp_min(
            frame_count as usize,
            available_destination_frames,
        ))
        .unwrap_or(u32::MAX);
        if requested == 0 {
            return 0;
        }
        let read = self.read_index.0.load(Ordering::Relaxed);
        let write = self.write_index.0.load(Ordering::Acquire);
        let available = write.wrapping_sub(read);
        let provided = crate::util::cpp_min(requested, available);

        let first_frame = read & self.mask;
        let first_segment =
            crate::util::cpp_min(provided, self.capacity_frames.wrapping_sub(first_frame));
        let source_offset = (first_frame as usize).saturating_mul(CHANNELS);
        // SAFETY: 两段区间都经 copy_range 内部长度证明。
        unsafe {
            copy_range(
                destination.as_mut_ptr(),
                0,
                self.samples,
                source_offset,
                (first_segment as usize).saturating_mul(CHANNELS),
                self.sample_len,
                destination.len(),
            );
        }
        let second_segment = provided.wrapping_sub(first_segment);
        if second_segment != 0 {
            // SAFETY: 同上。
            unsafe {
                copy_range(
                    destination.as_mut_ptr(),
                    (first_segment as usize).saturating_mul(CHANNELS),
                    self.samples,
                    0,
                    (second_segment as usize).saturating_mul(CHANNELS),
                    self.sample_len,
                    destination.len(),
                );
            }
        }
        self.read_index
            .0
            .store(read.wrapping_add(provided), Ordering::Release);
        provided
    }

    /// 可读帧数。
    #[inline]
    pub fn available_to_read(&self) -> u32 {
        // 控制面试读时，消费者与生产者仍可继续推进。先读 read 再读 write，
        // 并允许有限重试；若两端在两次读取之间跨越了整整一轮容量，差值可能
        // 大于容量，此时返回容量作为安全上界，绝不把无符号下溢暴露成 42 亿。
        let mut observed = self.capacity_frames;
        for _ in 0..4 {
            let read = self.read_index.0.load(Ordering::Acquire);
            let write = self.write_index.0.load(Ordering::Acquire);
            observed = write.wrapping_sub(read);
            if observed <= self.capacity_frames {
                return observed;
            }
        }
        crate::util::cpp_min(observed, self.capacity_frames)
    }

    /// 可写帧数。
    #[inline]
    pub fn available_to_write(&self) -> u32 {
        self.capacity_frames.wrapping_sub(self.available_to_read())
    }

    /// 控制面专用整段丢弃。
    ///
    /// # Safety
    /// 调用方必须已证明两端 SPSC 静默（无并发 `write` 或 `read`）。
    pub unsafe fn discard_all(&self) -> u32 {
        let read = self.read_index.0.load(Ordering::Acquire);
        let write = self.write_index.0.load(Ordering::Acquire);
        self.read_index.0.store(write, Ordering::Release);
        write.wrapping_sub(read)
    }
}

#[cfg(all(test, feature = "loom"))]
mod loom_tests {
    use super::RingBuffer;
    use loom::sync::Arc;
    use loom::thread;

    /// SPSC 可见性：生产者写完一帧后，消费者要么读到完整一帧，要么读不到。
    #[test]
    fn loom_spsc_single_frame_visibility() {
        loom::model(|| {
            let ring = Arc::new(RingBuffer::new(2).expect("ring"));
            let producer_ring = Arc::clone(&ring);
            let producer = thread::spawn(move || {
                let input = [1.0_f32, 2.0];
                // SAFETY: single producer thread in loom model.
                unsafe { producer_ring.write(&input, 1) }
            });
            let mut output = [0.0_f32; 2];
            // SAFETY: single consumer thread in loom model.
            let read = unsafe { ring.read(&mut output, 1) };
            let written = producer.join().expect("join producer");
            assert!(read <= written, "消费者读到的帧数不可能超过写入");
            if read == 1 {
                assert_eq!(output, [1.0_f32, 2.0]);
            }
        });
    }
}

#[cfg(all(test, not(feature = "loom")))]
mod tests {
    use super::RingBuffer;
    use crate::sync::Ordering;

    #[test]
    fn rejects_non_power_of_two_capacity() {
        assert!(RingBuffer::new(0).is_none());
        assert!(RingBuffer::new(3).is_none());
        assert!(RingBuffer::new(5).is_none());
        assert!(RingBuffer::new(4).is_some());
    }

    #[test]
    fn write_read_roundtrip_wraps() {
        let ring = RingBuffer::new(4).expect("capacity 4");
        let input = [1.0_f32, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0];
        assert_eq!(unsafe { ring.write(&input, 4) }, 4);
        let mut out = [0.0_f32; 8];
        assert_eq!(unsafe { ring.read(&mut out, 4) }, 4);
        assert_eq!(out, input);
        // 环回写入（首段 + 第二段）
        assert_eq!(unsafe { ring.write(&input, 4) }, 4);
        assert_eq!(unsafe { ring.read(&mut out, 4) }, 4);
        assert_eq!(out, input);
    }

    #[test]
    fn short_write_and_short_read_are_observable() {
        let ring = RingBuffer::new(4).expect("capacity 4");
        let input = [0.5_f32; 16];
        assert_eq!(unsafe { ring.write(&input, 4) }, 4);
        assert_eq!(unsafe { ring.write(&input, 4) }, 0);
        let mut out = [0.0_f32; 16];
        assert_eq!(unsafe { ring.read(&mut out, 4) }, 4);
        assert_eq!(unsafe { ring.read(&mut out, 4) }, 0);
        assert_eq!(ring.available_to_write(), 4);
    }

    #[test]
    fn discard_all_reports_dropped_frames() {
        let ring = RingBuffer::new(8).expect("capacity 8");
        let input = [1.0_f32; 16];
        assert_eq!(unsafe { ring.write(&input, 5) }, 5);
        assert_eq!(unsafe { ring.discard_all() }, 5);
        assert_eq!(ring.available_to_read(), 0);
    }

    #[test]
    fn producer_short_write_accounts_exactly() {
        let ring = RingBuffer::new(2).expect("capacity 2");
        let input = [9.0_f32; 8];
        assert_eq!(unsafe { ring.write(&input, 4) }, 2);
        assert_eq!(ring.available_to_read(), 2);
        let mut out = [0.0_f32; 4];
        assert_eq!(unsafe { ring.read(&mut out, 4) }, 2);
        assert_eq!(out, [9.0_f32; 4]);
    }

    #[test]
    fn torn_control_snapshot_never_wraps_above_capacity() {
        let ring = RingBuffer::new(8).expect("capacity 8");
        ring.write_index.0.store(0, Ordering::Relaxed);
        ring.read_index.0.store(10, Ordering::Relaxed);
        assert_eq!(ring.available_to_read(), 8);
        assert_eq!(ring.available_to_write(), 0);
    }
}
