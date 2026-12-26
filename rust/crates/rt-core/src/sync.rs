//! 原子量抽象层。
//!
//! 生产构建直接用 `core::sync::atomic`；`--features loom` 时替换为 loom 版，
//! 以便对 `ring` / `gate` 做模型检验（§5.3 并发正确性）。
//! 这是全仓唯一允许选择原子实现的文件，其余模块只 `use crate::sync::*`。

#[cfg(not(feature = "loom"))]
pub use core::sync::atomic::{
    fence, AtomicBool, AtomicPtr, AtomicU32, AtomicU64, AtomicUsize, Ordering,
};

#[cfg(feature = "loom")]
pub use loom::sync::atomic::{
    fence, AtomicBool, AtomicPtr, AtomicU32, AtomicU64, AtomicUsize, Ordering,
};

/// 单调发布 `candidate` 作为新的最大值。
#[inline]
pub fn publish_max_u32(target: &AtomicU32, candidate: u32) {
    let mut observed = target.load(Ordering::Relaxed);
    while observed < candidate {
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

/// 单调发布 `candidate` 作为新的最大值（u64）。
#[inline]
pub fn publish_max_u64(target: &AtomicU64, candidate: u64) {
    let mut observed = target.load(Ordering::Relaxed);
    while observed < candidate {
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
