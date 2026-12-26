//! `DeviceRenderSession` + `DeviceRenderHost`（C++ 920 行 / 39 个导出函数）。
//!
//! 渲染顺序（`docs/session-render-order.md`）：
//! `ASRC → mix → bus limiter → device delay`，一位都不能错。
//!
//! 所有权（Spike 3 / M3 / R4）：
//! * `DeviceRenderHost` 复用 `CallbackGate`：单飞准入，替换时先关 gate、
//!   等计数归零、再 swap、再开 gate。**禁止 `*const` → `&mut`**。
//! * `replace`：同步自旋等 quiescence → 交换会话 → `retain_unchanged_route_state`
//!   → 当场销毁旧会话。
//! * 所有 `const *` getter 都只做原子读，因此在本实现里**不需要 const_cast**。

use crate::asrc::AdaptiveAsrc;
use crate::binding::RouteBinding;
use crate::clock::ClockBridge;
use crate::clock_trait::MonotonicClock;
use crate::gate::CallbackGate;
use crate::limit::BusLimiter;
use crate::mix::mix_unity;
use crate::sync::{fence, AtomicPtr, AtomicU32, AtomicU64, Ordering as AtomicOrdering};
use crate::util::{cpp_max, cpp_min};
use crate::watermark::WatermarkStats;

const CHANNELS: usize = 2;
/// 增益斜坡系数（`DeviceRenderSession.cpp:167`）。
const GAIN_RAMP_COEFFICIENT: f32 = 0.0007;

/// 单条路由的渲染状态。
pub struct RouteState {
    binding: *mut RouteBinding,
    asrc: AdaptiveAsrc,
    clock: ClockBridge,
    scratch: Vec<f32>,
    has_reached_pre_roll: bool,
    recovering: bool,
    current_gain: f32,
    last_output_left: f32,
    last_output_right: f32,
}

// SAFETY: `binding` 是控制面持有的 RouteBinding 裸指针，其生命周期契约
// 由快照代际确认（acknowledge / ready_to_reclaim）保证。
unsafe impl Send for RouteState {}

impl RouteState {
    #[inline]
    fn binding(&self) -> &RouteBinding {
        // SAFETY: 见 `unsafe impl Send` 的说明；调用方保证会话存活期内
        // binding 未被回收（I: 快照代际确认协议）。
        unsafe { &*self.binding }
    }
}

#[inline]
#[allow(
    clippy::arithmetic_side_effects,
    reason = "The sum of two u32 frame counters is represented in u64 before it is clamped back to u32."
)]
fn effective_fill(route: &RouteState) -> u32 {
    let total =
        u64::from(route.binding().available_frames()) + u64::from(route.asrc.pending_frames());
    u32::try_from(cpp_min(total, u64::from(u32::MAX))).unwrap_or(u32::MAX)
}

fn apply_binding_controls(route: &mut RouteState, frame_count: u32) {
    let binding = route.binding();
    let (published_gain, muted) = binding.published_controls();
    let target_gain = if muted { 0.0 } else { published_gain };
    let sample_count = (frame_count as usize).saturating_mul(CHANNELS);
    let Some(scratch) = route.scratch.get_mut(..sample_count) else {
        return;
    };
    let mut gain = route.current_gain;
    for sample in scratch.iter_mut() {
        gain += (target_gain - gain) * GAIN_RAMP_COEFFICIENT;
        gain = crate::libm_compat::flush_subnormal(gain);
        *sample *= gain;
    }
    route.current_gain = gain;
}

fn remember_silence(route: &mut RouteState) {
    route.last_output_left = 0.0;
    route.last_output_right = 0.0;
}

#[allow(
    clippy::arithmetic_side_effects,
    reason = "produced is capped at frame_count and each stereo index is checked against the scratch slice."
)]
fn ramp_starvation_tail(route: &mut RouteState, produced: u32, frame_count: u32) {
    if produced >= frame_count {
        return;
    }
    let mut left = route.last_output_left;
    let mut right = route.last_output_right;
    if produced > 0 {
        let last_produced = ((produced - 1) as usize).saturating_mul(CHANNELS);
        if let (Some(l), Some(r)) = (
            route.scratch.get(last_produced),
            route.scratch.get(last_produced + 1),
        ) {
            left = *l;
            right = *r;
        }
    }
    let tail_frames = frame_count - produced;
    for frame in 0..tail_frames {
        let gain = 1.0 - ((frame + 1) as f32 / tail_frames as f32);
        let sample = ((produced + frame) as usize).saturating_mul(CHANNELS);
        if let Some(slot) = route.scratch.get_mut(sample) {
            *slot = left * gain;
        }
        if let Some(slot) = route.scratch.get_mut(sample + 1) {
            *slot = right * gain;
        }
    }
}

fn begin_starvation_recovery(route: &mut RouteState) {
    if route.has_reached_pre_roll {
        route.asrc.reset();
        route.clock.reset();
        route.current_gain = 0.0;
    }
    route.has_reached_pre_roll = false;
    route.recovering = true;
}

/// 一个物理输出设备的不可变渲染快照。
pub struct DeviceRenderSession {
    binding_capacity_frames: u32,
    max_callback_frames: u32,
    target_nominal_rate: f64,
    pre_roll_frames: u32,
    target_fill_frames: u32,
    low_frames: u32,
    high_frames: u32,
    bus_limiter: BusLimiter,
    routes: Vec<RouteState>,
    sources: Vec<*const f32>,
    delay_history: Vec<f32>,
    delay_prime_scratch: Vec<f32>,
    delay_capacity_frames: u32,
    maximum_delay_frames: u32,
    delay_transition_frames: u32,
    delay_write_frame: u64,
    delay_history_frames: u32,
    current_delay_frames: u32,
    transition_from_delay_frames: u32,
    transition_to_delay_frames: u32,
    transition_position: u32,
    delay_transition_active: bool,
    target_delay_frames: AtomicU32,
    published_delay_frames: AtomicU32,
    stats: WatermarkStats,
    clock: Box<dyn MonotonicClock + Send + Sync>,
}

// SAFETY: `sources` 只保存指向本会话 `routes[i].scratch` 的裸指针，
// 只在 `render` 内部、同一线程上短暂使用，且不跨调用保留。
unsafe impl Send for DeviceRenderSession {}

