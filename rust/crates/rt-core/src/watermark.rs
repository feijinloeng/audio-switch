//! 填充统计与渲染计时探针（Phase 6 T6.1 拆分出来的 `watermark` 模块）。
//!
//! 全部是单调原子量：回调只做原子递增 / min-max 发布，控制面读。
//! 整型值必须 A 档严格相等（§5.4）。

pub use crate::sync::{publish_max_u32, publish_max_u64};
use crate::sync::{AtomicU32, AtomicU64, Ordering};

/// 填充水印与渲染健康探针。
pub struct WatermarkStats {
    render_callback_count: AtomicU64,
    maximum_render_ticks: AtomicU64,
    last_render_host_ticks: AtomicU64,
    maximum_callback_frames_seen: AtomicU32,
    low_watermark_event_count: AtomicU64,
    recovery_event_count: AtomicU64,
    partial_underrun_frames: AtomicU64,
    minimum_effective_fill_frames: AtomicU32,
    maximum_effective_fill_frames: AtomicU32,
}

impl Default for WatermarkStats {
    fn default() -> Self {
        Self::new()
    }
}

impl WatermarkStats {
    /// 全零初始化（最小填充 = `u32::MAX` 哨兵）。
    pub fn new() -> Self {
        Self {
            render_callback_count: AtomicU64::new(0),
            maximum_render_ticks: AtomicU64::new(0),
            last_render_host_ticks: AtomicU64::new(0),
            maximum_callback_frames_seen: AtomicU32::new(0),
            low_watermark_event_count: AtomicU64::new(0),
            recovery_event_count: AtomicU64::new(0),
            partial_underrun_frames: AtomicU64::new(0),
            minimum_effective_fill_frames: AtomicU32::new(u32::MAX),
            maximum_effective_fill_frames: AtomicU32::new(0),
        }
    }

    /// 清空全部探针（离线 priming 后调用，不能污染心跳）。
    pub fn reset(&self) {
        self.render_callback_count.store(0, Ordering::Relaxed);
        self.maximum_render_ticks.store(0, Ordering::Relaxed);
        self.last_render_host_ticks.store(0, Ordering::Relaxed);
        self.maximum_callback_frames_seen
            .store(0, Ordering::Relaxed);
        self.low_watermark_event_count.store(0, Ordering::Relaxed);
        self.recovery_event_count.store(0, Ordering::Relaxed);
        self.partial_underrun_frames.store(0, Ordering::Relaxed);
        self.minimum_effective_fill_frames
            .store(u32::MAX, Ordering::Relaxed);
        self.maximum_effective_fill_frames
            .store(0, Ordering::Relaxed);
    }

    /// 发布填充极值。
    pub fn observe_fill(&self, fill: u32) {
        publish_min_u32(&self.minimum_effective_fill_frames, fill);
        publish_max_u32(&self.maximum_effective_fill_frames, fill);
    }

    /// 低水印事件 +1。
    pub fn record_low_watermark(&self) {
        self.low_watermark_event_count
            .fetch_add(1, Ordering::Relaxed);
    }

    /// 恢复事件 +1。
    pub fn record_recovery(&self) {
        self.recovery_event_count.fetch_add(1, Ordering::Relaxed);
    }

    /// 部分欠载帧数累加。
    pub fn record_partial_underrun(&self, frames: u32) {
        self.partial_underrun_frames
            .fetch_add(u64::from(frames), Ordering::Relaxed);
    }

    /// 记录一次成功渲染的计时。
    pub fn record_render(&self, started_at: u64, finished_at: u64, frame_count: u32) {
        self.render_callback_count.fetch_add(1, Ordering::Relaxed);
        self.last_render_host_ticks
            .store(started_at, Ordering::Release);
        publish_max_u32(&self.maximum_callback_frames_seen, frame_count);
        publish_max_u64(
            &self.maximum_render_ticks,
            finished_at.saturating_sub(started_at),
        );
    }

    /// 回调计数。
    #[inline]
    pub fn render_callback_count(&self) -> u64 {
        self.render_callback_count.load(Ordering::Acquire)
    }

    /// 最大单次渲染 tick。
    #[inline]
    pub fn maximum_render_ticks(&self) -> u64 {
        self.maximum_render_ticks.load(Ordering::Acquire)
    }

    /// 最近一次渲染起始 tick。
    #[inline]
    pub fn last_render_host_ticks(&self) -> u64 {
        self.last_render_host_ticks.load(Ordering::Acquire)
    }

    /// 见过的最大回调帧数。
    #[inline]
    pub fn maximum_callback_frames(&self) -> u32 {
        self.maximum_callback_frames_seen.load(Ordering::Acquire)
    }

    /// 低水印事件数。
    #[inline]
    pub fn low_watermark_event_count(&self) -> u64 {
        self.low_watermark_event_count.load(Ordering::Acquire)
    }

    /// 恢复事件数。
    #[inline]
    pub fn recovery_event_count(&self) -> u64 {
        self.recovery_event_count.load(Ordering::Acquire)
    }

    /// 部分欠载帧数。
    #[inline]
    pub fn partial_underrun_frames(&self) -> u64 {
        self.partial_underrun_frames.load(Ordering::Acquire)
    }

    /// 最小有效填充（未观测到任何回调时返回 0，与 C++ 对齐）。
    #[inline]
    pub fn minimum_effective_fill_frames(&self) -> u32 {
        let frames = self.minimum_effective_fill_frames.load(Ordering::Acquire);
        if frames == u32::MAX {
            0
        } else {
            frames
        }
    }

    /// 最大有效填充。
    #[inline]
    pub fn maximum_effective_fill_frames(&self) -> u32 {
        self.maximum_effective_fill_frames.load(Ordering::Acquire)
    }
}

/// 单调发布 `candidate` 作为新的最小值。
pub fn publish_min_u32(target: &AtomicU32, candidate: u32) {
    let mut observed = target.load(Ordering::Relaxed);
    while observed > candidate {
        match target.compare_exchange_weak(
            observed,
            candidate,
            Ordering::Release,
            Ordering::Relaxed,
        ) {
            Ok(_) => return,
            Err(actual) => observed = actual,
        }
    }
}
