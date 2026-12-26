//! 音频切换 · 实时 DSP 核心。
//!
//! 不变量（对应 docs/rust-migration-plan.md §1.2 / §5）：
//! * I1 ABI：107 个稳定 `ypq_*` 导出符号签名不变（rt-ffi 提供）。
//! * I3 实时安全：回调路径零分配、零锁、零日志、零阻塞、零 panic。
//! * 所有 `*_create` 走 `checked_mul` + `try_reserve_exact`，失败返回 `None`。
//!
//! 模块拓扑（自底向上，逐层只依赖左侧）：
//! `sync` → `util` → `libm_compat` → `clock_trait` → `watermark`
//! → `ring`/`gate`/`mix`/`limit`/`clock` → `binding` → `asrc` → `fanout` → `session`。

#![deny(unsafe_op_in_unsafe_fn)]
#![cfg_attr(
    test,
    allow(
        clippy::expect_used,
        clippy::unwrap_used,
        clippy::indexing_slicing,
        clippy::panic
    )
)]
#![warn(missing_docs)]

pub mod asrc;
pub mod binding;
pub mod clock;
pub mod clock_trait;
pub mod fanout;
pub mod gate;
pub mod libm_compat;
pub mod limit;
pub mod mix;
pub mod ring;
pub mod session;
pub mod sync;
pub mod util;
pub mod watermark;

/// §5.2.4：跨 C ABI 的 Apple 结构体统一从 objc2-core-audio-types 引入。
pub use objc2_core_audio_types as core_audio_types;