impl DeviceRenderSession {
    /// `ypq_device_render_session_create`（low/high 由默认规则推导）。
    #[allow(clippy::too_many_arguments)]
    #[allow(
        clippy::cast_possible_truncation,
        reason = "The public nominal rate is converted to f32 for the limiter; BusLimiter rejects non-finite values."
    )]
    /// # Safety
    /// Every binding pointer must be non-null, valid, and remain allocated for
    /// the lifetime of the returned session.
    pub unsafe fn create(
        bindings: &[*mut RouteBinding],
        binding_capacity_frames: u32,
        max_callback_frames: u32,
        target_nominal_rate: f64,
        target_fill_frames: u32,
        pre_roll_frames: u32,
        clock: Box<dyn MonotonicClock + Send + Sync>,
    ) -> Option<Self> {
        let low_frames = cpp_min(pre_roll_frames, target_fill_frames);
        let high_frames = binding_capacity_frames;
        // SAFETY: this function forwards the caller's binding lifetime
        // contract unchanged.
        unsafe {
            Self::create_with_watermarks(
                bindings,
                binding_capacity_frames,
                max_callback_frames,
                target_nominal_rate,
                target_fill_frames,
                pre_roll_frames,
                low_frames,
                high_frames,
                clock,
            )
        }
    }

    /// `ypq_device_render_session_create_with_watermarks`。
    #[allow(clippy::too_many_arguments)]
    #[allow(
        clippy::cast_possible_truncation,
        reason = "The public nominal rate is converted to f32 for the limiter; BusLimiter rejects non-finite values."
    )]
    /// # Safety
    /// Every binding pointer must be non-null, valid, and remain allocated for
    /// the lifetime of the returned session.
    pub unsafe fn create_with_watermarks(
        bindings: &[*mut RouteBinding],
        binding_capacity_frames: u32,
        max_callback_frames: u32,
        target_nominal_rate: f64,
        target_fill_frames: u32,
        pre_roll_frames: u32,
        low_frames: u32,
        high_frames: u32,
        clock: Box<dyn MonotonicClock + Send + Sync>,
    ) -> Option<Self> {
        if bindings.is_empty()
            || binding_capacity_frames == 0
            || max_callback_frames == 0
            || target_fill_frames == 0
            || pre_roll_frames > binding_capacity_frames
            || low_frames > target_fill_frames
            || target_fill_frames > high_frames
            || high_frames > binding_capacity_frames
        {
            return None;
        }
        let bus_limiter = BusLimiter::new(target_nominal_rate as f32, 0.944, 12.0)?;

        let binding_count = bindings.len();
        let mut routes: Vec<RouteState> = Vec::new();
        routes.try_reserve_exact(binding_count).ok()?;
        let mut sources: Vec<*const f32> = Vec::new();
        sources.try_reserve_exact(binding_count).ok()?;
        sources.resize(binding_count, core::ptr::null());

        let scratch_len = (max_callback_frames as usize).checked_mul(CHANNELS)?;
        for (index, binding) in bindings.iter().enumerate() {
            if binding.is_null() {
                return None;
            }
            for prior in bindings.iter().take(index) {
                if prior == binding {
                    return None;
                }
            }
            let asrc = AdaptiveAsrc::new(binding_capacity_frames)?;
            let bridge = ClockBridge::new(target_nominal_rate, target_fill_frames, 0.05, 0.001)?;
            let scratch = crate::util::try_zeroed_f32(scratch_len)?;
            routes.push(RouteState {
                binding: *binding,
                asrc,
                clock: bridge,
                scratch,
                has_reached_pre_roll: false,
                recovering: false,
                current_gain: {
                    // SAFETY: session creation requires every borrowed
                    // binding pointer to be valid for the session lifetime.
                    let (gain, muted) = unsafe { (&**binding).published_controls() };
                    if muted {
                        0.0
                    } else {
                        gain
                    }
                },
                last_output_left: 0.0,
                last_output_right: 0.0,
            });
        }

        Some(Self {
            binding_capacity_frames,
            max_callback_frames,
            target_nominal_rate,
            pre_roll_frames,
            target_fill_frames,
            low_frames,
            high_frames,
            bus_limiter,
            routes,
            sources,
            delay_history: Vec::new(),
            delay_prime_scratch: Vec::new(),
            delay_capacity_frames: 0,
            maximum_delay_frames: 0,
            delay_transition_frames: 1,
            delay_write_frame: 0,
            delay_history_frames: 0,
            current_delay_frames: 0,
            transition_from_delay_frames: 0,
            transition_to_delay_frames: 0,
            transition_position: 0,
            delay_transition_active: false,
            target_delay_frames: AtomicU32::new(0),
            published_delay_frames: AtomicU32::new(0),
            stats: WatermarkStats::new(),
            clock,
        })
    }

    /// 渲染：每个 binding 先重采样，再混音，再限幅，最后过设备延迟线。
    #[allow(
        clippy::arithmetic_side_effects,
        reason = "Frame counts, stereo indexes, and underrun differences are bounded by preallocated callback buffers."
    )]
    pub fn render(&mut self, output: &mut [f32], frame_count: u32) {
        let started_at = self.clock.now_ticks();
        if frame_count == 0 || output.is_empty() {
            return;
        }
        let sample_count = (frame_count as usize).saturating_mul(CHANNELS);
        if output.len() < sample_count {
            for sample in output.iter_mut() {
                *sample = 0.0;
            }
            return;
        }
        if frame_count > self.max_callback_frames {
            if let Some(target) = output.get_mut(..sample_count) {
                for sample in target.iter_mut() {
                    *sample = 0.0;
                }
            }
            self.stats
                .record_render(started_at, self.clock.now_ticks(), frame_count);
            return;
        }

        let route_count = self.routes.len();
        for index in 0..route_count {
            let Some(route) = self.routes.get_mut(index) else {
                continue;
            };
            let fill = effective_fill(route);
            self.stats.observe_fill(fill);
            if route.has_reached_pre_roll && fill < self.low_frames {
                self.stats.record_low_watermark();
                route.recovering = true;
            }
            if !route.has_reached_pre_roll && fill < self.pre_roll_frames {
                if let Some(scratch) = route.scratch.get_mut(..sample_count) {
                    for sample in scratch.iter_mut() {
                        *sample = 0.0;
                    }
                }
                remember_silence(route);
                let pointer = route.scratch.as_ptr();
                if let Some(slot) = self.sources.get_mut(index) {
                    *slot = pointer;
                }
                continue;
            }
            route.has_reached_pre_roll = true;
            let recovering = route.recovering || fill > self.high_frames;
            let ratio = route.clock.update_for_frames(fill, recovering, frame_count);
            let produced = {
                let RouteState {
                    binding,
                    asrc,
                    scratch,
                    ..
                } = route;
                // SAFETY: 会话存活期内 binding 由快照代际协议保证有效。
                let binding_ref = unsafe { &**binding };
                asrc.process(binding_ref, scratch, frame_count, ratio)
            };
            let remaining_fill = effective_fill(route);
            if produced < frame_count {
                self.stats.record_partial_underrun(frame_count - produced);
                ramp_starvation_tail(route, produced, frame_count);
            }
            // Capture pre-gain samples before applying controls so a subsequent
            // full-starvation fade tail is attenuated by `gain` only once.
            let pre_gain_last = if frame_count > 0 {
                let last = ((frame_count - 1) as usize).saturating_mul(CHANNELS);
                match (route.scratch.get(last), route.scratch.get(last + 1)) {
                    (Some(&l), Some(&r)) => (l, r),
                    _ => (0.0, 0.0),
                }
            } else {
                (0.0, 0.0)
            };
            apply_binding_controls(route, frame_count);
            route.last_output_left = pre_gain_last.0;
            route.last_output_right = pre_gain_last.1;
            // libsamplerate 在滤波器预热期可能故意少产出并保留输入；
            // 这不是源饿死，不能因此重装 pre-roll 丢掉 pending 帧。
            if produced < frame_count && remaining_fill == 0 {
                self.stats.record_recovery();
                begin_starvation_recovery(route);
                remember_silence(route);
            } else if route.recovering && remaining_fill >= self.target_fill_frames {
                route.recovering = false;
            }
            let pointer = route.scratch.as_ptr();
            if let Some(slot) = self.sources.get_mut(index) {
                *slot = pointer;
            }
        }

        // SAFETY: every source points to a route scratch buffer sized for
        // `max_callback_frames`, and the gate grants exclusive session access.
        unsafe {
            mix_unity(
                &self.sources,
                u32::try_from(route_count).unwrap_or(u32::MAX),
                output,
                frame_count,
            );
        }
        self.bus_limiter.process(output, frame_count);
        self.process_device_delay(output, frame_count);
        self.stats
            .record_render(started_at, self.clock.now_ticks(), frame_count);
    }

    #[inline]
    #[allow(
        clippy::arithmetic_side_effects,
        clippy::cast_possible_truncation,
        reason = "The modulo remainder is below a u32 delay capacity and is converted to an address-sized index."
    )]
    fn delayed_sample(&self, write_frame: u64, delay_frames: u32, channel: usize) -> f32 {
        if self.delay_capacity_frames == 0 || write_frame < u64::from(delay_frames) {
            return 0.0;
        }
        let read_frame = write_frame - u64::from(delay_frames);
        let index = usize::try_from(read_frame % u64::from(self.delay_capacity_frames))
            .unwrap_or(usize::MAX)
            .saturating_mul(CHANNELS)
            .saturating_add(channel);
        self.delay_history.get(index).copied().unwrap_or(0.0)
    }

    #[allow(
        clippy::arithmetic_side_effects,
        clippy::cast_possible_truncation,
        reason = "Delay indexes are reduced modulo the u32-sized history capacity and output offsets are guarded by slice access."
    )]
    fn process_device_delay(&mut self, output: &mut [f32], frame_count: u32) {
        if self.delay_capacity_frames == 0 {
            return;
        }
        for frame in 0..frame_count as usize {
            let write_frame = self.delay_write_frame;
            let history_index =
                usize::try_from(write_frame % u64::from(self.delay_capacity_frames))
                    .unwrap_or(usize::MAX)
                    .saturating_mul(CHANNELS);
            let output_index = frame.saturating_mul(CHANNELS);

            let (Some(&current_left), Some(&current_right)) =
                (output.get(output_index), output.get(output_index + 1))
            else {
                return;
            };
            if let Some(slot) = self.delay_history.get_mut(history_index) {
                *slot = current_left;
            }
            if let Some(slot) = self.delay_history.get_mut(history_index + 1) {
                *slot = current_right;
            }
            self.delay_history_frames = cpp_min(
                self.maximum_delay_frames.saturating_add(1),
                self.delay_history_frames.saturating_add(1),
            );

            let requested = cpp_min(
                self.target_delay_frames.load(AtomicOrdering::Acquire),
                self.maximum_delay_frames,
            );
            if !self.delay_transition_active
                && requested != self.current_delay_frames
                && requested < self.delay_history_frames
            {
                self.transition_from_delay_frames = self.current_delay_frames;
                self.transition_to_delay_frames = requested;
                self.transition_position = 0;
                self.delay_transition_active = true;
            }

            if self.delay_transition_active {
                let alpha = cpp_min(
                    1.0_f32,
                    (self.transition_position.saturating_add(1)) as f32
                        / self.delay_transition_frames as f32,
                );
                for channel in 0..CHANNELS {
                    let from = self.delayed_sample(
                        write_frame,
                        self.transition_from_delay_frames,
                        channel,
                    );
                    let to =
                        self.delayed_sample(write_frame, self.transition_to_delay_frames, channel);
                    if let Some(slot) = output.get_mut(output_index + channel) {
                        *slot = from + (to - from) * alpha;
                    }
                }
                self.transition_position = self.transition_position.saturating_add(1);
                if self.transition_position >= self.delay_transition_frames {
                    self.current_delay_frames = self.transition_to_delay_frames;
                    self.published_delay_frames
                        .store(self.current_delay_frames, AtomicOrdering::Release);
                    self.delay_transition_active = false;
                }
            } else {
                for channel in 0..CHANNELS {
                    let value =
                        self.delayed_sample(write_frame, self.current_delay_frames, channel);
                    if let Some(slot) = output.get_mut(output_index + channel) {
                        *slot = value;
                    }
                }
            }
            self.delay_write_frame = self.delay_write_frame.saturating_add(1);
        }
    }

    /// `configure_delay`：控制面分配延迟线。
    #[allow(
        clippy::arithmetic_side_effects,
        reason = "Delay capacity is prevalidated against u32 overflow before the saturating size calculation."
    )]
    pub fn configure_delay(
        &mut self,
        maximum_delay_frames: u32,
        initial_delay_frames: u32,
        transition_frames: u32,
    ) -> bool {
        if maximum_delay_frames == 0
            || maximum_delay_frames >= u32::MAX - self.max_callback_frames
            || initial_delay_frames > maximum_delay_frames
        {
            return false;
        }
        let capacity = maximum_delay_frames
            .saturating_add(self.max_callback_frames)
            .saturating_add(1);
        let history_len = match (capacity as usize).checked_mul(CHANNELS) {
            Some(len) => len,
            None => return false,
        };
        let Some(history) = crate::util::try_zeroed_f32(history_len) else {
            return false;
        };
        let scratch_len = (self.max_callback_frames as usize).saturating_mul(CHANNELS);
        let Some(scratch) = crate::util::try_zeroed_f32(scratch_len) else {
            return false;
        };
        self.delay_history = history;
        self.delay_prime_scratch = scratch;
        self.delay_capacity_frames = capacity;
        self.maximum_delay_frames = maximum_delay_frames;
        self.delay_transition_frames = cpp_max(1, transition_frames);
        self.delay_write_frame = 0;
        self.delay_history_frames = 0;
        self.current_delay_frames = initial_delay_frames;
        self.transition_from_delay_frames = initial_delay_frames;
        self.transition_to_delay_frames = initial_delay_frames;
        self.transition_position = 0;
        self.delay_transition_active = false;
        self.target_delay_frames
            .store(initial_delay_frames, AtomicOrdering::Release);
        self.published_delay_frames
            .store(initial_delay_frames, AtomicOrdering::Release);
        true
    }

    /// `prime_delay`：用已预滚的 binding 预热延迟历史，并丢弃产出。
    #[allow(
        clippy::arithmetic_side_effects,
        reason = "Each chunk is bounded by max_callback_frames and remaining is reduced by a nonzero chunk."
    )]
    pub fn prime_delay(&mut self, frame_count: u32) -> bool {
        if self.delay_capacity_frames == 0 || frame_count > self.maximum_delay_frames {
            return false;
        }
        let mut scratch = core::mem::take(&mut self.delay_prime_scratch);
        let mut remaining = frame_count;
        while remaining > 0 {
            let chunk = cpp_min(remaining, self.max_callback_frames);
            self.render(&mut scratch, chunk);
            remaining -= chunk;
        }
        self.delay_prime_scratch = scratch;
        // 离线 priming 不是 AUHAL 回调，不得满足运行时心跳/健康检查。
        self.stats.reset();
        true
    }

    /// 发布绝对延迟目标。
    pub fn set_delay_frames(&self, delay_frames: u32) {
        if self.delay_capacity_frames == 0 {
            return;
        }
        self.target_delay_frames.store(
            cpp_min(delay_frames, self.maximum_delay_frames),
            AtomicOrdering::Release,
        );
    }

    /// 已生效的延迟帧数。
    #[inline]
    pub fn current_delay_frames(&self) -> u32 {
        self.published_delay_frames.load(AtomicOrdering::Acquire)
    }

    /// 设置活跃快照所有 binding 的初始增益（热插拔静音起步）。
    pub fn set_initial_gain(&mut self, gain: f32) {
        let normalized = if (0.0..=1.0).contains(&gain) {
            gain
        } else {
            0.0
        };
        for route in self.routes.iter_mut() {
            route.current_gain = normalized;
        }
    }

    /// 快照移除确认：转发给所有 binding。
    ///
    /// # Safety
    /// 会话持有的 binding 指针必须仍然有效（由快照代际确认协议保证）。
    pub unsafe fn acknowledge_snapshot_removal(&self, snapshot_generation: u64) {
        for route in self.routes.iter() {
            route
                .binding()
                .acknowledge_snapshot_removal(snapshot_generation);
        }
    }

    /// 全部 binding 都可回收。
    ///
    /// # Safety
    /// 会话持有的 binding 指针必须仍然有效（由快照代际确认协议保证）。
    pub unsafe fn ready_to_reclaim(&self, required_snapshot_generation: u64) -> bool {
        for route in self.routes.iter() {
            if !route
                .binding()
                .ready_to_reclaim(required_snapshot_generation)
            {
                return false;
            }
        }
        true
    }

    /// 全部 binding 都完成退休。
    ///
    /// # Safety
    /// 会话持有的 binding 指针必须仍然有效（由快照代际确认协议保证）。
    pub unsafe fn finish_retirement(&self) -> bool {
        let mut finished = true;
        for route in self.routes.iter() {
            finished = route.binding().finish_retirement() && finished;
        }
        finished
    }

    /// 探针集合。
    #[inline]
    pub fn stats(&self) -> &WatermarkStats {
        &self.stats
    }

    /// 路由数量（诊断）。
    #[inline]
    pub fn route_count(&self) -> usize {
        self.routes.len()
    }

    /// 回调允许的最大帧数。
    #[inline]
    pub fn max_callback_frames(&self) -> u32 {
        self.max_callback_frames
    }

    /// 探针：标称采样率。
    #[inline]
    pub fn target_nominal_rate(&self) -> f64 {
        self.target_nominal_rate
    }

    /// 探针：预滚帧数。
    #[inline]
    pub fn pre_roll_frames(&self) -> u32 {
        self.pre_roll_frames
    }

    /// 探针：目标填充帧数。
    #[inline]
    pub fn target_fill_frames(&self) -> u32 {
        self.target_fill_frames
    }

    /// 探针：低/高水印。
    #[inline]
    pub fn watermarks(&self) -> (u32, u32) {
        (self.low_frames, self.high_frames)
    }

    /// 探针：binding 容量。
    #[inline]
    pub fn binding_capacity_frames(&self) -> u32 {
        self.binding_capacity_frames
    }

    /// 探针：某路由的当前增益。
    #[inline]
    pub fn route_gain(&self, index: usize) -> Option<f32> {
        self.routes.get(index).map(|route| route.current_gain)
    }

    /// 探针：某路由是否处于恢复态。
    #[inline]
    pub fn route_recovering(&self, index: usize) -> Option<bool> {
        self.routes.get(index).map(|route| route.recovering)
    }
}

