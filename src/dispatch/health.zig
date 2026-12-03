//! 本地健康表 —— phase0 `track_health.go` 模型的移植，按 p2c 调度调整。
//!
//! 参考：new-api phase0 `internal/catalog/track_health.go` +
//! `bridge_channel_health.go`（结果分类 / EWMA 连续分 / 冷却 / 慢启动斜坡）。
//!
//! 模型要点：
//! - **五个结果类**：Success / Fatal / Throttled(429) / Neutral(其他 4xx) /
//!   `UnauthorizedRun`（401/403 连续命中 3 次升级为 Fatal）；
//! - **EWMA 连续分**：`score = α×obs + (1-α)×score`，obs ∈ {1.0, 0.0, 0.7(429)}，
//!   超过 `HealthSetting.min_requests` 前不更新，下界 `HealthSetting.min_score`。
//!   **不再是权重乘子**；只喂 P2C 似然；
//! - **峰值延迟 EWMA**：`latency_ewma_ms` 记录上游延迟；上升立即生效，下降按 10s
//!   时间常数向最新样本拉近。这是 P2C 看到“慢但成功”渠道的唯一信号；
//! - **立即冷却 + 递增阶梯**：任何单次致命结果立即进入冷却；**不再有“连续 N 次”
//!   阈值**。完整 Fatal 惩罚由时长阶梯承担：`base_ms + (max_ms - base_ms)×(n/N)^p`
//!   （p=2 凸），逐档爬向天花板（默认 300ms 起，8s 封顶，N=12 档到顶）。幂律**把
//!   形状 p 与地平线 N 解耦** —— 起步更温和不会把饱和点一起拖走。亚秒起步阻止失败
//!   渠道被立即重连，递增步长让连续命中更多的渠道离场更久。`cooldown_streak` 由
//!   空闲时的 `annealStreak` 逐窗口递减，成功上报时也递减；渠道恢复后阶梯从 base
//!   重新开始 —— 抖动渠道因此停在 300ms 档。结果层级仍叠加在曲线上：401-run 升级 →
//!   最高档；
//! - **独立 429 冷却阶梯**：Throttled 用与 Fatal 完全独立的 `throttle_streak`（两个
//!   账本互不污染：429 不写 `cooldown_streak`，Fatal 从不碰 `throttle_streak`），
//!   范围 `cooldown_base_ms → throttle_max_ms`（默认 300ms→1s），同样幂律形状（p=2）
//!   但地平线固定 4 档，阶梯 343→475→693→1000ms（截断到整毫秒）。上游 Retry-After
//!   头（有提示时）直接覆盖阶梯并钳到 `cooldown_max_ms`。成功上报与空闲退火以同样
//!   方式递减 `throttle_streak`（复用同一退火窗口）；
//! - **EWMA 时间衰减**：更新 `ewma_score` 前按时间常数 `score_decay_tau_ms`
//!   （默认 15min）把分数向默认值老化：`prior' = 1 - (1-prior)×exp(-Δt/τ)` ——
//!   空闲渠道的旧惩罚随时间过期，半衰期 T½ = τ·ln2；`score_updated_at_ms` 记录基线
//!   时刻；
//! - **慢启动斜坡**：冷却结束后渠道进入 ramp（`RampPending`）；真实失败立即
//!   `RampExited`。斜坡住在采样层：有效先验 = weight × `slow_start_factor`
//!   （`request_count/min_requests`），由 selector 消费；本表只提供斜坡状态
//!   （`ramp_pending` / `ramp_exited` / `request_count`），不再拥有权重公式。
//! - **配置热重载**：`setConfig` 运行时替换整份配置（热路径钩子已实现）：热路径读
//!   `getConfig()` 并复制当前值；只换参数，冷却/streak/EWMA 状态从不重置（状态表
//!   原样保留）。
//!
//! 所有状态在内存里（自旋锁 + 哈希表），不跨节点同步 —— center 的
//! `health_observations` 是趋势材料，不参与热路径决策。

const std = @import("std");
const Allocator = std.mem.Allocator;

const gateway_core = @import("gateway_core");

const Clock = @import("root.zig").Clock;
const latency_digest = @import("latency_digest.zig");

pub const cooldown = @import("health/cooldown.zig");
pub const outcome = @import("health/outcome.zig");

pub const ChannelOutcome = gateway_core.health.ChannelOutcome;
pub const initial_score = gateway_core.health.initial_score;
pub const HealthSetting = gateway_core.health.HealthSetting;
pub const HealthState = gateway_core.health.HealthState;
pub const tps_alpha_estimated = gateway_core.health.tps_alpha_estimated;
pub const tps_alpha_measured = gateway_core.health.tps_alpha_measured;
pub const TpsSample = gateway_core.health.TpsSample;
pub const HealthEntry = gateway_core.health.HealthEntry;

pub const AttemptReport = outcome.AttemptReport;
pub const FailureClass = outcome.FailureClass;
pub const HealthOutcome = outcome.HealthOutcome;
pub const throttle_ramp_steps = outcome.throttle_ramp_steps;
pub const throttled_observation = outcome.throttled_observation;
pub const unauthorized_escalation_threshold = outcome.unauthorized_escalation_threshold;

pub const throttleCooldownDurationMs = cooldown.throttleCooldownDurationMs;
pub const cooldownDurationMs = cooldown.cooldownDurationMs;

fn HealthTableImpl(comptime T: type) type {
    return struct {
        fn get(context: *anyopaque, unit_key: []const u8) HealthState {
            const self: *T = @ptrCast(@alignCast(context));
            return self.get(unit_key);
        }
        fn record(context: *anyopaque, unit_key: []const u8, report: AttemptReport) void {
            const self: *T = @ptrCast(@alignCast(context));
            self.record(unit_key, report);
        }
        fn recordTps(context: *anyopaque, unit_key: []const u8, sample: TpsSample) void {
            const self: *T = @ptrCast(@alignCast(context));
            self.recordTps(unit_key, sample);
        }
        fn isSelectable(context: *anyopaque, unit_key: []const u8, now_ms: u64) bool {
            const self: *T = @ptrCast(@alignCast(context));
            return self.isSelectable(unit_key, now_ms);
        }
        fn coolingRemainingMs(context: *anyopaque, unit_key: []const u8, now_ms: u64) ?u64 {
            const self: *T = @ptrCast(@alignCast(context));
            return self.coolingRemainingMs(unit_key, now_ms);
        }
        fn forceRecall(context: *anyopaque, unit_key: []const u8) void {
            const self: *T = @ptrCast(@alignCast(context));
            self.forceRecall(unit_key);
        }
        fn setting(context: *anyopaque) HealthSetting {
            const self: *T = @ptrCast(@alignCast(context));
            return self.setting();
        }
    };
}

