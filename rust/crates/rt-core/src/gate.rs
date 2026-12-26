//! `RealtimeCallbackGate`（C++ 180 行 / 10 个导出函数）。
//!
//! 单飞准入。`word` 的低 62 位是已准入的回调计数，高 2 位是状态
//! （Open/Closing/Closed/Replacing）。内存序与 C++ 逐条对照，A 档对拍。

use crate::sync::{publish_max_u64, AtomicU64, Ordering};

const COUNT_MASK: u64 = (1_u64 << 62) - 1;
const STATE_MASK: u64 = !COUNT_MASK;
const OPEN: u64 = 0_u64 << 62;
const CLOSING: u64 = 1_u64 << 62;
const CLOSED: u64 = 2_u64 << 62;
const REPLACING: u64 = 3_u64 << 62;

#[inline]
fn state_of(word: u64) -> u64 {
    word & STATE_MASK
}

#[inline]
fn count_of(word: u64) -> u64 {
    word & COUNT_MASK
}

/// 单飞回调闸门。
pub struct CallbackGate {
    word: AtomicU64,
    last_ack_generation: AtomicU64,
}

impl Default for CallbackGate {
    fn default() -> Self {
        Self::new()
    }
}

impl CallbackGate {
    /// 新建闸门，状态 Open、计数 0。
    #[inline]
    pub fn new() -> Self {
        Self {
            word: AtomicU64::new(OPEN),
            last_ack_generation: AtomicU64::new(0),
        }
    }

    /// 尝试准入。第二个并发回调被拒绝。
    pub fn try_enter(&self) -> bool {
        let mut observed = self.word.load(Ordering::Acquire);
        while state_of(observed) == OPEN {
            let count = count_of(observed);
            if count != 0 {
                return false;
            }
            match self.word.compare_exchange_weak(
                observed,
                OPEN | 1,
                Ordering::AcqRel,
                Ordering::Acquire,
            ) {
                Ok(_) => return true,
                Err(actual) => observed = actual,
            }
        }
        false
    }

    /// Whether new leases may still be admitted.
    #[inline]
    pub fn is_open(&self) -> bool {
        state_of(self.word.load(Ordering::Acquire)) == OPEN
    }

    /// Whether the gate has permanently reached `Closed`.
    #[inline]
    pub fn is_closed(&self) -> bool {
        state_of(self.word.load(Ordering::Acquire)) == CLOSED
    }

    /// Enters the transient `Replacing` state used by hot-swaps so concurrent
    /// permanent shutdown (`close_and_wait`) cannot steal quiescence.
    pub fn begin_replacing(&self) -> bool {
        let mut observed = self.word.load(Ordering::Acquire);
        while state_of(observed) == OPEN {
            match self.word.compare_exchange_weak(
                observed,
                REPLACING | count_of(observed),
                Ordering::AcqRel,
                Ordering::Acquire,
            ) {
                Ok(_) => return true,
                Err(actual) => observed = actual,
            }
        }
        false
    }

    /// `Replacing` 且计数为 0。
    #[inline]
    pub fn is_replacing_quiescent(&self) -> bool {
        self.word.load(Ordering::Acquire) == REPLACING
    }

    /// Reopens a temporarily closed/replacing gate after a control-plane operation.
    ///
    /// Returns `false` if the gate is permanently `Closed` and refuses to
    /// resurrect it. An admitted lease may still be draining after a timed-out
    /// replacement; its count is preserved so new callbacks remain excluded
    /// until it leaves.
    pub fn reopen(&self) -> bool {
        let mut observed = self.word.load(Ordering::Acquire);
        loop {
            let state = state_of(observed);
            if state == OPEN {
                return true;
            }
            if state == CLOSED {
                return false;
            }
            match self.word.compare_exchange_weak(
                observed,
                OPEN | count_of(observed),
                Ordering::Release,
                Ordering::Acquire,
            ) {
                Ok(_) => return true,
                Err(actual) => observed = actual,
            }
        }
    }