/// 一个输出设备的长期回调宿主。
pub struct DeviceRenderHost {
    session: AtomicPtr<DeviceRenderSession>,
    gate: CallbackGate,
    control_readers: AtomicU64,
    callback_timestamp_sequence: AtomicU64,
    last_callback_sample_time_bits: AtomicU64,
    last_callback_host_time: AtomicU64,
}

impl Drop for DeviceRenderHost {
    fn drop(&mut self) {
        let _ = self.close_and_wait();
        let session = self.take_session();
        if !session.is_null() {
            // SAFETY: `close_and_wait` ensured all callbacks and readers left,
            // and `take_session` transfers unique ownership of the session.
            unsafe {
                drop(Box::from_raw(session));
            }
        }
    }
}

#[cfg(feature = "loom")]
fn yield_thread() {
    loom::thread::yield_now();
}

#[cfg(not(feature = "loom"))]
fn yield_thread() {
    std::thread::yield_now();
}

impl DeviceRenderHost {
    /// 接管初始会话的所有权。
    /// # Safety
    /// `initial` must be non-null and uniquely owned by the caller. On success
    /// the host takes ownership and will eventually destroy the session.
    pub unsafe fn new(initial: *mut DeviceRenderSession) -> Option<Self> {
        if initial.is_null() {
            return None;
        }
        Some(Self {
            session: AtomicPtr::new(initial),
            gate: CallbackGate::new(),
            control_readers: AtomicU64::new(0),
            callback_timestamp_sequence: AtomicU64::new(0),
            last_callback_sample_time_bits: AtomicU64::new(0),
            last_callback_host_time: AtomicU64::new(0),
        })
    }