/// 健康表端口 —— 读写以候选键（`RouteUnitRecord.meta.key`）为键的健康状态。
///
/// 引擎侧 trait：热路径（record / 选择门控）留在这里。管理面用更窄的
/// `gateway_core.health.HealthHandle` 端口。
pub const HealthTable = struct {
    context: *anyopaque,
    vtable: *const Vtable,

    pub const Vtable = struct {
        /// 读当前健康状态；无记录 → 默认（全健康）。
        get: *const fn (context: *anyopaque, unit_key: []const u8) HealthState,
        /// 上报一次尝试结果；内部按 phase0 规则分类记账。
        record: *const fn (context: *anyopaque, unit_key: []const u8, report: AttemptReport) void,
        /// 上报一个**迟到的**生成吞吐样本（流结束时）；只并入 `tps_ema`。
        record_tps: *const fn (context: *anyopaque, unit_key: []const u8, sample: TpsSample) void,
        /// 门控决策：候选能否参与本轮选择（冷却中 → 否）。
        is_selectable: *const fn (context: *anyopaque, unit_key: []const u8, now_ms: u64) bool,
        /// 剩余冷却 —— Some(ms) 表示仍在冷却（未过期），null 表示未冷却或已过期。
        cooling_remaining_ms: *const fn (context: *anyopaque, unit_key: []const u8, now_ms: u64) ?u64,
        /// 紧急召回 —— 强制结束该渠道的冷却（复用 `finishCooldown` 语义：
        /// 清冷却、重置请求数、挂上慢启动斜坡）。**保留 `cooldown_streak`**：
        /// 召回不是赦免，下次失败仍从现有档位往上爬。
        force_recall: *const fn (context: *anyopaque, unit_key: []const u8) void,
        /// 读当前健康配置（热重载约定：`getConfig` 快照）。
        setting: *const fn (context: *anyopaque) HealthSetting,
    };

    pub fn get(self: HealthTable, unit_key: []const u8) HealthState {
        return self.vtable.get(self.context, unit_key);
    }

    pub fn record(self: HealthTable, unit_key: []const u8, report: AttemptReport) void {
        self.vtable.record(self.context, unit_key, report);
    }

    pub fn recordTps(self: HealthTable, unit_key: []const u8, sample: TpsSample) void {
        self.vtable.record_tps(self.context, unit_key, sample);
    }

    pub fn isSelectable(self: HealthTable, unit_key: []const u8, now_ms: u64) bool {
        return self.vtable.is_selectable(self.context, unit_key, now_ms);
    }

    pub fn coolingRemainingMs(self: HealthTable, unit_key: []const u8, now_ms: u64) ?u64 {
        return self.vtable.cooling_remaining_ms(self.context, unit_key, now_ms);
    }

    pub fn forceRecall(self: HealthTable, unit_key: []const u8) void {
        self.vtable.force_recall(self.context, unit_key);
    }

    pub fn setting(self: HealthTable) HealthSetting {
        return self.vtable.setting(self.context);
    }

    /// 由具体实现类型构造端口（`T` 的方法签名须与 [`VTable`] 一致）。
    pub fn from(comptime T: type, instance: *T) HealthTable {
        const Impl = HealthTableImpl(T);
        return .{
            .context = instance,
            .vtable = &.{
                .get = Impl.get,
                .record = Impl.record,
                .record_tps = Impl.recordTps,
                .is_selectable = Impl.isSelectable,
                .cooling_remaining_ms = Impl.coolingRemainingMs,
                .force_recall = Impl.forceRecall,
                .setting = Impl.setting,
            },
        };
    }
};

/// 纯内存健康表 —— phase0 `HealthStore` 的移植。配置可在运行时热重载（`setConfig`：
/// 只换参数值，状态不动）。
pub const MemoryHealthTable = struct {
    allocator: Allocator,
    states_lock: gateway_core.gate.SpinLock = .{},
    cfg_lock: gateway_core.gate.SpinLock = .{},
    states: std.StringHashMapUnmanaged(HealthState) = .empty,
    cfg: HealthSetting,
    clock: Clock,
    /// 窗口化 t-digest 延迟信号表（可选双写）。null = 未挂载（默认 / 灰度关闭），
    /// 此时 `record` 与现状逐字节一致。
    digest: ?*latency_digest.LatencyDigestTable = null,

    /// 默认配置 + 真实墙钟。
    pub fn init(allocator: Allocator, io: std.Io) MemoryHealthTable {
        return initWithClock(allocator, .initial, .{ .real = io });
    }

    /// 指定配置 + 真实墙钟。
    pub fn initWithConfig(allocator: Allocator, io: std.Io, cfg: HealthSetting) MemoryHealthTable {
        return initWithClock(allocator, cfg, .{ .real = io });
    }

    /// 测试/确定性时钟注入。
    pub fn initWithClock(allocator: Allocator, cfg: HealthSetting, clock: Clock) MemoryHealthTable {
        return .{ .allocator = allocator, .cfg = cfg, .clock = clock };
    }

    /// 挂载窗口化 t-digest 延迟信号表并返回 self（开启双写）。消费 self —— 装配层
    /// 必须在共享化之前调用。默认不挂载；见 [`latency_digest`]。
    pub fn withDigest(self: MemoryHealthTable, digest: *latency_digest.LatencyDigestTable) MemoryHealthTable {
        var out = self;
        out.digest = digest;
        return out;
    }

    pub fn deinit(self: *MemoryHealthTable) void {
        var iterator = self.states.iterator();
        while (iterator.next()) |entry| self.allocator.free(entry.key_ptr.*);
        self.states.deinit(self.allocator);
        self.states = .empty;
    }

    /// 实时重载配置：只替换配置值，从不重置冷却/streak/EWMA 状态（`states` 表原样
    /// 不动）。调用方（bin/api 的 live-reload 总线）走与启动相同的配置加载路径。
    ///
    /// **摄入边界契约**：新值先过 `HealthSetting.validate`；非法值（α / `min_score`
    /// 非有限或越界；base 超过任一上限）→ 整份更新被拒绝，旧配置保留。
    pub fn setConfig(self: *MemoryHealthTable, cfg: HealthSetting) void {
        cfg.validate() catch |err| {
            std.log.scoped(.gateway_dispatch).warn(
                "health set_config rejected ({s}); keeping current setting",
                .{HealthSetting.errorMessage(err)},
            );
            return;
        };
        self.cfg_lock.lock();
        defer self.cfg_lock.unlock();
        self.cfg = cfg;
    }

    /// 读当前配置（热路径复制 `Copy` 值，快照后不再持锁）。
    pub fn getConfig(self: *MemoryHealthTable) HealthSetting {
        self.cfg_lock.lock();
        defer self.cfg_lock.unlock();
        return self.cfg;
    }

    /// `gateway_core.health.HealthHandle` 的 `config` 端口。
    pub fn config(self: *MemoryHealthTable) HealthSetting {
        return self.getConfig();
    }

    /// 整表读端口 —— 返回当前每条健康记录的 `(unit_key, state)` 快照列表。
    ///
    /// 语义：锁内克隆整张表再释放（`HealthState` 是 `Copy`，克隆没有堆分配风险；
    /// 调用方拿到数据副本，之后的并发 `record` 不会改变它）。只读，不结算过期
    /// 冷却 —— 查询面不产生副作用（不同于 `isSelectable` 的惰性结算语义）。从未
    /// 记录过的单元不在表里，也不出现在结果中。面向管理查询面
    ///（`/api/gateway/health`），不在热路径上调用。
    ///
    /// **输出契约（脱敏）**：只返回 `(unit_key, HealthState)` 的聚合数值快照 ——
    /// 不含凭据、上游地址或原始错误文本；调用方（管理视图）可直接投影。
    pub fn entries(self: *MemoryHealthTable, allocator: Allocator) Allocator.Error![]HealthEntry {
        self.states_lock.lock();
        defer self.states_lock.unlock();
        const out = try allocator.alloc(HealthEntry, self.states.count());
        var filled: usize = 0;
        errdefer {
            for (out[0..filled]) |entry| allocator.free(entry.unit_key);
            allocator.free(out);
        }
        var iterator = self.states.iterator();
        while (iterator.next()) |entry| {
            const key = try allocator.dupe(u8, entry.key_ptr.*);
            out[filled] = .{ .unit_key = key, .state = entry.value_ptr.* };
            filled += 1;
        }
        return out;
    }

    /// 释放 [`entries`] 的返回值。
    pub fn freeEntries(allocator: Allocator, entries_slice: []HealthEntry) void {
        for (entries_slice) |entry| allocator.free(entry.unit_key);
        allocator.free(entries_slice);
    }

    // ---------- HealthTable 端口实现 ----------

    pub fn get(self: *MemoryHealthTable, unit_key: []const u8) HealthState {
        self.states_lock.lock();
        defer self.states_lock.unlock();
        return self.states.get(unit_key) orelse .initial;
    }

    /// 上报一次尝试。热路径只有本地内存操作（无 IO/网络、不 panic）；表项分配失败
    /// 时丢弃本次记录（绝不 panic）。
    pub fn record(self: *MemoryHealthTable, unit_key: []const u8, report: AttemptReport) void {
        // 摄入边界守卫：空 unit_key 不建表项，也不触发 digest/tps 侧通道（静默丢弃）。
        if (unit_key.len == 0) {
            std.log.scoped(.gateway_dispatch).debug("health record dropped: empty unit key", .{});
            return;
        }
        const now = self.clock.nowMs();
        {
            self.states_lock.lock();
            defer self.states_lock.unlock();
            // 表项分配失败时丢弃本次记录（热路径绝不 panic）。
            const st = self.stateEntry(unit_key) orelse return;
            if (report.latency_ms) |latency_ms| {
                updateLatencyEwma(st, latency_ms, now);
            }
            const cfg = self.getConfig();
            outcome.applyOutcome(st, report.outcome, &cfg, now, report.retry_after_ms);
        }
        // Digest 双写：states 锁释放后上报。锁序单向（states → cfg），digest 有自己的
        // 锁；从不同时持有两者，避免死锁（设计 §3.3）。
        if (report.latency_ms) |latency_ms| {
            if (self.digest) |digest| {
                digest.report(unit_key, latency_ms) catch {};
            }
        }
        // tps 迟到通道：位置同 digest（digest 上报之后、锁已释放），并入 EMA；
        // 这里从不触碰冷却/streak/EWMA/digest。
        if (report.tps) |tps| {
            self.recordTps(unit_key, tps);
        }
    }

    /// 取（必要时创建）表项。调用方必须持有 `states_lock`；分配失败返回 null。
    fn stateEntry(self: *MemoryHealthTable, unit_key: []const u8) ?*HealthState {
        if (self.states.getPtr(unit_key)) |st| return st;

        const owned = self.allocator.dupe(u8, unit_key) catch return null;

        const gop = self.states.getOrPut(self.allocator, owned) catch {
            self.allocator.free(owned);
            return null;
        };

        if (gop.found_existing) {
            self.allocator.free(owned);
        } else {
            gop.value_ptr.* = .initial;
        }

        return gop.value_ptr;
    }

    pub fn recordTps(self: *MemoryHealthTable, unit_key: []const u8, sample: TpsSample) void {
        // 摄入边界守卫：空 unit_key 不建表项（静默丢弃）。
        if (unit_key.len == 0) {
            std.log.scoped(.gateway_dispatch).debug("health record_tps dropped: empty unit key", .{});
            return;
        }
        // 非物理吞吐样本（NaN/Inf/≤0）：在**建表项之前**静默丢弃 —— 坏样本既不能
        // 创建表项，也不能污染已有表项的 EMA。
        const value: f64 = switch (sample) {
            .measured => |v| v,
            .estimated => |v| v,
        };
        if (!(std.math.isFinite(value) and value > 0.0)) {
            std.log.scoped(.gateway_dispatch).debug("health record_tps dropped: non-physical sample", .{});
            return;
        }
        self.states_lock.lock();
        defer self.states_lock.unlock();
        const st = self.stateEntry(unit_key) orelse return;
        st.updateTpsEma(sample);
    }

    pub fn isSelectable(self: *MemoryHealthTable, unit_key: []const u8, now_ms: u64) bool {
        // 惰性结算过期冷却（phase0 FilterCoolingChannels 语义）—— 冷却过期的渠道在
        // 这次门控检查时重新进入慢启动斜坡。
        self.states_lock.lock();
        defer self.states_lock.unlock();
        const st = self.states.getPtr(unit_key) orelse return true; // 无历史 = 未冷却
        if (st.cooldown_until_ms != 0 and !st.isCooling(now_ms)) {
            cooldown.finishCooldown(st, now_ms);
        }
        // 空闲退火：无活跃流量的渠道，冷却 streak 按 base 大小窗口衰减。
        const cfg = self.getConfig();
        cooldown.annealStreak(st, &cfg, now_ms);
        return !st.isCooling(now_ms);
    }

    pub fn setting(self: *MemoryHealthTable) HealthSetting {
        return self.getConfig();
    }

    pub fn coolingRemainingMs(self: *MemoryHealthTable, unit_key: []const u8, now_ms: u64) ?u64 {
        // 只有严格大于当前时刻的冷却截止才算冷却中（与 isCooling 同一约定）；未记录 /
        // 从未冷却（cooldown_until_ms == 0）→ null。
        self.states_lock.lock();
        defer self.states_lock.unlock();
        const st = self.states.getPtr(unit_key) orelse return null;
        if (st.cooldown_until_ms <= now_ms) return null;
        return st.cooldown_until_ms - now_ms;
    }

    pub fn forceRecall(self: *MemoryHealthTable, unit_key: []const u8) void {
        // 用表注入的时钟：召回意味着“冷却现在就结束”，退火锚点也从这一刻起算。
        const now = self.clock.nowMs();
        self.states_lock.lock();
        defer self.states_lock.unlock();
        if (self.states.getPtr(unit_key)) |st| {
            cooldown.finishCooldown(st, now);
        }
    }
};