    /// 离开闸门，并发布代际确认。
    #[allow(
        clippy::arithmetic_side_effects,
        reason = "The packed count is decremented only after a nonzero count check."
    )]
    pub fn leave(&self, generation_ack: u64) {
        let mut observed = self.word.load(Ordering::Acquire);
        loop {
            let count = count_of(observed);
            if count == 0 {
                return;
            }
            publish_max_u64(&self.last_ack_generation, generation_ack);
            match self.word.compare_exchange_weak(
                observed,
                state_of(observed) | (count - 1),
                Ordering::Release,
                Ordering::Acquire,
            ) {
                Ok(_) => return,
                Err(actual) => observed = actual,
            }
        }
    }

    /// 开始关闭。返回是否由本调用完成 Open → Closing 迁移。
    pub fn begin_closing(&self) -> bool {
        let mut observed = self.word.load(Ordering::Acquire);
        while state_of(observed) == OPEN {
            match self.word.compare_exchange_weak(
                observed,
                CLOSING | count_of(observed),
                Ordering::AcqRel,
                Ordering::Acquire,
            ) {
                Ok(_) => return true,
                Err(actual) => observed = actual,
            }
        }
        false
    }

    /// Closing 且计数为 0。
    #[inline]
    pub fn is_quiescent(&self) -> bool {
        let observed = self.word.load(Ordering::Acquire);
        state_of(observed) == CLOSING && count_of(observed) == 0
    }

    /// Closing + 计数 0 → Closed；已 Closed 时幂等返回 true。
    #[inline]
    pub fn finish_closing(&self) -> bool {
        let observed = self.word.load(Ordering::Acquire);
        if state_of(observed) == CLOSED {
            return true;
        }
        if observed != CLOSING {
            return false;
        }
        match self
            .word
            .compare_exchange(CLOSING, CLOSED, Ordering::AcqRel, Ordering::Acquire)
        {
            Ok(_) => true,
            Err(actual) => state_of(actual) == CLOSED,
        }
    }

    /// 关闭并等待已准入回调离开。返回后不再可能有回调触碰闸门状态。
    pub fn close_and_wait(&self) -> bool {
        self.wait_for_close(None)
    }

    /// 有限等待关闭闸门。超时后闸门仍保持 Closing，调用方可稍后重试。
    pub fn close_and_wait_timeout(&self, timeout: std::time::Duration) -> bool {
        self.wait_for_close(Some(timeout))
    }

    fn wait_for_close(&self, timeout: Option<std::time::Duration>) -> bool {
        let started = timeout.map(|_| std::time::Instant::now());
        loop {
            let observed = self.word.load(Ordering::Acquire);
            let state = state_of(observed);
            if state == CLOSED {
                return true;
            }
            if state == OPEN {
                if self.begin_closing() {
                    continue;
                }
            } else if state == CLOSING
                && count_of(observed) == 0
                && self
                    .word
                    .compare_exchange(CLOSING, CLOSED, Ordering::AcqRel, Ordering::Acquire)
                    .is_ok()
            {
                return true;
            }
            if let (Some(started_at), Some(limit)) = (started, timeout) {
                if started_at.elapsed() >= limit {
                    return false;
                }
            }
            std::thread::yield_now();
        }
    }

    /// 单飞生命周期证明：闸门空闲且已确认代际。
    #[inline]
    pub fn has_idle_acknowledgement(&self, generation: u64) -> bool {
        if generation == 0 {
            return false;
        }
        // Read `last_ack_generation` before `word`: `leave()` publishes the
        // generation before decrementing `count`, so observing the generation
        // first and then `count == 0` guarantees the matching `leave()` finished.
        if self.last_ack_generation.load(Ordering::Acquire) < generation {
            return false;
        }
        count_of(self.word.load(Ordering::Acquire)) == 0
    }

    /// 已确认的最大代际。
    #[inline]
    pub fn last_ack_generation(&self) -> u64 {
        self.last_ack_generation.load(Ordering::Acquire)
    }
}

#[cfg(all(test, feature = "loom"))]
mod loom_tests {
    use super::CallbackGate;
    use loom::sync::Arc;
    use loom::thread;

    #[test]
    fn loom_single_flight_admission() {
        loom::model(|| {
            let gate = Arc::new(CallbackGate::new());
            let worker_gate = Arc::clone(&gate);
            let worker = thread::spawn(move || worker_gate.try_enter());
            let main_entered = gate.try_enter();
            let worker_entered = worker.join().unwrap();
            // 单飞：最多一个准入者。
            assert!(!(main_entered && worker_entered));
            if main_entered {
                gate.leave(7);
            }
            if worker_entered {
                gate.leave(7);
            }
        });
    }
}

#[cfg(all(test, not(feature = "loom")))]
mod tests {
    use super::CallbackGate;

    #[test]
    fn enter_leave_cycles() {
        let gate = CallbackGate::new();
        assert!(gate.try_enter());
        assert!(!gate.try_enter());
        gate.leave(11);
        assert!(gate.try_enter());
        assert_eq!(gate.last_ack_generation(), 11);
        gate.leave(3); // 不回退
        assert_eq!(gate.last_ack_generation(), 11);
        gate.leave(0);
        assert!(gate.has_idle_acknowledgement(11));
        assert!(!gate.has_idle_acknowledgement(12));
        assert!(gate.begin_closing());
        assert!(gate.close_and_wait());
        assert!(gate.has_idle_acknowledgement(11));
    }

    #[test]
    fn closing_rejects_and_finishes() {
        let gate = CallbackGate::new();
        assert!(gate.begin_closing());
        assert!(!gate.try_enter());
        assert!(gate.is_quiescent());
        assert!(gate.finish_closing());
        assert!(gate.finish_closing());
        assert!(!gate.begin_closing());
        assert!(!gate.is_quiescent());
        assert!(gate.close_and_wait());
    }

    #[test]
    fn close_and_wait_waits_for_lease() {
        let gate = std::sync::Arc::new(CallbackGate::new());
        assert!(gate.try_enter());
        let (started_tx, started_rx) = std::sync::mpsc::channel();
        let (done_tx, done_rx) = std::sync::mpsc::channel();
        let closer = std::thread::spawn({
            let gate = std::sync::Arc::clone(&gate);
            move || {
                started_tx.send(()).expect("signal close start");
                let closed = gate.close_and_wait();
                done_tx.send(closed).expect("signal close result");
            }
        });
        started_rx.recv().expect("close started");
        let close_deadline = std::time::Instant::now() + std::time::Duration::from_secs(1);
        while gate.is_open() {
            assert!(
                std::time::Instant::now() < close_deadline,
                "closer did not enter Closing before the deadline"
            );
            std::thread::yield_now();
        }
        assert!(matches!(
            done_rx.try_recv(),
            Err(std::sync::mpsc::TryRecvError::Empty)
        ));
        gate.leave(5);
        assert!(done_rx.recv().expect("close completed"));
        closer.join().expect("join closer");
    }

    #[test]
    fn reopen_refuses_closed_and_replacing_is_exclusive() {
        let gate = CallbackGate::new();
        assert!(gate.begin_replacing());
        assert!(!gate.try_enter());
        assert!(gate.is_replacing_quiescent());
        assert!(gate.reopen());
        assert!(gate.is_open());

        assert!(gate.close_and_wait());
        assert!(gate.is_closed());
        assert!(!gate.reopen());
        assert!(gate.is_closed());
        assert!(!gate.begin_replacing());
        assert!(!gate.try_enter());
    }
}
