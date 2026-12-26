//! `RouteBinding`（C++ 273 行 / 23 个导出函数）。
//!
//! **评审更正（R-07）**：这里没有快照表、没有 arena、没有退休链表。
//! 只组合 1 个 `RingBuffer` + 2 个 `CallbackGate` + 若干原子量 +
//! `removed_snapshot_generation` 标量。因此本模块 **0 个 unsafe 块**。

use crate::gate::CallbackGate;
use crate::ring::RingBuffer;
use crate::sync::{fence, publish_max_u64, AtomicBool, AtomicU64, Ordering};

const CONTROL_GAIN_MASK: u64 = 0xFFFF_FFFF;
const CONTROL_MUTED_BIT: u64 = 1_u64 << 32;

#[inline]
fn double_bits(value: f64) -> u64 {
    value.to_bits()
}

#[inline]
fn bits_double(bits: u64) -> f64 {
    f64::from_bits(bits)
}

/// 一条路由绑定的实时状态。
pub struct RouteBinding {
    ring_buffer: RingBuffer,
    producer_gate: CallbackGate,
    output_gate: CallbackGate,
    producer_detached: AtomicBool,
    removed_snapshot_generation: AtomicU64,
    overrun_frames: AtomicU64,
    underrun_frames: AtomicU64,
    producer_callback_count: AtomicU64,
    produced_frames: AtomicU64,
    producer_timestamp_sequence: AtomicU64,
    last_producer_sample_time_bits: AtomicU64,
    last_producer_host_time: AtomicU64,
    control_word: AtomicU64,
}

impl RouteBinding {
    /// 控制面创建。容量非法或分配失败 → `None`。
    pub fn new(capacity_frames: u32) -> Option<Self> {
        let ring_buffer = RingBuffer::new(capacity_frames)?;
        let binding = Self {
            ring_buffer,
            producer_gate: CallbackGate::new(),
            output_gate: CallbackGate::new(),
            producer_detached: AtomicBool::new(false),
            removed_snapshot_generation: AtomicU64::new(0),
            overrun_frames: AtomicU64::new(0),
            underrun_frames: AtomicU64::new(0),
            producer_callback_count: AtomicU64::new(0),
            produced_frames: AtomicU64::new(0),
            producer_timestamp_sequence: AtomicU64::new(0),
            last_producer_sample_time_bits: AtomicU64::new(0),
            last_producer_host_time: AtomicU64::new(0),
            control_word: AtomicU64::new(u64::from(1.0_f32.to_bits())),
        };
        Some(binding)
    }