/// 管理面端口：面板列条目，live-reload 总线读/替换配置。都委托给固有方法，所以
/// `setConfig` 保持“先校验再换”的契约。
pub fn healthHandle(table: *MemoryHealthTable) gateway_core.health.HealthHandle {
    return gateway_core.health.HealthHandle.from(MemoryHealthTable, table);
}

/// 更新峰值敏感的延迟 EWMA（对齐 Finagle `p2cPeakEwma` 衰减语义）。
///
/// 上升立即生效：`sample >= score` 时直接取新值，延迟尖峰在同一轮就对 P2C 可见。
/// 下降按 10 秒时间常数把峰值**拉向最新样本**：`score = sample + (score - sample) ×
/// e^(-Δ/τ)`。注意这不是“向 0 衰减” —— `score` 永远 `>= sample`，所以当前很快的
/// 渠道不会被久远的尖峰永久压低。首个样本直接建立基线（`0.0` 表示尚无观测）。
pub fn updateLatencyEwma(st: *HealthState, latency_ms: u32, now_ms: u64) void {
    const decay_time_constant_ms: f64 = 10_000.0;

    const sample: f64 = @floatFromInt(latency_ms);
    if (st.latency_updated_at_ms == 0 or st.latency_ewma_ms == 0.0 or sample >= st.latency_ewma_ms) {
        st.latency_ewma_ms = sample;
    } else {
        const elapsed_ms: f64 = @floatFromInt(now_ms -| st.latency_updated_at_ms);
        const decay = @exp(-elapsed_ms / decay_time_constant_ms);
        st.latency_ewma_ms = sample + (st.latency_ewma_ms - sample) * decay;
    }
    st.latency_updated_at_ms = now_ms;
}

/// EWMA 分数时间老化 —— 更新前把分数按时间常数 `score_decay_tau_ms` 拉回默认值
/// `DEFAULT_SCORE`：
///
/// ```text
/// prior' = DEFAULT_SCORE - (DEFAULT_SCORE - prior) × exp(-Δt / τ)
/// ```
///
/// 其中 `Δt = now_ms - score_updated_at_ms`。半衰期 T½ = τ·ln2（默认 τ = 15min →
/// 约 10.4min）。空闲渠道的旧惩罚（低分）随时间过期；高分侧收敛到 1.0（恒等）。
/// `score_updated_at_ms == 0`（尚无基线）或 `score_decay_tau_ms == 0`（关闭）时原值
/// 返回。
pub fn ageEwmaScore(st: *const HealthState, cfg: *const HealthSetting, now_ms: u64) f64 {
    const tau_ms = cfg.score_decay_tau_ms;
    if (tau_ms == 0 or st.score_updated_at_ms == 0) return st.ewma_score;
    const dt_ms: f64 = @floatFromInt(now_ms -| st.score_updated_at_ms);
    const tau_f: f64 = @floatFromInt(tau_ms);
    const decay = @exp(-dt_ms / tau_f);
    return initial_score - (initial_score - st.ewma_score) * decay;
}

const __colocated_test_namespace = @This();