    #[inline]
    fn try_enter(&self) -> bool {
        self.gate.try_enter()
    }

    #[inline]
    fn leave(&self) {
        self.gate.leave(0);
    }

    /// Acquires a shared session-lifetime pin that never contends with the
    /// single-flight real-time render callback. It only blocks against
    /// `replace()` / `close_and_wait()`.
    #[inline]
    fn enter_reader(&self) -> bool {
        if !self.gate.is_open() {
            return false;
        }
        self.control_readers.fetch_add(1, AtomicOrdering::SeqCst);
        if !self.gate.is_open() {
            self.control_readers.fetch_sub(1, AtomicOrdering::Release);
            return false;
        }
        true
    }

    #[inline]
    fn leave_reader(&self) {
        self.control_readers.fetch_sub(1, AtomicOrdering::Release);
    }

    /// Control-plane operations that mutate non-atomic session fields wait
    /// boundedly for the audio callback to leave.
    fn enter_control(&self) -> bool {
        let started = std::time::Instant::now();
        let timeout = std::time::Duration::from_millis(50);
        loop {
            if self.try_enter() {
                return true;
            }
            if !self.gate.is_open() || started.elapsed() >= timeout {
                return false;
            }
            yield_thread();
        }
    }

    fn wait_for_quiescence_replacing(&self, timeout_microseconds: u64) -> bool {
        fence(AtomicOrdering::SeqCst);
        let started = std::time::Instant::now();
        let timeout = std::time::Duration::from_micros(timeout_microseconds);
        while !self.gate.is_replacing_quiescent()
            || self.control_readers.load(AtomicOrdering::Acquire) != 0
        {
            if started.elapsed() >= timeout {
                return false;
            }
            yield_thread();
        }
        true
    }

    fn reopen(&self) {
        let _ = self.gate.reopen();
    }