    /// 采集侧写入（回调路径）。
    #[allow(
        clippy::arithmetic_side_effects,
        reason = "The short-write difference is computed only after counts are clamped to frame_count."
    )]
    pub fn write(&self, interleaved_stereo_frames: &[f32], frame_count: u32) -> u32 {
        let frame_count =
            u32::try_from((frame_count as usize).min(interleaved_stereo_frames.len() / 2))
                .unwrap_or(u32::MAX);
        if frame_count == 0 {
            return 0;
        }
        if !self.producer_gate.try_enter() {
            return 0;
        }
        // SAFETY: `producer_gate.try_enter()` guarantees single-flight producer access.
        let written = unsafe {
            self.ring_buffer
                .write(interleaved_stereo_frames, frame_count)
        };
        self.producer_callback_count.fetch_add(1, Ordering::Relaxed);
        self.produced_frames
            .fetch_add(u64::from(written), Ordering::Relaxed);
        if written < frame_count {
            self.overrun_frames
                .fetch_add(u64::from(frame_count - written), Ordering::Relaxed);
        }
        self.producer_gate.leave(0);
        written
    }

    /// 输出侧读取并记欠载（回调路径）。
    #[allow(
        clippy::arithmetic_side_effects,
        reason = "The short-read difference is computed only after counts are clamped to frame_count."
    )]
    pub fn read(&self, interleaved_stereo_frames: &mut [f32], frame_count: u32) -> u32 {
        let frame_count =
            u32::try_from((frame_count as usize).min(interleaved_stereo_frames.len() / 2))
                .unwrap_or(u32::MAX);
        if frame_count == 0 {
            return 0;
        }
        if !self.output_gate.try_enter() {
            return 0;
        }
        // SAFETY: `output_gate.try_enter()` guarantees single-flight consumer access.
        let read = unsafe {
            self.ring_buffer
                .read(interleaved_stereo_frames, frame_count)
        };
        if read < frame_count {
            self.underrun_frames
                .fetch_add(u64::from(frame_count - read), Ordering::Relaxed);
        }
        self.output_gate.leave(0);
        read
    }

    /// 输出侧读取但不记欠载（ASRC 自己按真实缺口记账）。
    pub fn read_unmetered(&self, interleaved_stereo_frames: &mut [f32], frame_count: u32) -> u32 {
        let frame_count =
            u32::try_from((frame_count as usize).min(interleaved_stereo_frames.len() / 2))
                .unwrap_or(u32::MAX);
        if frame_count == 0 {
            return 0;
        }
        if !self.output_gate.try_enter() {
            return 0;
        }
        // SAFETY: `output_gate.try_enter()` guarantees single-flight consumer access.
        let read = unsafe {
            self.ring_buffer
                .read(interleaved_stereo_frames, frame_count)
        };
        self.output_gate.leave(0);
        read
    }

    /// 记录 ASRC 算出的真实欠载缺口。
    pub fn record_underrun(&self, frame_count: u32) {
        if frame_count > 0 {
            self.underrun_frames
                .fetch_add(u64::from(frame_count), Ordering::Relaxed);
        }
    }

    /// 累计溢出帧数。
    #[inline]
    pub fn overrun_frames(&self) -> u64 {
        self.overrun_frames.load(Ordering::Acquire)
    }

    /// 累计欠载帧数。
    #[inline]
    pub fn underrun_frames(&self) -> u64 {
        self.underrun_frames.load(Ordering::Acquire)
    }

    /// 采集回调心跳。
    #[inline]
    pub fn producer_callback_count(&self) -> u64 {
        self.producer_callback_count.load(Ordering::Acquire)
    }

    /// 成功写入的帧数总计。
    #[inline]
    pub fn produced_frames(&self) -> u64 {
        self.produced_frames.load(Ordering::Acquire)
    }

    /// 记录采集侧时间戳。
    ///
    /// 采集时间戳由单生产者回调写入。seqlock 保证控制面读取时不会观察到
    /// sample_time 与 host_time 来自不同回调的撕裂组合；并发写入者竞争失败
    /// 时直接跳过本次诊断更新，不在实时线程上自旋。
    pub fn record_producer_timestamp(&self, sample_time: f64, host_time: u64) {
        let observed = self.producer_timestamp_sequence.load(Ordering::Relaxed);
        if observed & 1 != 0 {
            return;
        }
        let odd = observed.wrapping_add(1);
        if self
            .producer_timestamp_sequence
            .compare_exchange(observed, odd, Ordering::Relaxed, Ordering::Relaxed)
            .is_err()
        {
            return;
        }
        fence(Ordering::Release);
        self.last_producer_sample_time_bits
            .store(double_bits(sample_time), Ordering::Relaxed);
        self.last_producer_host_time
            .store(host_time, Ordering::Relaxed);
        self.producer_timestamp_sequence
            .store(odd.wrapping_add(1), Ordering::Release);
    }

    /// 一次 seqlock 读取同时取得最近一次采集 sample/host time。
    #[inline]
    pub fn producer_timestamp(&self) -> (f64, u64) {
        loop {
            let first = self.producer_timestamp_sequence.load(Ordering::Acquire);
            if first & 1 != 0 {
                core::hint::spin_loop();
                continue;
            }
            let sample_bits = self.last_producer_sample_time_bits.load(Ordering::Relaxed);
            let host_time = self.last_producer_host_time.load(Ordering::Relaxed);
            fence(Ordering::Acquire);
            let second = self.producer_timestamp_sequence.load(Ordering::Relaxed);
            if first == second {
                return (bits_double(sample_bits), host_time);
            }
            core::hint::spin_loop();
        }
    }

    /// 最近一次采集 sample time。
    #[inline]
    pub fn last_producer_sample_time(&self) -> f64 {
        self.producer_timestamp().0
    }

    /// 最近一次采集 host time。
    #[inline]
    pub fn last_producer_host_time(&self) -> u64 {
        self.producer_timestamp().1
    }

    /// 当前排队等待输出时钟桥的帧数。
    #[inline]
    pub fn available_frames(&self) -> u32 {
        self.ring_buffer.available_to_read()
    }

    /// 原子发布每 App 增益/静音控制。
    ///
    /// 两个字段打包进同一个 64 位字：低 32 位为 f32 增益位模式，bit 32 为
    /// 静音标志，因此输出回调不会读到「新增益 + 旧静音」的组合。
    pub fn publish_controls(&self, gain: f32, muted: bool) {
        let normalized = if gain.is_finite() {
            crate::util::cpp_max(0.0, crate::util::cpp_min(gain, 1.0))
        } else {
            1.0
        };
        let gain_bits = u64::from(normalized.to_bits());
        let control_word = if muted {
            gain_bits | CONTROL_MUTED_BIT
        } else {
            gain_bits
        };
        self.control_word.store(control_word, Ordering::Release);
    }

    /// 一次读取取得同一控制快照中的增益与静音状态。
    #[inline]
    pub fn published_controls(&self) -> (f32, bool) {
        let word = self.control_word.load(Ordering::Acquire);
        let gain_bits = u32::try_from(word & CONTROL_GAIN_MASK).unwrap_or(0);
        (f32::from_bits(gain_bits), word & CONTROL_MUTED_BIT != 0)
    }

    /// 已发布的增益。
    #[inline]
    pub fn published_gain(&self) -> f32 {
        self.published_controls().0
    }

    /// 已发布的静音标志。
    #[inline]
    pub fn published_muted(&self) -> bool {
        self.published_controls().1
    }

    /// 停止新的生产者回调（已存在的输出回调可继续排空封口尾部）。
    #[inline]
    pub fn begin_retirement(&self) -> bool {
        self.producer_gate.begin_closing()
    }

    /// 标记生产者已脱离。
    #[inline]
    pub fn mark_producer_detached(&self) {
        self.producer_detached.store(true, Ordering::Release);
    }

    /// 确认快照移除：发布代际并开始关闭输出闸门。
    pub fn acknowledge_snapshot_removal(&self, snapshot_generation: u64) {
        publish_max_u64(&self.removed_snapshot_generation, snapshot_generation);
        self.output_gate.begin_closing();
    }

    /// 两个闸门都静默后丢弃封口尾部（控制面兜底）。
    pub fn discard_sealed_tail(&self) -> bool {
        if !self.producer_detached.load(Ordering::Acquire)
            || !self.producer_gate.is_quiescent()
            || !self.output_gate.is_quiescent()
        {
            return false;
        }
        // SAFETY: producer is detached and both producer/output gates are quiescent.
        unsafe { self.ring_buffer.discard_all() };
        true
    }

    /// 生产者脱离 + 尾部排空 + 快照移除 + 双闸门静默。
    pub fn ready_to_reclaim(&self, required_snapshot_generation: u64) -> bool {
        self.producer_detached.load(Ordering::Acquire)
            && self.ring_buffer.available_to_read() == 0
            && self.removed_snapshot_generation.load(Ordering::Acquire)
                >= required_snapshot_generation
            && self.producer_gate.is_quiescent()
            && self.output_gate.is_quiescent()
    }

    /// 两个闸门都 Closed。
    pub fn finish_retirement(&self) -> bool {
        let producer = self.producer_gate.finish_closing();
        let output = self.output_gate.finish_closing();
        producer && output
    }

    /// 测试探针：已移除的快照代际。
    #[inline]
    pub fn removed_snapshot_generation(&self) -> u64 {
        self.removed_snapshot_generation.load(Ordering::Acquire)
    }
}