// ---- 就近放置的测试，来源 dispatch/tests/concurrency.zig ----
const test_dispatch_tests_concurrency = struct {
    // 调度行为测试共用的真实目录测试夹具。

    const std_ct = @import("std");

    const dispatch = @import("root.zig");

    const gateway_core_ct = @import("gateway_core");

    pub fn emptySnapshot(a: std_ct.mem.Allocator) !*dispatch.Snapshot {
        const snapshot = try a.create(dispatch.Snapshot);
        snapshot.* = .init(a);
        return snapshot;
    }

    /// 为 `group/model` 创建一个启用的 OpenAI 渠道和一条启用的路由。
    pub fn snapshotOne(a: std_ct.mem.Allocator, group: []const u8, model: []const u8) !*dispatch.Snapshot {
        const snapshot = try emptySnapshot(a);
        const channel = try a.create(gateway_core_ct.ChannelRecord);
        const groups = try a.alloc([]const u8, 1);
        groups[0] = try a.dupe(u8, group);
        channel.* = .{
            .meta = .{
                .key = try a.dupe(u8, "channel-1"),
                .schema_version = 1,
                .logical_version = 1,
                .origin = try a.dupe(u8, "test"),
                .updated_at = .epoch,
            },
            .name = try a.dupe(u8, "Channel One"),
            .provider_type = try a.dupe(u8, "openai"),
            .base_url = try a.dupe(u8, "https://upstream.example"),
            .keys = try a.alloc(gateway_core_ct.ChannelKey, 1),
            .max_concurrency = 0,
            .status = 1,
            .groups = groups,
            .settings = .{},
        };
        channel.keys[0] = .{ .index = 0, .secret = try a.dupe(u8, "sk-upstream"), .rpm_limit = 0 };
        try snapshot.channels.put(channel.meta.key, channel.*);

        const unit = gateway_core_ct.RouteUnitRecord{
            .meta = .{
                .key = try a.dupe(u8, "unit-1"),
                .schema_version = 1,
                .logical_version = 1,
                .origin = try a.dupe(u8, "test"),
                .updated_at = .epoch,
            },
            .group = try a.dupe(u8, group),
            .public_model = try a.dupe(u8, model),
            .channel_key = try a.dupe(u8, channel.meta.key),
            .key_index = 0,
            .upstream_model = try a.dupe(u8, model),
            .weight = 1,
            .status = 1,
        };
        try snapshot.units.append(a, unit);
        return snapshot;
    }

    const gate = @import("gateway_gate");

    /// 并发读写同一健康表的工作线程。
    const HealthRecordWorker = struct {
        fn run(table: *dispatch.MemoryHealthTable) void {
            for (0..100) |index| {
                table.record("ch", .init(.{ .value = 200 }, null, null));
                _ = table.get("ch");
                if (index % 10 == 0) table.record("ch", .init(.{ .failure = .retryable }, null, null));
            }
        }
    };

    /// 并发记录失败的线程，用于验证连续失败会触发断路器。
    const HealthStreakWorker = struct {
        fn run(table: *dispatch.MemoryHealthTable) void {
            for (0..20) |_| table.record("ch", .init(.{ .failure = .retryable }, null, null));
        }
    };

    test "健康表并发记录和读取不崩溃" {
        const now: u64 = 1_000_000;
        var health = dispatch.MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, dispatch.Clock.fixed(&now));
        defer health.deinit();
        var threads: [4]std_ct.Thread = undefined;
        for (&threads) |*thread| thread.* = try std_ct.Thread.spawn(.{}, HealthRecordWorker.run, .{&health});
        for (threads) |thread| thread.join();
        try std_ct.testing.expect(health.get("ch").request_count > 0);
    }

    test "并发连续失败会使健康表进入冷却" {
        const now: u64 = 1_000_000;
        var health = dispatch.MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, dispatch.Clock.fixed(&now));
        defer health.deinit();
        var threads: [4]std_ct.Thread = undefined;
        for (&threads) |*thread| thread.* = try std_ct.Thread.spawn(.{}, HealthStreakWorker.run, .{&health});
        for (threads) |thread| thread.join();
        try std_ct.testing.expect(health.get("ch").cooldown_streak > 0);
        try std_ct.testing.expect(!health.isSelectable("ch", now));
    }
};
test {
    std.testing.refAllDecls(test_dispatch_tests_concurrency);
}

// ---- 就近放置的测试，来源 dispatch/tests/cooldown.zig ----
const test_dispatch_tests_cooldown = struct {
    // 通过公开健康 API 验证各结果类型对应的冷却行为。

    const std_ct = @import("std");

    const dispatch = @import("root.zig");

    const t0: u64 = 1_000_000;

    fn table(now: *const u64) dispatch.MemoryHealthTable {
        return dispatch.MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, dispatch.Clock.fixed(now));
    }

    test "UnauthorizedRun 采用最高冷却档" {
        var now = t0;
        var health = table(&now);
        defer health.deinit();
        for (0..3) |_| health.record("auth", .init(.{ .value = 401 }, null, null));
        health.record("fatal", .init(.{ .failure = .retryable }, null, null));
        try std_ct.testing.expectEqual(@as(u64, 8_000), health.get("auth").cooldown_until_ms - now);
        try std_ct.testing.expect(health.get("fatal").cooldown_until_ms - now < 8_000);
    }

    test "Throttled 独立升档且不影响 cooldown_streak" {
        var now = t0;
        var health = table(&now);
        defer health.deinit();
        health.record("ch", .init(.{ .failure = .retryable }, null, null));
        const fatal_streak = health.get("ch").cooldown_streak;
        health.record("ch", .init(.{ .value = 429 }, null, null));
        try std_ct.testing.expectEqual(fatal_streak, health.get("ch").cooldown_streak);
        try std_ct.testing.expectEqual(@as(u32, 1), health.get("ch").throttle_streak);
    }

    test "Retry-After 提示覆盖阶梯并钳制到 Fatal 上限" {
        var now = t0;
        var health = table(&now);
        defer health.deinit();
        health.record("ch", .init(.{ .value = 429 }, null, 500));
        try std_ct.testing.expectEqual(@as(u64, 500), health.get("ch").cooldown_until_ms - now);
        now = health.get("ch").cooldown_until_ms + 1;
        health.record("ch", .init(.{ .value = 429 }, null, 100_000));
        try std_ct.testing.expectEqual(@as(u64, 8_000), health.get("ch").cooldown_until_ms - now);
    }

    test "Neutral 结果永不触发冷却" {
        var now = t0;
        var health = table(&now);
        defer health.deinit();
        for (0..3) |_| health.record("ch", .init(.{ .value = 400 }, null, null));
        try std_ct.testing.expectEqual(@as(u64, 0), health.get("ch").cooldown_until_ms);
        try std_ct.testing.expectEqual(@as(u32, 0), health.get("ch").cooldown_streak);
    }

    test "UnauthorizedRun 将 403 与 401 一并计数" {
        var now = t0;
        var health = table(&now);
        defer health.deinit();
        for ([_]u16{ 401, 403, 401 }) |status| health.record("ch", .init(.{ .value = status }, null, null));
        try std_ct.testing.expectEqual(@as(u64, 8_000), health.get("ch").cooldown_until_ms - now);
    }

    test "setConfig 热更新上限且不重置状态" {
        var now = t0;
        var health = table(&now);
        defer health.deinit();
        health.record("ch", .init(.{ .failure = .retryable }, null, null));
        const before = health.get("ch");
        var cfg = health.getConfig();
        cfg.cooldown_max_ms = 4_000;
        health.setConfig(cfg);
        try std_ct.testing.expectEqual(before.cooldown_streak, health.get("ch").cooldown_streak);
        try std_ct.testing.expectEqual(@as(u64, 4_000), health.getConfig().cooldown_max_ms);
    }
};
test {
    std.testing.refAllDecls(test_dispatch_tests_cooldown);
}