    /// 回调入口：拒绝准入时写静音。
    pub fn render(&self, output: &mut [f32], frame_count: u32) {
        if !self.try_enter() {
            let sample_count = (frame_count as usize).saturating_mul(CHANNELS);
            if let Some(target) = output.get_mut(..sample_count) {
                for sample in target.iter_mut() {
                    *sample = 0.0;
                }
            }
            return;
        }
        let session = self.session.load(AtomicOrdering::Acquire);
        if !session.is_null() {
            // SAFETY: CallbackGate 保证同一时刻只有一个回调进入；控制面
            // 只在 closing 且计数归零后换指针。
            unsafe {
                (*session).render(output, frame_count);
            }
        } else {
            let sample_count = (frame_count as usize).saturating_mul(CHANNELS);
            if let Some(target) = output.get_mut(..sample_count) {
                for sample in target.iter_mut() {
                    *sample = 0.0;
                }
            }
        }
        self.leave();
    }

    /// 存活期内的活跃会话指针。
    ///
    /// # Safety
    /// 调用方必须自行确保返回指针在使用期间未被 `replace` 或 `destroy` 释放。
    #[inline]
    pub fn active_session(&self) -> *mut DeviceRenderSession {
        self.session.load(AtomicOrdering::Acquire)
    }

    /// 控制面发布延迟目标（无锁原子写，不阻塞实时音频回调）。
    pub fn set_delay_frames(&self, delay_frames: u32) {
        self.with_session_retrying(|session| session.set_delay_frames(delay_frames), ());
    }

    /// 控制面设置初始增益。
    pub fn set_initial_gain(&self, gain: f32) {
        if !self.enter_control() {
            return;
        }
        let session = self.session.load(AtomicOrdering::Acquire);
        if !session.is_null() {
            // SAFETY: 已获得 gate 租约。
            unsafe {
                (*session).set_initial_gain(gain);
            }
        }
        self.leave();
    }

    /// 交换渲染快照。成功时 `replacement` 所有权转移给 host。
    ///
    /// # Safety
    /// `replacement` 必须是非空、且由 `Box<DeviceRenderSession>` 唯一持有的指针。
    pub unsafe fn replace(
        &self,
        replacement: *mut DeviceRenderSession,
        timeout_microseconds: u64,
    ) -> bool {
        if replacement.is_null() || !self.gate.begin_replacing() {
            return false;
        }
        if !self.wait_for_quiescence_replacing(timeout_microseconds) {
            self.reopen();
            return false;
        }
        let prior_ptr = self.session.load(AtomicOrdering::Acquire);
        if core::ptr::eq(prior_ptr, replacement) {
            self.reopen();
            return false;
        }
        // RouteState and device-delay history are migrated only when both
        // snapshots use compatible timing parameters. Avoid priming the
        // replacement when state will be retained, otherwise priming would
        // drain live frames from existing bindings and discard the result.
        let retain_state =
            unsafe { can_retain_route_state(prior_ptr.cast_const(), replacement.cast_const()) };
        if !retain_state {
            // Delay priming reads every replacement binding. Keep the render
            // callback gate closed until priming completes so the old session
            // cannot race it for a binding's single-flight output gate.
            let replacement_session = unsafe { &mut *replacement };
            let initial_delay_frames = replacement_session.current_delay_frames();
            if initial_delay_frames > 0 && !replacement_session.prime_delay(initial_delay_frames) {
                self.reopen();
                return false;
            }
        } else {
            // Migrate state before publishing `replacement` via `AcqRel` swap
            // so observers always see a fully initialized session.
            // SAFETY: `Replacing` + quiescence guarantee no callback or reader holds `prior_ptr`.
            unsafe {
                retain_unchanged_route_state(prior_ptr, replacement);
            }
        }
        let prior = self.session.swap(replacement, AtomicOrdering::AcqRel);
        let _ = self.gate.reopen();
        if !prior.is_null() {
            // SAFETY: 旧会话所有权回到这里，当场销毁。
            unsafe {
                drop(Box::from_raw(prior));
            }
        }
        true
    }

    /// 关闭闸门并等待回调与控制面读者全部静默。供 `destroy` 使用。
    pub fn close_and_wait(&self) -> bool {
        if !self.gate.close_and_wait() {
            return false;
        }
        fence(AtomicOrdering::SeqCst);
        while self.control_readers.load(AtomicOrdering::Acquire) != 0 {
            yield_thread();
        }
        true
    }

    /// 取走会话指针（所有权交回调用方）。
    pub fn take_session(&self) -> *mut DeviceRenderSession {
        self.session
            .swap(core::ptr::null_mut(), AtomicOrdering::AcqRel)
    }

    /// 记录回调时间戳。
    pub fn record_callback_timestamp(&self, sample_time: f64, host_time: u64) {
        let observed = self
            .callback_timestamp_sequence
            .load(AtomicOrdering::Relaxed);
        if observed & 1 != 0 {
            return;
        }
        let odd = observed.wrapping_add(1);
        if self
            .callback_timestamp_sequence
            .compare_exchange(
                observed,
                odd,
                AtomicOrdering::Relaxed,
                AtomicOrdering::Relaxed,
            )
            .is_err()
        {
            return;
        }
        fence(AtomicOrdering::Release);
        self.last_callback_sample_time_bits
            .store(sample_time.to_bits(), AtomicOrdering::Relaxed);
        self.last_callback_host_time
            .store(host_time, AtomicOrdering::Relaxed);
        self.callback_timestamp_sequence
            .store(odd.wrapping_add(1), AtomicOrdering::Release);
    }

    /// 一次 seqlock 读取同时取得最近一次渲染回调的 sample/host time。
    pub fn callback_timestamp(&self) -> (f64, u64) {
        loop {
            let first = self
                .callback_timestamp_sequence
                .load(AtomicOrdering::Acquire);
            if first & 1 != 0 {
                core::hint::spin_loop();
                continue;
            }
            let sample_bits = self
                .last_callback_sample_time_bits
                .load(AtomicOrdering::Relaxed);
            let host_time = self.last_callback_host_time.load(AtomicOrdering::Relaxed);
            fence(AtomicOrdering::Acquire);
            let second = self
                .callback_timestamp_sequence
                .load(AtomicOrdering::Relaxed);
            if first == second {
                return (f64::from_bits(sample_bits), host_time);
            }
            core::hint::spin_loop();
        }
    }

    /// 探针：最近回调 sample time（直接读取 seqlock，不争抢渲染闸门）。
    pub fn last_callback_sample_time(&self) -> f64 {
        self.callback_timestamp().0
    }

    /// 探针：最近回调 host time（直接读取 seqlock，不争抢渲染闸门）。
    pub fn last_callback_host_time(&self) -> u64 {
        self.callback_timestamp().1
    }

    /// 在共享读者租约内读取活跃会话的原子探针（不与实时渲染回调争抢）。
    fn with_session<T>(&self, read: impl FnOnce(&DeviceRenderSession) -> T, fallback: T) -> T {
        if !self.enter_reader() {
            return fallback;
        }
        let session = self.session.load(AtomicOrdering::Acquire);
        let result = if session.is_null() {
            fallback
        } else {
            // SAFETY: `enter_reader` pins the current session against `replace`/`destroy`,
            // and callers only access atomic fields / lock-free operations.
            read(unsafe { &*session })
        };
        self.leave_reader();
        result
    }

