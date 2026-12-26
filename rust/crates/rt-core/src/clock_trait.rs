//! 单调时钟注入（§5.5）。
//!
//! C++ 在 `DeviceRenderSession.cpp:472,531` 直接调用 `mach_absolute_time()`。
//! rt-core 不允许出现 Apple 依赖，因此定义 trait；rt-ffi 注入
//! `mach_absolute_time`，测试注入可控假时钟，使 `maximum_render_ticks` /
//! `last_render_host_ticks` 可确定性对拍。

use crate::sync::{AtomicU64, AtomicUsize, Ordering};

/// 单调递增的 tick 源。
pub trait MonotonicClock {
    /// 当前 tick。必须是单调不减的。
    fn now_ticks(&self) -> u64;
}

/// 永远返回 0 的时钟：用于纯算法对拍（此时 tick 探针不参与判定）。
#[derive(Debug, Default, Clone, Copy)]
pub struct ZeroClock;

impl MonotonicClock for ZeroClock {
    #[inline]
    fn now_ticks(&self) -> u64 {
        0
    }
}

/// 逐次增加固定步长的假时钟：让 tick 探针可确定性对拍。
#[derive(Debug)]
pub struct SteppingClock {
    step: u64,
    current: AtomicU64,
}

impl SteppingClock {
    /// 每次读取前进 `step` 个 tick。
    pub fn new(step: u64) -> Self {
        Self {
            step,
            current: AtomicU64::new(0),
        }
    }
}

impl MonotonicClock for SteppingClock {
    #[inline]
    fn now_ticks(&self) -> u64 {
        self.current.fetch_add(self.step, Ordering::Relaxed)
    }
}

/// 按预设序列返回 tick 的脚本时钟（超出序列后返回最后一个值）。
#[derive(Debug)]
pub struct ScriptedClock {
    ticks: Vec<u64>,
    cursor: AtomicUsize,
}

impl ScriptedClock {
    /// 用一串 tick 构造。
    pub fn new(ticks: Vec<u64>) -> Self {
        Self {
            ticks,
            cursor: AtomicUsize::new(0),
        }
    }
}

impl MonotonicClock for ScriptedClock {
    #[inline]
    fn now_ticks(&self) -> u64 {
        let index = self.cursor.fetch_add(1, Ordering::Relaxed);
        let count = self.ticks.len();
        if count == 0 {
            return 0;
        }
        let index = if index >= count {
            count.saturating_sub(1)
        } else {
            index
        };
        self.ticks.get(index).copied().unwrap_or(0)
    }
}

#[cfg(all(test, not(feature = "loom")))]
mod tests {
    use super::*;

    #[test]
    fn stepping_clock_increases() {
        let clock = SteppingClock::new(5);
        assert_eq!(clock.now_ticks(), 0);
        assert_eq!(clock.now_ticks(), 5);
        assert_eq!(clock.now_ticks(), 10);
    }

    #[test]
    fn scripted_clock_sticks_at_last() {
        let clock = ScriptedClock::new(vec![1, 2, 3]);
        assert_eq!(clock.now_ticks(), 1);
        assert_eq!(clock.now_ticks(), 2);
        assert_eq!(clock.now_ticks(), 3);
        assert_eq!(clock.now_ticks(), 3);
    }
}