// ---- 就近放置的测试，来源 dispatch/tests/dispatch.zig ----
const test_dispatch_tests_dispatch = struct {
    // 针对调度健康表、全局 P2C 选择、故障转移预算、候选解析、调度器与
    // 调度阶段的行为测试。
    //
    // 从 Rust `crates/gateway-dispatch/tests/dispatch.rs` 移植。

    const std_ct = @import("std");

    const gateway_core_ct = @import("gateway_core");

    const gateway_gate = @import("gateway_gate");

    const gateway_pipeline = @import("gateway_pipeline");

    const dispatch = @import("root.zig");

    const RouteUnitRecord = gateway_core_ct.RouteUnitRecord;

    const ChannelRecord = gateway_core_ct.ChannelRecord;

    const ChannelKey = gateway_core_ct.ChannelKey;

    const ChannelSettings = gateway_core_ct.ChannelSettings;

    const P2cSelector = dispatch.P2cSelector;

    const initial_explore_rate = dispatch.initial_explore_rate;

    const RetryPolicy = dispatch.RetryPolicy;

    const AttemptOutcome = dispatch.AttemptOutcome;

    const DispatchError = dispatch.DispatchError;

    // ---------------------------------------------------------------------------
    // 测试夹具
    // ---------------------------------------------------------------------------

    fn meta(a: Allocator, key: []const u8) !gateway_core_ct.SyncMeta {
        return .{
            .key = try a.dupe(u8, key),
            .schema_version = 1,
            .logical_version = 1,
            .origin = try a.dupe(u8, "test"),
            .updated_at = .epoch,
        };
    }

    fn unit(a: Allocator, group: []const u8, model: []const u8, key: []const u8, weight: u32, status: u8) !RouteUnitRecord {
        return .{
            .meta = try meta(a, key),
            .group = try a.dupe(u8, group),
            .public_model = try a.dupe(u8, model),
            .channel_key = try a.dupe(u8, key),
            .key_index = 0,
            .upstream_model = try a.dupe(u8, model),
            .weight = weight,
            .status = status,
        };
    }

    fn channelFrom(
        a: Allocator,
        key: []const u8,
        base_url: []const u8,
        keys: []ChannelKey,
        groups: []const []const u8,
        settings: ChannelSettings,
    ) !ChannelRecord {
        return .{
            .meta = try meta(a, key),
            .name = try a.dupe(u8, key),
            .provider_type = try a.dupe(u8, "openai"),
            .base_url = try a.dupe(u8, base_url),
            .keys = keys,
            .max_concurrency = 10,
            .status = gateway_core_ct.status_enabled,
            .groups = groups,
            .settings = settings,
        };
    }

    fn channel(a: Allocator, key: []const u8, secret: []const u8, base_url: []const u8) !ChannelRecord {
        const keys = try a.alloc(ChannelKey, 1);
        keys[0] = .{ .index = 0, .secret = try a.dupe(u8, secret), .rpm_limit = 0 };
        const groups = try a.alloc([]const u8, 1);
        groups[0] = try a.dupe(u8, "default");
        return channelFrom(a, key, base_url, keys, groups, .{});
    }

    fn cand(a: Allocator, key: []const u8) !dispatch.Candidate {
        return .{
            .unit = try unit(a, "g", "m", key, 10, gateway_core_ct.status_enabled),
            .secret = try a.dupe(u8, "s"),
            .base_url = try a.dupe(u8, "https://u"),
            .upstream_model = try a.dupe(u8, "m"),
            .provider_type = try a.dupe(u8, "openai"),
            .settings = .{},
        };
    }

    fn snapshotWith(a: Allocator, units: []const RouteUnitRecord, channels: []const ChannelRecord) !*dispatch.Snapshot {
        const snapshot = try a.create(dispatch.Snapshot);
        snapshot.* = dispatch.Snapshot.init(a);
        for (units) |record| try snapshot.addUnit(record);
        for (channels) |record| try snapshot.setChannel(record);
        return snapshot;
    }

    const Fixture = struct {
        health: MemoryHealthTable,
        concurrency: gateway_gate.concurrency.ConcurrencyState,
        dispatcher: dispatch.Dispatcher,

        fn init(a: Allocator, snapshot: ?*dispatch.Snapshot, clock: dispatch.Clock) !*Fixture {
            const self = try a.create(Fixture);
            self.health = MemoryHealthTable.initWithClock(a, .initial, clock);
            self.concurrency = gateway_gate.concurrency.ConcurrencyState.init(a);
            self.dispatcher = dispatch.Dispatcher.initWithClock(a, snapshot, &self.health, &self.concurrency, clock);
            return self;
        }

        fn deinit(self: *Fixture) void {
            self.dispatcher.deinit();
            self.concurrency.deinit();
            self.health.deinit();
        }
    };

    fn clockTable(a: Allocator, now: *const u64) MemoryHealthTable {
        return MemoryHealthTable.initWithClock(a, .initial, dispatch.Clock.fixed(now));
    }

    fn assertPick(
        a: Allocator,
        units: []const RouteUnitRecord,
        health: *MemoryHealthTable,
        exclude: []const []const u8,
    ) !?*const RouteUnitRecord {
        const refs = try a.alloc(*const RouteUnitRecord, units.len);
        for (units, 0..) |_, index| refs[index] = &units[index];
        var concurrency = gateway_gate.concurrency.ConcurrencyState.init(a);
        defer concurrency.deinit();
        var selector = P2cSelector.init(&concurrency, 2, initial_explore_rate);
        var prng = std_ct.Random.DefaultPrng.init(42);
        return selector.pick(
            a,
            refs,
            HealthTable.from(MemoryHealthTable, health),
            exclude,
            null,
            0,
            prng.random(),
        );
    }

    // ---------------------------------------------------------------------------
    // 健康表（phase0 track_health.go 模型）
    // ---------------------------------------------------------------------------

    test "Fatal 失败触发冷却，恢复时进入慢启动" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var now: u64 = 1_000_000;
        var table = clockTable(a, &now);
        defer table.deinit();

        // 冷却没有阈值：一次致命级别失败即进入 300ms 的 base 档
        // （cooldown_streak 0→1）。
        table.record("u1", .init(.{ .failure = .retryable }, null, null));
        var state = table.get("u1");
        try std_ct.testing.expectEqual(@as(u32, 1), state.cooldown_streak);
        try std_ct.testing.expectEqual(@as(u64, 300), state.cooldown_until_ms - 1_000_000);
        try std_ct.testing.expect(!table.isSelectable("u1", now));

        // 冷却窗口内的第二次失败不会无操作；它会立即升到下一档。
        now = 1_000_001;
        table.record("u1", .init(.{ .failure = .retryable }, null, null));
        state = table.get("u1");
        try std_ct.testing.expectEqual(@as(u32, 2), state.cooldown_streak);
        try std_ct.testing.expectEqual(@as(u64, 353), state.cooldown_until_ms - 1_000_001);

        // 冷却结束 → 重新可参与选择，并进入慢启动斜坡
        // （ramp_pending 已武装，request_count=0）。
        const expiry = table.get("u1").cooldown_until_ms;
        now = expiry + 1;
        try std_ct.testing.expect(table.isSelectable("u1", expiry + 1));
        state = table.get("u1");
        try std_ct.testing.expect(state.ramp_pending);
        try std_ct.testing.expectEqual(@as(u32, 0), state.request_count);

        const min_requests = table.setting().min_requests;
        const floor = 1.0 / @as(f64, @floatFromInt(min_requests));
        try std_ct.testing.expect(@abs(state.slowStartFactor(min_requests) - floor) < 1e-9);

        // 一次成功 → 斜坡推进：request_count=1 → factor = 1/5。
        table.record("u1", .init(.{ .value = 200 }, null, null));
        state = table.get("u1");
        try std_ct.testing.expect(!state.ramp_pending);
        try std_ct.testing.expectEqual(@as(u32, 1), state.request_count);
        try std_ct.testing.expect(@abs(state.slowStartFactor(min_requests) - floor) < 1e-9);
    }

    test "结果分类与 phase0 一致" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var table = MemoryHealthTable.init(a, std_ct.testing.io);
        defer table.deinit();

        // 2xx → Success：ewma 上升
        for (0..6) |_| table.record("u1", .init(.{ .value = 200 }, null, null));
        try std_ct.testing.expectEqual(@as(f64, 1.0), table.get("u1").ewma_score);

        // 429 → Throttled：obs=0.7，轻度降权，不致命
        var table2 = MemoryHealthTable.init(a, std_ct.testing.io);
        defer table2.deinit();
        for (0..6) |_| table2.record("u2", .init(.{ .value = 200 }, null, null));
        table2.record("u2", .init(.{ .value = 429 }, null, null));
        const throttled = table2.get("u2");
        try std_ct.testing.expect(@abs(throttled.ewma_score - (0.3 * 0.7 + 0.7 * 1.0)) < 1e-9);

        // 400 → Neutral：分数不变，不增加请求计数
        var table3 = MemoryHealthTable.init(a, std_ct.testing.io);
        defer table3.deinit();
        table3.record("u3", .init(.{ .value = 400 }, null, null));
        const neutral = table3.get("u3");
        try std_ct.testing.expectEqual(@as(u32, 0), neutral.request_count);
        try std_ct.testing.expectEqual(@as(f64, 1.0), neutral.ewma_score);
    }

    test "连续三次 401 后升级为 Fatal" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var table = MemoryHealthTable.init(a, std_ct.testing.io);
        defer table.deinit();

        // 孤立 401 → Neutral（不惩罚渠道）
        table.record("u1", .init(.{ .value = 401 }, null, null));
        try std_ct.testing.expectEqual(@as(u32, 0), table.get("u1").request_count);
        // 连续三次 401 → Fatal
        for (0..2) |_| table.record("u1", .init(.{ .value = 401 }, null, null));
        const state = table.get("u1");
        try std_ct.testing.expectEqual(@as(u32, 3), state.unauthorized_run);
        try std_ct.testing.expect(state.cooldown_until_ms > 0);
    }

    test "冷却时长随连续失败递增" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var now: u64 = 1_000_000;
        var table = clockTable(a, &now);
        defer table.deinit();

        // 冷却没有阈值：一次失败 = 升一档。
        table.record("u1", .init(.{ .failure = .retryable }, null, null));
        const first = table.get("u1").cooldown_until_ms;
        try std_ct.testing.expectEqual(@as(u64, 300), first - 1_000_000);

        // 第 1 档 = 300 + 7700·(1/12)² = 353ms
        now = first + 1;
        table.record("u1", .init(.{ .failure = .retryable }, null, null));
        const second = table.get("u1").cooldown_until_ms;
        const second_dur = second - (first + 1);
        try std_ct.testing.expectEqual(@as(u64, 353), second_dur);

        // 第 2 档 = 300 + 7700·(2/12)² = 513ms
        now = second + 1;
        table.record("u1", .init(.{ .failure = .retryable }, null, null));
        const third = table.get("u1").cooldown_until_ms;
        const third_dur = third - (second + 1);
        try std_ct.testing.expectEqual(@as(u64, 513), third_dur);

        // 档位增量必须递增（p=2 的凸性 = 先慢后快）
        try std_ct.testing.expect(second_dur - 300 < third_dur - second_dur);
        try std_ct.testing.expectEqual(@as(u32, 3), table.get("u1").cooldown_streak);
    }

    test "ewma_score 不低于下限并触发冷却" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        // min_requests=0 使 EWMA 在每次失败时都更新。
        var now: u64 = 0;
        var table = MemoryHealthTable.initWithClock(a, .{ .min_requests = 0 }, dispatch.Clock.fixed(&now));
        defer table.deinit();

        for (0..30) |_| table.record("u1", .init(.{ .failure = .retryable }, null, null));
        const state = table.get("u1");
        try std_ct.testing.expect(state.ewma_score >= 0.05 - 1e-9);
        // 冷却没有阈值，因此致命结果会立即进入冷却。
        try std_ct.testing.expect(state.cooldown_until_ms > 0);
    }
};
test {
    std.testing.refAllDecls(test_dispatch_tests_dispatch);
}