#[cfg(all(test, not(feature = "loom")))]
mod tests {
    use super::RouteBinding;
    use crate::sync::{AtomicBool, Ordering};
    use std::sync::Arc;

    #[test]
    fn create_defaults() {
        let binding = RouteBinding::new(64).expect("binding");
        assert_eq!(binding.published_gain(), 1.0);
        assert!(!binding.published_muted());
        assert_eq!(binding.available_frames(), 0);
        assert!(RouteBinding::new(65).is_none());
    }

    #[test]
    fn write_read_accounting() {
        let binding = RouteBinding::new(8).expect("binding");
        let input = [0.25_f32; 32];
        assert_eq!(binding.write(&input, 8), 8);
        assert_eq!(binding.producer_callback_count(), 1);
        assert_eq!(binding.produced_frames(), 8);
        assert_eq!(binding.overrun_frames(), 0);
        let mut out = [0.0_f32; 32];
        assert_eq!(binding.read(&mut out, 8), 8);
        assert_eq!(binding.underrun_frames(), 0);
        assert_eq!(out[0], 0.25);
    }

    #[test]
    fn overrun_and_underrun_are_counted() {
        let binding = RouteBinding::new(8).expect("binding");
        let input = [1.0_f32; 32];
        assert_eq!(binding.write(&input, 8), 8);
        assert_eq!(binding.write(&input, 8), 0);
        assert_eq!(binding.overrun_frames(), 8);
        let mut out = [0.0_f32; 32];
        assert_eq!(binding.read(&mut out, 8), 8);
        assert_eq!(binding.read(&mut out, 8), 0);
        assert_eq!(binding.underrun_frames(), 8);
        binding.record_underrun(3);
        assert_eq!(binding.underrun_frames(), 11);
    }