    /// 用于不可静默丢弃的控制面原子写（如延迟目标、快照移除确认）。
    /// 遇到瞬时 `Replacing` 时短时重试，遇永久 `Closing`/`Closed` 则立即退出。
    fn with_session_retrying<T>(
        &self,
        read: impl FnOnce(&DeviceRenderSession) -> T,
        fallback: T,
    ) -> T {
        let started = std::time::Instant::now();
        let timeout = std::time::Duration::from_millis(20);
        loop {
            if self.enter_reader() {
                let session = self.session.load(AtomicOrdering::Acquire);
                let result = if session.is_null() {
                    fallback
                } else {
                    // SAFETY: `enter_reader` pins the current session against `replace`/`destroy`.
                    read(unsafe { &*session })
                };
                self.leave_reader();
                return result;
            }
            if self.gate.is_closed() || started.elapsed() >= timeout {
                return fallback;
            }
            yield_thread();
        }
    }

    /// 探针：渲染回调计数。
    pub fn render_callback_count(&self) -> u64 {
        self.with_session(|session| session.stats().render_callback_count(), 0)
    }

    /// 探针：最大单次渲染 tick。
    pub fn maximum_render_ticks(&self) -> u64 {
        self.with_session(|session| session.stats().maximum_render_ticks(), 0)
    }

    /// 探针：最近渲染起始 tick。
    pub fn last_render_host_ticks(&self) -> u64 {
        self.with_session(|session| session.stats().last_render_host_ticks(), 0)
    }

    /// 探针：最大回调帧数。
    pub fn maximum_callback_frames(&self) -> u32 {
        self.with_session(|session| session.stats().maximum_callback_frames(), 0)
    }

    /// 探针：低水印事件数。
    pub fn low_watermark_event_count(&self) -> u64 {
        self.with_session(|session| session.stats().low_watermark_event_count(), 0)
    }

    /// 探针：恢复事件数。
    pub fn recovery_event_count(&self) -> u64 {
        self.with_session(|session| session.stats().recovery_event_count(), 0)
    }

    /// 探针：部分欠载帧数。
    pub fn partial_underrun_frames(&self) -> u64 {
        self.with_session(|session| session.stats().partial_underrun_frames(), 0)
    }

    /// 探针：最小有效填充。
    pub fn minimum_effective_fill_frames(&self) -> u32 {
        self.with_session(|session| session.stats().minimum_effective_fill_frames(), 0)
    }

    /// 探针：最大有效填充。
    pub fn maximum_effective_fill_frames(&self) -> u32 {
        self.with_session(|session| session.stats().maximum_effective_fill_frames(), 0)
    }

    /// 快照移除确认（经共享读者租约转发，不与渲染回调争抢，且短时重试热替换）。
    pub fn acknowledge_snapshot_removal(&self, snapshot_generation: u64) {
        self.with_session_retrying(
            |session| {
                // SAFETY: 会话在读者租约内有效。
                unsafe { session.acknowledge_snapshot_removal(snapshot_generation) };
            },
            (),
        );
    }
}

unsafe fn can_retain_route_state(
    prior: *const DeviceRenderSession,
    replacement: *const DeviceRenderSession,
) -> bool {
    if prior.is_null() || replacement.is_null() || core::ptr::eq(prior, replacement) {
        return false;
    }
    // SAFETY: 调用方保证两个指针来自仍然有效的不同会话。
    unsafe {
        (*prior).binding_capacity_frames == (*replacement).binding_capacity_frames
            && (*prior).max_callback_frames == (*replacement).max_callback_frames
            && (*prior).target_nominal_rate == (*replacement).target_nominal_rate
            && (*prior).pre_roll_frames == (*replacement).pre_roll_frames
            && (*prior).target_fill_frames == (*replacement).target_fill_frames
            && (*prior).low_frames == (*replacement).low_frames
            && (*prior).high_frames == (*replacement).high_frames
            && (*prior).delay_capacity_frames == (*replacement).delay_capacity_frames
            && (*prior).maximum_delay_frames == (*replacement).maximum_delay_frames
            && (*prior).delay_transition_frames == (*replacement).delay_transition_frames
    }
}

/// `retain_unchanged_route_state`：把旧会话里同一 binding 的路由状态搬到新会话。
///
/// # Safety
/// `prior` / `replacement` 必须是非空、且各自独占所有权的会话指针。
unsafe fn retain_unchanged_route_state(
    prior: *mut DeviceRenderSession,
    replacement: *mut DeviceRenderSession,
) {
    if prior.is_null() || replacement.is_null() || core::ptr::eq(prior, replacement) {
        return;
    }
    // 先全部通过裸指针读取，避免构造长期存活的 `&DeviceRenderSession`
    // 之后又经它取得指针写入，从而违反 Rust 的共享引用别名规则。
    if !unsafe { can_retain_route_state(prior.cast_const(), replacement.cast_const()) } {
        return;
    }
    // 与 C++ `std::swap` 完全等价：**位交换**，不复制所有权。
    // 旧会话随后被销毁时会顺带释放「替换会话原本的状态」，因此不会泄漏、
    // 也不会 double free（这正是不用 ptr::read 的原因）。
    let prior_routes_field = unsafe { core::ptr::addr_of_mut!((*prior).routes) };
    let prior_routes = unsafe { (*prior_routes_field).as_mut_ptr() };
    let prior_len = unsafe { (*prior_routes_field).len() };
    let replacement_routes_field = unsafe { core::ptr::addr_of_mut!((*replacement).routes) };
    let replacement_routes = unsafe { (*replacement_routes_field).as_mut_ptr() };
    let replacement_len = unsafe { (*replacement_routes_field).len() };

    for index in 0..replacement_len {
        // SAFETY: index < replacement_len。
        let replacement_pointer = unsafe { replacement_routes.add(index) };
        // SAFETY: 同上。
        let binding = unsafe { (*replacement_pointer).binding };
        let mut matched: Option<usize> = None;
        for prior_index in 0..prior_len {
            // SAFETY: prior_index < prior_len。
            if unsafe { (*prior_routes.add(prior_index)).binding } == binding {
                matched = Some(prior_index);
                break;
            }
        }
        if let Some(prior_index) = matched {
            // SAFETY: 两个指针各自指向长度内的不同会话元素。
            unsafe {
                core::ptr::swap_nonoverlapping(
                    prior_routes.add(prior_index),
                    replacement_pointer,
                    1,
                );
            }
        }
    }

    // The callback is quiescent while this transfer runs. Preserve the
    // device bus delay history and any in-flight crossfade along with route
    // ASRC state, so a binding snapshot update does not insert a fresh delay
    // ramp or restart established routes.
    unsafe {
        core::ptr::swap(
            core::ptr::addr_of_mut!((*prior).delay_history),
            core::ptr::addr_of_mut!((*replacement).delay_history),
        );
        core::ptr::swap(
            core::ptr::addr_of_mut!((*prior).delay_prime_scratch),
            core::ptr::addr_of_mut!((*replacement).delay_prime_scratch),
        );
        core::ptr::swap(
            core::ptr::addr_of_mut!((*prior).delay_write_frame),
            core::ptr::addr_of_mut!((*replacement).delay_write_frame),
        );
        core::ptr::swap(
            core::ptr::addr_of_mut!((*prior).delay_history_frames),
            core::ptr::addr_of_mut!((*replacement).delay_history_frames),
        );
        core::ptr::swap(
            core::ptr::addr_of_mut!((*prior).current_delay_frames),
            core::ptr::addr_of_mut!((*replacement).current_delay_frames),
        );
        core::ptr::swap(
            core::ptr::addr_of_mut!((*prior).transition_from_delay_frames),
            core::ptr::addr_of_mut!((*replacement).transition_from_delay_frames),
        );
        core::ptr::swap(
            core::ptr::addr_of_mut!((*prior).transition_to_delay_frames),
            core::ptr::addr_of_mut!((*replacement).transition_to_delay_frames),
        );
        core::ptr::swap(
            core::ptr::addr_of_mut!((*prior).transition_position),
            core::ptr::addr_of_mut!((*replacement).transition_position),
        );
        core::ptr::swap(
            core::ptr::addr_of_mut!((*prior).delay_transition_active),
            core::ptr::addr_of_mut!((*replacement).delay_transition_active),
        );
        core::ptr::swap(
            core::ptr::addr_of_mut!((*prior).target_delay_frames),
            core::ptr::addr_of_mut!((*replacement).target_delay_frames),
        );
        core::ptr::swap(
            core::ptr::addr_of_mut!((*prior).published_delay_frames),
            core::ptr::addr_of_mut!((*replacement).published_delay_frames),
        );
        core::ptr::swap(
            core::ptr::addr_of_mut!((*prior).bus_limiter),
            core::ptr::addr_of_mut!((*replacement).bus_limiter),
        );
    }
}