// ---- 就近放置的测试，来源 dispatch/tests/health_anneal.zig ----
const test_dispatch_tests_health_anneal = struct {
    // 空闲退火按 base 窗口衰减 streak；成功会重置锚点。

    const std_ct = @import("std");

    const dispatch = @import("root.zig");

    const t0: u64 = 1_000_000;

    const window_ms: u64 = 300;

    fn secondCooldown(now: *u64, health: *dispatch.MemoryHealthTable, key: []const u8) u64 {
        health.record(key, .init(.{ .failure = .retryable }, null, null));
        now.* = health.get(key).cooldown_until_ms + 1;
        health.record(key, .init(.{ .failure = .retryable }, null, null));
        return health.get(key).cooldown_until_ms + 1;
    }

    test "冷却后空闲会使 cooldown_streak 退火至零" {
        var now = t0;
        var health = dispatch.MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, dispatch.Clock.fixed(&now));
        defer health.deinit();
        const key = "ch-a/0:gpt-4o";
        const anchor = secondCooldown(&now, &health, key);
        now = anchor;
        try std_ct.testing.expect(health.isSelectable(key, now));
        try std_ct.testing.expectEqual(@as(u32, 2), health.get(key).cooldown_streak);
        try std_ct.testing.expectEqual(anchor, health.get(key).anneal_since_ms);

        now = anchor + window_ms / 2;
        try std_ct.testing.expect(health.isSelectable(key, now));
        try std_ct.testing.expectEqual(@as(u32, 2), health.get(key).cooldown_streak);
        now = anchor + 2 * window_ms;
        try std_ct.testing.expect(health.isSelectable(key, now));
        try std_ct.testing.expectEqual(@as(u32, 0), health.get(key).cooldown_streak);
    }

    test "成功上报重置退火锚点" {
        var now = t0;
        var health = dispatch.MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, dispatch.Clock.fixed(&now));
        defer health.deinit();
        const key = "ch-a/0:gpt-4o";
        const anchor = secondCooldown(&now, &health, key);
        now = anchor;
        try std_ct.testing.expect(health.isSelectable(key, now));
        now = anchor + window_ms;
        health.record(key, .init(.{ .value = 200 }, null, null));
        try std_ct.testing.expectEqual(@as(u32, 1), health.get(key).cooldown_streak);
        try std_ct.testing.expectEqual(@as(u64, 0), health.get(key).anneal_since_ms);
        now = anchor + 3 * window_ms;
        try std_ct.testing.expect(health.isSelectable(key, now));
        try std_ct.testing.expectEqual(@as(u32, 1), health.get(key).cooldown_streak);
    }
};
test {
    std.testing.refAllDecls(test_dispatch_tests_health_anneal);
}

// ---- 就近放置的测试，来源 dispatch/tests/health_input_guard.zig ----
const test_dispatch_tests_health_input_guard = struct {
    // 健康数据摄入守卫：空键与非物理样本永不创建状态；
    // 非法配置会被原子拒绝。

    const std_ct = @import("std");

    const dispatch = @import("root.zig");

    fn table() dispatch.MemoryHealthTable {
        const now: u64 = 1_000_000;
        return dispatch.MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, dispatch.Clock.fixed(&now));
    }

    test "空 unit_key 被丢弃" {
        var health = table();
        defer health.deinit();
        health.record("", .init(.{ .value = 200 }, null, null));
        health.recordTps("", .{ .measured = 10 });
        const entries = try health.entries(std_ct.testing.allocator);
        defer dispatch.MemoryHealthTable.freeEntries(std_ct.testing.allocator, entries);
        try std_ct.testing.expectEqual(@as(usize, 0), entries.len);
    }

    test "非物理 tps 样本被丢弃" {
        var health = table();
        defer health.deinit();
        for ([_]f64{ std_ct.math.nan(f64), std_ct.math.inf(f64), 0.0, -1.0 }) |sample| {
            health.recordTps("ch", .{ .measured = sample });
        }
        const entries = try health.entries(std_ct.testing.allocator);
        defer dispatch.MemoryHealthTable.freeEntries(std_ct.testing.allocator, entries);
        try std_ct.testing.expectEqual(@as(usize, 0), entries.len);
        health.recordTps("ch", .{ .measured = 20 });
        health.recordTps("ch", .{ .measured = std_ct.math.nan(f64) });
        try std_ct.testing.expectEqual(@as(f64, 20), health.get("ch").tps_ema);
    }

    test "非法配置保留旧设置" {
        var health = table();
        defer health.deinit();
        const before = health.getConfig();
        var invalid = before;
        invalid.cooldown_base_ms = invalid.throttle_max_ms + 1;
        health.setConfig(invalid);
        try std_ct.testing.expectEqual(before, health.getConfig());
        var valid = before;
        valid.alpha = 0.5;
        health.setConfig(valid);
        try std_ct.testing.expectEqual(@as(f64, 0.5), health.getConfig().alpha);
    }

    test "正常上报仍按原规则生效" {
        var health = table();
        defer health.deinit();
        health.record("ch", .init(.{ .value = 200 }, null, null));
        try std_ct.testing.expect(health.isSelectable("ch", 1_000_000));
        health.record("ch", .init(.{ .failure = .retryable }, null, null));
        try std_ct.testing.expect(!health.isSelectable("ch", 1_000_000));
    }

    test "配置校验规则" {
        const initial = HealthSetting.initial;
        try initial.validate();
        var value = initial;
        value.alpha = std_ct.math.nan(f64);
        try std_ct.testing.expectError(error.AlphaOutOfRange, value.validate());
        try std_ct.testing.expectEqualStrings("alpha must be finite and in [0, 1]", HealthSetting.errorMessage(error.AlphaOutOfRange));
        value = initial;
        value.min_score = 2;
        try std_ct.testing.expectError(error.MinScoreOutOfRange, value.validate());
        value = initial;
        value.cooldown_base_ms = value.cooldown_max_ms + 1;
        try std_ct.testing.expectError(error.CooldownBaseExceedsMax, value.validate());
        value = initial;
        value.cooldown_base_ms = value.throttle_max_ms + 1;
        try std_ct.testing.expectError(error.CooldownBaseExceedsThrottleMax, value.validate());
    }
};
test {
    std.testing.refAllDecls(test_dispatch_tests_health_input_guard);
}