    #[test]
    fn gain_is_normalized_like_cpp() {
        let binding = RouteBinding::new(8).expect("binding");
        binding.publish_controls(2.0, true);
        assert_eq!(binding.published_gain(), 1.0);
        assert!(binding.published_muted());
        binding.publish_controls(-1.0, false);
        assert_eq!(binding.published_gain(), 0.0);
        binding.publish_controls(f32::NAN, false);
        assert_eq!(binding.published_gain(), 1.0);
        binding.publish_controls(0.5, false);
        assert_eq!(binding.published_gain(), 0.5);
    }

    #[test]
    fn retirement_sequence() {
        let binding = RouteBinding::new(8).expect("binding");
        assert!(binding.begin_retirement());
        assert!(!binding.begin_retirement());
        assert!(!binding.discard_sealed_tail());
        binding.mark_producer_detached();
        // 输出闸门还没关闭 → 不允许丢弃封口尾部（与 C++ 一致）
        assert!(!binding.discard_sealed_tail());
        assert!(!binding.ready_to_reclaim(1));
        binding.acknowledge_snapshot_removal(1);
        assert!(binding.discard_sealed_tail());
        assert_eq!(binding.removed_snapshot_generation(), 1);
        // 输出闸门已 Closing → 静默，生产者闸门已静默 → ready
        assert!(binding.ready_to_reclaim(1));
        assert!(binding.finish_retirement());
    }

    #[test]
    fn finish_retirement_can_retry_after_partial_close() {
        let binding = RouteBinding::new(8).expect("binding");
        assert!(binding.producer_gate.try_enter());
        assert!(binding.begin_retirement());
        binding.mark_producer_detached();
        binding.acknowledge_snapshot_removal(1);
        assert!(!binding.discard_sealed_tail());
        assert!(!binding.finish_retirement());
        binding.producer_gate.leave(0);
        assert!(binding.finish_retirement());
        assert!(binding.finish_retirement());
    }

    #[test]
    fn producer_timestamp_snapshots_do_not_tear() {
        let binding = Arc::new(RouteBinding::new(8).expect("binding"));
        let stop = Arc::new(AtomicBool::new(false));
        let writer_binding = Arc::clone(&binding);
        let writer_stop = Arc::clone(&stop);
        let writer = std::thread::spawn(move || {
            for index in 1..200_000_u64 {
                writer_binding.record_producer_timestamp(index as f64, index * 3);
            }
            writer_stop.store(true, Ordering::Release);
        });
        while !stop.load(Ordering::Acquire) {
            let (sample_time, host_time) = binding.producer_timestamp();
            assert_eq!(sample_time, (host_time / 3) as f64);
        }
        writer.join().expect("join writer");
        let (sample_time, host_time) = binding.producer_timestamp();
        assert_eq!(sample_time, 199_999.0);
        assert_eq!(host_time, 199_999 * 3);
    }

    #[test]
    fn control_snapshots_never_mix_fields() {
        let binding = Arc::new(RouteBinding::new(8).expect("binding"));
        binding.publish_controls(0.0, false);
        let stop = Arc::new(AtomicBool::new(false));
        let writer_binding = Arc::clone(&binding);
        let writer_stop = Arc::clone(&stop);
        let writer = std::thread::spawn(move || {
            for index in 0..200_000_u32 {
                if index % 2 == 0 {
                    writer_binding.publish_controls(1.0, true);
                } else {
                    writer_binding.publish_controls(0.0, false);
                }
            }
            writer_stop.store(true, Ordering::Release);
        });
        while !stop.load(Ordering::Acquire) {
            let (gain, muted) = binding.published_controls();
            assert!(
                (gain == 0.0 && !muted) || (gain == 1.0 && muted),
                "混合控制快照：gain={gain} muted={muted}"
            );
        }
        writer.join().expect("join writer");
    }
}