#[cfg(all(test, feature = "loom"))]
mod loom_tests {
    use super::{DeviceRenderHost, DeviceRenderSession};
    use crate::binding::RouteBinding;
    use crate::clock_trait::ZeroClock;
    use loom::sync::Arc;
    use loom::thread;

    fn make_session(binding: *mut RouteBinding) -> *mut DeviceRenderSession {
        let pointers = [binding];
        let session = unsafe {
            DeviceRenderSession::create_with_watermarks(
                &pointers,
                64,
                8,
                48_000.0,
                4,
                2,
                1,
                8,
                Box::new(ZeroClock),
            )
        }
        .expect("session");
        Box::into_raw(Box::new(session))
    }

    /// `DeviceRenderHost::replace` 与渲染回调竞争：关闭闸门 → 等待静默 →
    /// 交换会话 → 重开。任何内存序被放宽都应由模型检验暴露。
    #[test]
    fn loom_host_replace_races_render() {
        loom::model(|| {
            let mut binding = Box::new(RouteBinding::new(64).expect("binding"));
            let initial = make_session(binding.as_mut() as *mut RouteBinding);
            let host = Arc::new(unsafe { DeviceRenderHost::new(initial) }.expect("host"));
            let mut replacement_binding = Box::new(RouteBinding::new(64).expect("binding"));
            let replacement = make_session(replacement_binding.as_mut() as *mut RouteBinding);
            let render_host = Arc::clone(&host);
            let renderer = thread::spawn(move || {
                let mut output = [0.0_f32; 2];
                render_host.render(&mut output, 0);
            });
            let replaced = unsafe { host.replace(replacement, 60_000_000) };
            renderer.join().expect("join renderer");
            assert!(replaced, "replace 必须等待已进入的回调退出后成功");
            assert!(!host.active_session().is_null());
            assert!(host.close_and_wait());
            let active = host.take_session();
            if !active.is_null() {
                // SAFETY: active 由 DeviceRenderHost 唯一持有。
                drop(unsafe { Box::from_raw(active) });
            }
        });
    }
}

#[cfg(all(test, not(feature = "loom")))]
mod tests {
    use super::*;
    use crate::clock_trait::ZeroClock;

    fn make_binding(capacity: u32) -> Box<RouteBinding> {
        Box::new(RouteBinding::new(capacity).expect("binding"))
    }

    fn make_session(bindings: &mut [Box<RouteBinding>]) -> DeviceRenderSession {
        let pointers: Vec<*mut RouteBinding> = bindings
            .iter_mut()
            .map(|binding| binding.as_mut() as *mut RouteBinding)
            .collect();
        unsafe {
            DeviceRenderSession::create_with_watermarks(
                &pointers,
                512,
                480,
                48_000.0,
                480,
                240,
                240,
                512,
                Box::new(ZeroClock),
            )
        }
        .expect("session")
    }

    #[test]
    fn rejects_impossible_watermarks() {
        let mut binding = make_binding(512);
        let pointers = [binding.as_mut() as *mut RouteBinding];
        assert!(unsafe {
            DeviceRenderSession::create(
                &pointers,
                512,
                480,
                48_000.0,
                480,
                513,
                Box::new(ZeroClock),
            )
        }
        .is_none());
        assert!(unsafe {
            DeviceRenderSession::create(&pointers, 512, 480, 48_000.0, 0, 0, Box::new(ZeroClock))
        }
        .is_none());
        assert!(unsafe {
            DeviceRenderSession::create(&pointers, 0, 480, 48_000.0, 480, 0, Box::new(ZeroClock))
        }
        .is_none());
    }

    #[test]
    fn renders_silence_before_pre_roll() {
        let mut binding = make_binding(512);
        let mut session = make_session(std::slice::from_mut(&mut binding));
        let mut output = [1.0_f32; 480 * 2];
        session.render(&mut output, 480);
        assert!(output.iter().all(|sample| *sample == 0.0));
        assert_eq!(session.stats().render_callback_count(), 1);
    }

    #[test]
    fn frame_count_above_maximum_zeroes_output() {
        let mut binding = make_binding(512);
        let mut session = make_session(std::slice::from_mut(&mut binding));
        let mut output = [1.0_f32; 600 * 2];
        session.render(&mut output, 600);
        assert!(output.iter().all(|sample| *sample == 0.0));
        assert_eq!(session.stats().render_callback_count(), 1);
    }

    #[test]
    fn delay_priming_resets_probes() {
        let mut binding = make_binding(512);
        let mut session = make_session(std::slice::from_mut(&mut binding));
        assert!(session.configure_delay(120, 0, 240));
        let mut output = [0.0_f32; 480 * 2];
        session.render(&mut output, 480);
        assert_eq!(session.stats().render_callback_count(), 1);
        assert!(session.prime_delay(60));
        assert_eq!(session.stats().render_callback_count(), 0);
        assert_eq!(session.stats().maximum_render_ticks(), 0);
    }