// ---- 就近放置的测试，来源 dispatch/tests/health_latency.zig ----
const test_dispatch_tests_health_latency = struct {
    // 峰值延迟 EWMA、分数老化、结果层级与冷却阶梯。

    const std_ct = @import("std");

    const dispatch = @import("root.zig");

    const t0: u64 = 1_000_000;

    fn table(now: *const u64, setting: @import("gateway_core").health.HealthSetting) dispatch.MemoryHealthTable {
        return dispatch.MemoryHealthTable.initWithClock(std_ct.testing.allocator, setting, dispatch.Clock.fixed(now));
    }

    fn failAndAdvance(now: *u64, health: *dispatch.MemoryHealthTable, key: []const u8) u64 {
        health.record(key, .init(.{ .failure = .retryable }, null, null));
        const duration = health.get(key).cooldown_until_ms - now.*;
        now.* = health.get(key).cooldown_until_ms + 1;
        return duration;
    }

    test "延迟基线为零且尖峰立即生效" {
        var now = t0;
        var health = table(&now, .initial);
        defer health.deinit();
        try std_ct.testing.expectEqual(@as(f64, 0), health.get("ch").latency_ewma_ms);
        health.record("ch", .init(.{ .value = 200 }, 100, null));
        try std_ct.testing.expectEqual(@as(f64, 100), health.get("ch").latency_ewma_ms);
        health.record("ch", .init(.{ .value = 200 }, 500, null));
        try std_ct.testing.expectEqual(@as(f64, 500), health.get("ch").latency_ewma_ms);
    }

    test "快速响应按时间常数拉低延迟" {
        var now = t0;
        var health = table(&now, .initial);
        defer health.deinit();
        health.record("ch", .init(.{ .value = 200 }, 100, null));
        now += 10_000;
        health.record("ch", .init(.{ .value = 200 }, 50, null));
        const expected = 50 + 50 * @exp(-1.0);
        try std_ct.testing.expectApproxEqAbs(expected, health.get("ch").latency_ewma_ms, 1e-9);
    }

    test "ewma_score 随时间趋近默认值，tau 为零时禁用老化" {
        var state = dispatch.HealthState{ .ewma_score = 0.2, .score_updated_at_ms = t0 };
        const cfg = @import("gateway_core").health.HealthSetting.initial;
        const aged = dispatch.health.ageEwmaScore(&state, &cfg, t0 + cfg.score_decay_tau_ms);
        try std_ct.testing.expect(aged > state.ewma_score and aged < 1.0);
        var disabled = cfg;
        disabled.score_decay_tau_ms = 0;
        try std_ct.testing.expectEqual(@as(f64, 0.2), dispatch.health.ageEwmaScore(&state, &disabled, t0 + 100_000));
    }

    test "更新延迟不影响健康分类" {
        var now = t0;
        var health = table(&now, .initial);
        defer health.deinit();
        health.record("ch", .init(.{ .value = 400 }, 300, null));
        try std_ct.testing.expectEqual(@as(u64, 0), health.get("ch").request_count);
        try std_ct.testing.expectEqual(@as(f64, 1.0), health.get("ch").ewma_score);
        try std_ct.testing.expectEqual(@as(f64, 300), health.get("ch").latency_ewma_ms);
    }

    test "冷却随连续失败递增且不超过上限" {
        var now = t0;
        var health = table(&now, .initial);
        defer health.deinit();
        var previous: u64 = 0;
        for (0..15) |_| {
            const duration = failAndAdvance(&now, &health, "ch");
            try std_ct.testing.expect(duration >= previous);
            try std_ct.testing.expect(duration <= 8_000);
            previous = duration;
        }
        try std_ct.testing.expectEqual(@as(u64, 8_000), previous);
    }

    test "UnauthorizedRun 冷却采用最高档" {
        var now = t0;
        var health = table(&now, .initial);
        defer health.deinit();
        for (0..3) |_| health.record("ch", .init(.{ .value = 401 }, null, null));
        try std_ct.testing.expectEqual(@as(u64, 8_000), health.get("ch").cooldown_until_ms - now);
        var other = table(&now, .initial);
        defer other.deinit();
        for (0..3) |_| other.record("ch", .init(.{ .value = 403 }, null, null));
        try std_ct.testing.expectEqual(@as(u64, 8_000), other.get("ch").cooldown_until_ms - now);
    }

    test "Throttled 冷却沿独立阶梯升至上限" {
        var now = t0;
        var health = table(&now, .initial);
        defer health.deinit();
        var duration: u64 = 0;
        for (0..5) |_| {
            health.record("ch", .init(.{ .value = 429 }, null, null));
            duration = health.get("ch").cooldown_until_ms - now;
            now = health.get("ch").cooldown_until_ms + 1;
        }
        try std_ct.testing.expectEqual(@as(u64, 1_000), duration);
        try std_ct.testing.expectEqual(@as(u32, 0), health.get("ch").cooldown_streak);
    }

    test "Retry-After 覆盖阶梯并钳制到 Fatal 上限" {
        var now = t0;
        var health = table(&now, .initial);
        defer health.deinit();
        health.record("ch", .init(.{ .value = 429 }, null, 50_000));
        try std_ct.testing.expectEqual(@as(u64, 8_000), health.get("ch").cooldown_until_ms - now);
    }

    test "自定义配置缩放冷却阶梯，热更新保留状态" {
        var now = t0;
        var health = table(&now, .initial);
        defer health.deinit();
        health.record("ch", .init(.{ .failure = .retryable }, null, null));
        const streak = health.get("ch").cooldown_streak;
        var cfg = health.getConfig();
        cfg.cooldown_max_ms = 1_000;
        cfg.throttle_max_ms = 500;
        health.setConfig(cfg);
        try std_ct.testing.expectEqual(streak, health.get("ch").cooldown_streak);
        now = health.get("ch").cooldown_until_ms + 1;
        health.record("ch", .init(.{ .failure = .retryable }, null, null));
        try std_ct.testing.expect(health.get("ch").cooldown_until_ms - now <= 1_000);
    }
};
test {
    std.testing.refAllDecls(test_dispatch_tests_health_latency);
}

// ---- 就近放置的测试，来源 dispatch/tests/health_readout.zig ----
const test_dispatch_tests_health_readout = struct {
    // 健康条目是复制后的读模型；调度器快照需显式安装。

    const std_ct = @import("std");

    const dispatch = @import("root.zig");

    const gate = @import("gateway_gate");

    const t0: u64 = 1_000_000;

    fn healthTable(now: *const u64) dispatch.MemoryHealthTable {
        return dispatch.MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, dispatch.Clock.fixed(now));
    }

    fn emptySnapshot(a: std_ct.mem.Allocator) !*dispatch.Snapshot {
        const snapshot = try a.create(dispatch.Snapshot);
        snapshot.* = .init(a);
        return snapshot;
    }

    test "无记录时 entries 为空" {
        const now = t0;
        var health = healthTable(&now);
        defer health.deinit();
        const entries = try health.entries(std_ct.testing.allocator);
        defer dispatch.MemoryHealthTable.freeEntries(std_ct.testing.allocator, entries);
        try std_ct.testing.expectEqual(@as(usize, 0), entries.len);
    }

    test "首次失败后 entries 显示冷却候选" {
        const now = t0;
        var health = healthTable(&now);
        defer health.deinit();
        health.record("ch", .init(.{ .failure = .retryable }, null, null));
        const entries = try health.entries(std_ct.testing.allocator);
        defer dispatch.MemoryHealthTable.freeEntries(std_ct.testing.allocator, entries);
        try std_ct.testing.expectEqual(@as(usize, 1), entries.len);
        try std_ct.testing.expectEqualStrings("ch", entries[0].unit_key);
        try std_ct.testing.expect(entries[0].state.cooldown_until_ms > now);
    }

    test "entries 包含未冷却的 Neutral 候选" {
        const now = t0;
        var health = healthTable(&now);
        defer health.deinit();
        health.record("neutral", .init(.{ .value = 404 }, null, null));
        const entries = try health.entries(std_ct.testing.allocator);
        defer dispatch.MemoryHealthTable.freeEntries(std_ct.testing.allocator, entries);
        try std_ct.testing.expectEqual(@as(usize, 1), entries.len);
        try std_ct.testing.expectEqual(@as(u64, 0), entries[0].state.cooldown_until_ms);
    }

    test "entries 是副本而非实时视图" {
        const now = t0;
        var health = healthTable(&now);
        defer health.deinit();
        health.record("ch", .init(.{ .value = 200 }, null, null));
        const entries = try health.entries(std_ct.testing.allocator);
        defer dispatch.MemoryHealthTable.freeEntries(std_ct.testing.allocator, entries);
        const before = entries[0].state.request_count;
        health.record("ch", .init(.{ .value = 200 }, null, null));
        try std_ct.testing.expectEqual(before, entries[0].state.request_count);
        try std_ct.testing.expect(health.get("ch").request_count > before);
    }

    test "设置前 snapshot 为 null，设置后非 null" {
        const now = t0;
        var health = healthTable(&now);
        defer health.deinit();
        var concurrency = gate.concurrency.ConcurrencyState.init(std_ct.testing.allocator);
        defer concurrency.deinit();
        var dispatcher = dispatch.Dispatcher.init(std_ct.testing.allocator, null, &health, &concurrency, std_ct.testing.io);
        defer dispatcher.deinit();
        try std_ct.testing.expect(dispatcher.acquireSnapshot() == null);
        try dispatcher.setSnapshot(try emptySnapshot(std_ct.testing.allocator));
        const lease = dispatcher.acquireSnapshot() orelse return error.ExpectedSnapshot;
        defer lease.release();
        try std_ct.testing.expectEqual(@as(usize, 0), lease.value.units.items.len);
    }

    test "Throttled 冷却状态写入 entries" {
        const now = t0;
        var health = healthTable(&now);
        defer health.deinit();
        health.record("ch", .init(.{ .value = 429 }, null, null));
        const entries = try health.entries(std_ct.testing.allocator);
        defer dispatch.MemoryHealthTable.freeEntries(std_ct.testing.allocator, entries);
        try std_ct.testing.expectEqual(@as(usize, 1), entries.len);
        try std_ct.testing.expect(entries[0].state.cooldown_until_ms > now);
        try std_ct.testing.expectEqual(@as(u32, 1), entries[0].state.throttle_streak);
    }
};
test {
    std.testing.refAllDecls(test_dispatch_tests_health_readout);
}

