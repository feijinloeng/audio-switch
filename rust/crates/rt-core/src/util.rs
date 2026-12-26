//! 分配辅助。所有控制面分配都必须显式处理失败（R10：C++ 用
//! `new (std::nothrow)`，Rust 默认 OOM 会 abort，行为必须对齐）。

use std::alloc::{alloc, Layout};

/// Fallibly allocate one owned value without invoking the global OOM handler.
pub fn try_box<T>(value: T) -> Option<Box<T>> {
    let layout = Layout::new::<T>();
    if layout.size() == 0 {
        return Some(Box::new(value));
    }
    // SAFETY: `layout` is the exact layout for `T`; ownership is initialized
    // below and returned as a Box using that same layout.
    let pointer = unsafe { alloc(layout).cast::<T>() };
    if pointer.is_null() {
        return None;
    }
    // SAFETY: the allocation is valid and uniquely owned by this function.
    unsafe { pointer.write(value) };
    // SAFETY: `pointer` was allocated for exactly one `T` above.
    Some(unsafe { Box::from_raw(pointer) })
}

/// 分配 `len` 个零初始化 f32，任何失败返回 `None`（不 panic、不 abort）。
#[inline]
pub fn try_zeroed_f32(len: usize) -> Option<Vec<f32>> {
    let mut buffer: Vec<f32> = Vec::new();
    if buffer.try_reserve_exact(len).is_err() {
        return None;
    }
    buffer.resize(len, 0.0);
    Some(buffer)
}

/// 分配 `len` 个零初始化 u8。
#[inline]
pub fn try_zeroed_u8(len: usize) -> Option<Vec<u8>> {
    let mut buffer: Vec<u8> = Vec::new();
    if buffer.try_reserve_exact(len).is_err() {
        return None;
    }
    buffer.resize(len, 0);
    Some(buffer)
}

/// C++ `std::min` 的逐位等价写法（不做 NaN 重排）。
#[inline]
pub fn cpp_min<T: PartialOrd>(a: T, b: T) -> T {
    if b < a {
        b
    } else {
        a
    }
}

/// C++ `std::max` 的逐位等价写法。
#[inline]
pub fn cpp_max<T: PartialOrd>(a: T, b: T) -> T {
    if a < b {
        b
    } else {
        a
    }
}

/// C++ `std::clamp`（libc++ 语义：先比下界，再比上界）。
#[inline]
pub fn cpp_clamp<T: PartialOrd>(value: T, low: T, high: T) -> T {
    if value < low {
        low
    } else if high < value {
        high
    } else {
        value
    }
}