    #[test]
    fn host_replace_swaps_and_reclaims() {
        let mut binding = make_binding(512);
        let session = make_session(std::slice::from_mut(&mut binding));
        let host =
            unsafe { DeviceRenderHost::new(Box::into_raw(Box::new(session))) }.expect("host");
        let mut binding_two = make_binding(512);
        let replacement = make_session(std::slice::from_mut(&mut binding_two));
        let mut output = [0.0_f32; 480 * 2];
        host.render(&mut output, 480);
        assert!(unsafe { host.replace(Box::into_raw(Box::new(replacement)), 1_000_000) });
        host.render(&mut output, 480);
        // 新快照有自己的探针域：替换后计数从 0 重新开始
        assert_eq!(host.render_callback_count(), 1);
        assert!(host.close_and_wait());
        let session = host.take_session();
        if !session.is_null() {
            drop(unsafe { Box::from_raw(session) });
        }
    }

    #[test]
    fn host_replace_primes_delay_after_quiescing_before_state_swap() {
        let mut binding = make_binding(2048);
        let source = vec![0.1_f32; 1536 * 2];
        assert_eq!(binding.write(&source, 1536), 1536);
        let old_session = make_session(std::slice::from_mut(&mut binding));
        let host =
            unsafe { DeviceRenderHost::new(Box::into_raw(Box::new(old_session))) }.expect("host");
        let mut output = [0.0_f32; 480 * 2];
        host.render(&mut output, 480);
        binding.publish_controls(0.0, false);

        let mut replacement = make_session(std::slice::from_mut(&mut binding));
        assert!(replacement.configure_delay(480, 480, 30));

        assert!(unsafe { host.replace(Box::into_raw(Box::new(replacement)), 1_000_000) });
        let active = host.active_session();
        assert!(!active.is_null());
        // SAFETY: host 在 close_and_wait 前仍拥有该会话。
        let active_gain = unsafe { (&*active).route_gain(0).expect("route") };
        assert!(
            active_gain < 0.9,
            "host replacement should prime route state: {active_gain}"
        );

        assert!(host.close_and_wait());
        let session = host.take_session();
        if !session.is_null() {
            drop(unsafe { Box::from_raw(session) });
        }
    }

    #[test]
    fn host_replace_retains_route_state_when_delay_configuration_matches() {
        let mut binding = make_binding(2048);
        let source = vec![0.1_f32; 1536 * 2];
        assert_eq!(binding.write(&source, 1536), 1536);
        let mut old_session = make_session(std::slice::from_mut(&mut binding));
        assert!(old_session.configure_delay(480, 480, 30));
        assert!(old_session.prime_delay(480));
        let host =
            unsafe { DeviceRenderHost::new(Box::into_raw(Box::new(old_session))) }.expect("host");

        binding.publish_controls(0.0, false);
        let mut output = [0.0_f32; 480 * 2];
        host.render(&mut output, 480);
        let old_gain = unsafe { (&*host.active_session()).route_gain(0).expect("route") };
        let available_before_replace = binding.available_frames();
        let delay_before_replace = unsafe { (&*host.active_session()).current_delay_frames() };

        let mut replacement = make_session(std::slice::from_mut(&mut binding));
        assert!(replacement.configure_delay(480, 240, 30));
        assert!(unsafe { host.replace(Box::into_raw(Box::new(replacement)), 1_000_000) });
        let active = host.active_session();
        assert!(!active.is_null());
        // SAFETY: host 在 close_and_wait 前仍拥有该会话。
        let retained_gain = unsafe { (&*active).route_gain(0).expect("route") };
        let retained_delay = unsafe { (&*active).current_delay_frames() };
        assert_eq!(retained_gain, old_gain);
        assert_eq!(retained_delay, delay_before_replace);
        assert_eq!(binding.available_frames(), available_before_replace);

        assert!(host.close_and_wait());
        let session = host.take_session();
        if !session.is_null() {
            drop(unsafe { Box::from_raw(session) });
        }
    }

    #[test]
    fn host_close_and_wait_is_idempotent() {
        let mut binding = make_binding(512);
        let session = make_session(std::slice::from_mut(&mut binding));
        let host =
            unsafe { DeviceRenderHost::new(Box::into_raw(Box::new(session))) }.expect("host");
        assert!(host.close_and_wait());
        assert!(host.close_and_wait());
        let session = host.take_session();
        if !session.is_null() {
            drop(unsafe { Box::from_raw(session) });
        }
    }

    #[test]
    fn host_callback_timestamps_do_not_tear() {
        let mut binding = make_binding(512);
        let session = make_session(std::slice::from_mut(&mut binding));
        let host = std::sync::Arc::new(
            unsafe { DeviceRenderHost::new(Box::into_raw(Box::new(session))) }.expect("host"),
        );
        let stop = std::sync::Arc::new(crate::sync::AtomicBool::new(false));
        let writer_host = std::sync::Arc::clone(&host);
        let writer_stop = std::sync::Arc::clone(&stop);
        let writer = std::thread::spawn(move || {
            for index in 1..200_000_u64 {
                writer_host.record_callback_timestamp(index as f64, index * 7);
            }
            writer_stop.store(true, AtomicOrdering::Release);
        });
        while !stop.load(AtomicOrdering::Acquire) {
            let (sample_time, host_time) = host.callback_timestamp();
            assert_eq!(sample_time, (host_time / 7) as f64);
        }
        writer.join().expect("join writer");
        assert_eq!(host.last_callback_host_time(), 199_999 * 7);
        assert!(host.close_and_wait());
        let session = host.take_session();
        if !session.is_null() {
            drop(unsafe { Box::from_raw(session) });
        }
    }

    #[test]
    fn rejects_duplicate_binding_pointers() {
        let mut binding = make_binding(512);
        let ptr = binding.as_mut() as *mut RouteBinding;
        let pointers = [ptr, ptr];
        assert!(unsafe {
            DeviceRenderSession::create_with_watermarks(
                &pointers,
                512,
                480,
                48_000.0,
                480,
                240,
                240,
                512,
                Box::new(ZeroClock),
            )
        }
        .is_none());
    }

    #[test]
    fn short_output_buffer_zeroes_without_mutating_delay_history() {
        let mut binding = make_binding(512);
        let mut session = make_session(std::slice::from_mut(&mut binding));
        assert!(session.configure_delay(120, 60, 0));
        assert!(session.prime_delay(60));
        let before = session.delay_write_frame;
        let mut short = [9.0_f32; 10];
        session.render(&mut short, 480);
        assert!(short.iter().all(|sample| *sample == 0.0));
        assert_eq!(session.delay_write_frame, before);
    }

    #[test]
    fn failed_configure_delay_preserves_existing_delay_state() {
        let mut binding = make_binding(512);
        let mut session = make_session(std::slice::from_mut(&mut binding));
        assert!(session.configure_delay(120, 60, 0));
        assert!(session.prime_delay(60));
        assert!(!session.configure_delay(u32::MAX, 60, 0));
        assert_eq!(session.current_delay_frames(), 60);
    }

    #[test]
    fn delayed_sample_returns_zero_before_history_fills() {
        let mut binding = make_binding(512);
        let mut session = make_session(std::slice::from_mut(&mut binding));
        assert!(session.configure_delay(100, 80, 0));
        assert!(session.prime_delay(80));
        let mut output = [0.0_f32; 160 * 2];
        session.render(&mut output, 80);
        assert!(output[..160].iter().all(|sample| *sample == 0.0));
    }
}