// ---- 就近放置的测试，来源 dispatch/tests/health_streak.zig ----
const test_dispatch_tests_health_streak = struct {
    // Neutral 结果不改变 EWMA/请求计数；一次 Fatal 立即冷却。

    const std_ct = @import("std");

    const dispatch = @import("root.zig");

    const t0: u64 = 1_000_000;

    fn table(a: std_ct.mem.Allocator, now: *const u64) dispatch.MemoryHealthTable {
        return dispatch.MemoryHealthTable.initWithClock(a, .initial, dispatch.Clock.fixed(now));
    }

    test "Neutral 结果仍不改变分数和请求计数" {
        var now = t0;
        var health = table(std_ct.testing.allocator, &now);
        defer health.deinit();
        for (0..6) |_| health.record("ch", .init(.{ .value = 200 }, null, null));
        const before = health.get("ch");
        health.record("ch", .init(.{ .value = 422 }, null, null));
        const after = health.get("ch");
        try std_ct.testing.expectEqual(before.request_count, after.request_count);
        try std_ct.testing.expectEqual(before.ewma_score, after.ewma_score);
        try std_ct.testing.expectEqual(@as(u64, 0), after.cooldown_until_ms);
    }

    test "Neutral 永不冷却而单次 Fatal 立即冷却" {
        var now = t0;
        var health = table(std_ct.testing.allocator, &now);
        defer health.deinit();
        for (0..20) |_| health.record("neutral_ch", .init(.{ .value = 404 }, null, null));
        try std_ct.testing.expectEqual(@as(u64, 0), health.get("neutral_ch").cooldown_until_ms);
        try std_ct.testing.expect(health.isSelectable("neutral_ch", t0));

        health.record("fatal_ch", .init(.{ .failure = .retryable }, null, null));
        const state = health.get("fatal_ch");
        try std_ct.testing.expect(state.isCooling(t0));
        try std_ct.testing.expectEqual(@as(u64, 300), state.cooldown_until_ms - t0);
    }
};
test {
    std.testing.refAllDecls(test_dispatch_tests_health_streak);
}

// ---- 就近放置的测试，来源 dispatch/tests/health_tps.zig ----
const test_dispatch_tests_health_tps = struct {
    // 生成吞吐 EMA 的来源权重与迟到通道隔离。

    const std_ct = @import("std");

    const dispatch = @import("root.zig");

    fn table() dispatch.MemoryHealthTable {
        const now: u64 = 1_000_000;
        return dispatch.MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, dispatch.Clock.fixed(&now));
    }

    test "measured 样本先初始化 tps_ema，再按 alpha=0.2 收敛" {
        var health = table();
        defer health.deinit();
        health.recordTps("ch", .{ .measured = 10 });
        try std_ct.testing.expectEqual(@as(f64, 10), health.get("ch").tps_ema);
        health.recordTps("ch", .{ .measured = 20 });
        try std_ct.testing.expectApproxEqAbs(@as(f64, 12), health.get("ch").tps_ema, 1e-9);
        health.recordTps("ch", .{ .measured = 40 });
        try std_ct.testing.expectApproxEqAbs(@as(f64, 17.6), health.get("ch").tps_ema, 1e-9);
    }

    test "estimated 按 alpha=0.1 更新且与 measured 隔离" {
        var health = table();
        defer health.deinit();
        health.recordTps("measured", .{ .measured = 10 });
        health.recordTps("measured", .{ .measured = 20 });
        health.recordTps("estimated", .{ .estimated = 10 });
        health.recordTps("estimated", .{ .estimated = 20 });
        try std_ct.testing.expectApproxEqAbs(@as(f64, 12), health.get("measured").tps_ema, 1e-9);
        try std_ct.testing.expectApproxEqAbs(@as(f64, 11), health.get("estimated").tps_ema, 1e-9);
    }

    test "recordTps 只更新 tps_ema，不影响健康记账" {
        var health = table();
        defer health.deinit();
        health.record("ch", .init(.{ .failure = .retryable }, 100, null));
        const before = health.get("ch");
        health.recordTps("ch", .{ .measured = 50 });
        const after = health.get("ch");
        try std_ct.testing.expectEqual(before.ewma_score, after.ewma_score);
        try std_ct.testing.expectEqual(before.latency_ewma_ms, after.latency_ewma_ms);
        try std_ct.testing.expectEqual(before.cooldown_until_ms, after.cooldown_until_ms);
        try std_ct.testing.expectEqual(before.cooldown_streak, after.cooldown_streak);
        try std_ct.testing.expectEqual(@as(f64, 50), after.tps_ema);
    }

    test "无 tps 观测时 tps_ema 保持为零" {
        var health = table();
        defer health.deinit();
        health.record("ch", .init(.{ .value = 200 }, null, null));
        try std_ct.testing.expectEqual(@as(f64, 0), health.get("ch").tps_ema);
        try std_ct.testing.expectEqual(@as(f64, 0), dispatch.HealthState.initial.tps_ema);
    }
};
test {
    std.testing.refAllDecls(test_dispatch_tests_health_tps);
}

// ---- 就近放置的测试，来源 dispatch/tests/health_digest_window.zig ----
const test_dispatch_tests_health_digest_window = struct {
    // 窗口化 digest 轮换、双写，以及合并/拆分接口的一致性。

    const std_ct = @import("std");

    const dispatch = @import("root.zig");

    const window_ms: u64 = 30_000;

    fn digest(now: *const u64) dispatch.LatencyDigestTable {
        return dispatch.LatencyDigestTable.initWithClock(std_ct.testing.allocator, dispatch.Clock.fixed(now), window_ms);
    }

    test "挂载 digest 时 record 双写，未挂载时正常工作" {
        var now: u64 = 1_000_000;
        var d = digest(&now);
        defer d.deinit();
        var health = dispatch.MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, dispatch.Clock.fixed(&now)).withDigest(&d);
        defer health.deinit();
        health.record("u", .init(.{ .value = 200 }, 123, null));
        try std_ct.testing.expectEqual(@as(f64, 1), d.weight("u"));
        try std_ct.testing.expectEqual(@as(f64, 123), health.get("u").latency_ewma_ms);

        var plain = dispatch.MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, dispatch.Clock.fixed(&now));
        defer plain.deinit();
        plain.record("u", .init(.{ .value = 200 }, 123, null));
        try std_ct.testing.expectEqual(@as(f64, 123), plain.get("u").latency_ewma_ms);
    }
};
test {
    std.testing.refAllDecls(test_dispatch_tests_health_digest_window);
}
