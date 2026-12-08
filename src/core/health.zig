//! 健康词汇，管理面与派发引擎共享。
//!
//! 引擎（`gateway-dispatch`）拥有状态机：结果分类、冷却阶梯、空闲退火、热路径
//! 表。这里住的是双方传递的数据 —— 每单元健康记录、管理面读取并热替换的配置、
//! 可观测面渲染的结果类别。把它们放在这里，`api-observe` 与 `api-gateway-state`
//! 才能在不依赖 `gateway-dispatch` 的前提下读取或调整健康表。

const std = @import("std");

const Allocator = std.mem.Allocator;

/// 健康结果 —— phase0 的 `ChannelOutcome` 枚举。
pub const ChannelOutcome = enum {
    /// 2xx —— 完全可信，EWMA 观测 = 1.0。
    success,
    /// 5xx / 传输层 / 坏 body —— 记连续次数，观测 = 0.0，触发冷却。
    fatal,
    /// 429 —— 渠道健康但被限流；轻度降权，观测 = 0.7。
    throttled,
    /// 其他 4xx（400/404/422/孤立 401/403）—— 渠道无过错，不改分数、不记连续次数。
    neutral,

    /// 是否影响 EWMA 分数（Success/Fatal/Throttled；Neutral 不参与）。
    pub fn affectsHealth(self: ChannelOutcome) bool {
        return self != .neutral;
    }
};

/// 无历史渠道的默认分数。
pub const initial_score: f64 = 1.0;
/// tps EMA 平滑系数 —— 按来源拆分：实测样本 0.2（主 EMA），估算回退样本 0.1
/// （噪声隔离；设计 §3.2：“无 usage 的估算回退样本：更新但减半 α”）。
pub const tps_alpha_measured: f64 = 0.2;
pub const tps_alpha_estimated: f64 = 0.1;

/// 生成的吞吐样本（tok/s）—— 渠道级 EMA 的输入。
///
/// 数值校验（`>= 0.0`、非有限 → 零）是 forward 侧计算点的责任；这个枚举不做
/// 数值校验 —— 只区分两种来源，EMA 按来源选不同 α：
/// - [`TpsSample.Measured`]：正常完成流的实测吞吐（`completion_tokens /
///   生成段耗时`），α = 0.2；
/// - [`TpsSample.Estimated`]：无 usage 的估算回退样本（bytes/4），噪声更大；
///   α = 0.1 把它隔离在主 EMA 之外。
pub const TpsSample = union(enum) {
    measured: f64,
    estimated: f64,
};

/// 单个 `RouteUnit` 的健康记录 —— phase0 的 `ChannelHealthState`。
pub const HealthState = struct {
    /// EWMA 连续健康分，范围 [`HealthSetting.min_score`, 1.0]；无历史 = 1.0。
    ewma_score: f64 = initial_score,
    /// 上游延迟的峰值敏感 EWMA（ms）；0.0 = 尚无延迟观测。
    latency_ewma_ms: f64 = 0.0,
    /// 最近一次延迟观测的时刻（unix ms）；用于对峰值 EWMA 做时间衰减。
    latency_updated_at_ms: u64 = 0,
    /// 生成吞吐 EMA（tok/s）：实测样本 α=0.2，估算回退样本 α=0.1（噪声隔离在
    /// 主 EMA 之外）；0.0 = 尚无观测（选择器把它当作中性因子 1.0）。
    tps_ema: f64 = 0.0,
    /// 已观测请求数；EWMA 在超过 [`HealthSetting.min_requests`] 前不更新
    /// （信任新渠道）。
    request_count: u32 = 0,
    /// 连续 401/403（凭据类）计数；达到派发引擎的升级阈值
    /// （`health::outcome::UNAUTHORIZED_ESCALATION_THRESHOLD`）→ Fatal。
    unauthorized_run: u32 = 0,
    /// 真实失败后退出 slow-start 斜坡（不再渐进恢复）。
    ramp_exited: bool = false,
    /// 冷却刚结束；首次选择从斜坡底部开始。
    ramp_pending: bool = false,
    /// 连续冷却激活次数；决定 Fatal 冷却时长（递增曲线，见引擎的冷却阶梯）。
    cooldown_streak: u32 = 0,
    /// 连续 429（Throttled）激活次数 —— 与 `cooldown_streak` 完全独立的账本：
    /// 429 不写 `cooldown_streak`，Fatal 从不碰 `throttle_streak`。决定单独的
    /// 429 阶梯档位；成功上报与空闲退火以同样方式递减它。
    throttle_streak: u32 = 0,
    /// 冷却截止时刻（unix ms）；0 = 未冷却。
    cooldown_until_ms: u64 = 0,
    /// 最近一次 EWMA 健康分更新的时刻（unix ms）；0 = 尚无更新基线。下次 EWMA
    /// 更新前，分数按 `score_decay_tau_ms` 时间常数向默认值老化。
    score_updated_at_ms: u64 = 0,
    /// 退火锚点（unix ms）：最近一次冷却结束的时刻；0 = 无空闲退火锚点。空闲时
    /// `cooldown_streak` 与 `throttle_streak` 从这里按相同的 base 大小窗口衰减。
    anneal_since_ms: u64 = 0,
    /// 触发最近一次冷却的结果（差异化冷却的依据：升级的 401-run Fatal → 最高档；
    /// 5xx 连续 → 常规曲线；429 → 单独阶梯/Retry-After 档）。null = 从未冷却。
    last_cooling_outcome: ?ChannelOutcome = null,

    pub const initial: HealthState = .{};

    /// 渠道当前是否处于冷却窗口内（且尚未过期）。
    pub fn isCooling(self: HealthState, now_ms: u64) bool {
        return self.cooldown_until_ms > now_ms;
    }

    /// Slow-start 因子 —— phase0 的 `slowStartFactor`：
    /// - `RampExited` → 1.0（真实失败；不再渐进恢复）；
    /// - `RampPending` → `1/min_requests`（冷却后首次选择的斜坡底部）；
    /// - 低于 `min_requests` → `count/min_requests`（渐进；新记录 `count == 0`
    ///   保持 1.0，因为新渠道被信任）；
    /// - 达到或超过阈值 → 1.0。
    pub fn slowStartFactor(self: HealthState, min_requests: u32) f64 {
        if (min_requests == 0 or self.ramp_exited) return 1.0;
        if (self.ramp_pending) return 1.0 / @as(f64, @floatFromInt(min_requests));
        if (self.request_count == 0 or self.request_count >= min_requests) return 1.0;

        return @as(f64, @floatFromInt(self.request_count)) / @as(f64, @floatFromInt(min_requests));
    }

    /// 合并一个生成吞吐 EMA（设计 §3.2/§3.3）：`α` 取决于样本来源
    /// （`Measured` 0.2 / `Estimated` 0.1），公式 `ema = α·sample + (1−α)·ema`；
    /// `ema == 0.0`（首个样本）直接取样本值。只有 `tps_ema` 变化；冷却/连续计数/
    /// EWMA/延迟从不被触碰。
    pub fn updateTpsEma(self: *HealthState, sample: TpsSample) void {
        const alpha: f64 = switch (sample) {
            .measured => tps_alpha_measured,
            .estimated => tps_alpha_estimated,
        };

        const value: f64 = switch (sample) {
            .measured => |v| v,
            .estimated => |v| v,
        };

        self.tps_ema = if (self.tps_ema == 0.0)
            value
        else
            alpha * value + (1.0 - alpha) * self.tps_ema;
    }
};

/// 健康配置 —— phase0 的 `ChannelHealthSetting` 默认值。
pub const HealthSetting = struct {
    enabled: bool = true,
    /// EWMA 平滑系数。
    alpha: f64 = 0.3,
    /// 健康分下界。
    min_score: f64 = 0.05,
    /// EWMA 被信任前的最小请求数。
    min_requests: u32 = 5,
    /// 冷却起始时长（ms）—— 阶梯起点；**任何单次失败立即进入冷却**。
    ///
    /// 亚秒（300ms）：失败立即移除渠道，300ms 内同一请求不会重选、后续请求也
    /// 不会立刻重连 —— 这是 “阻止直接重连” 的最小间隔。
    cooldown_base_ms: u64 = 300,
    /// 冷却上限（ms）—— 递增曲线的**上界**，不是固定值。
    cooldown_max_ms: u64 = 8_000,
    /// 缓爬阶梯的地平线 N（步数）：base 档之上 N 次递增恰好落在上限
    /// （`(n/N)^p`，见引擎冷却阶梯；首次失败从 base 开始，所以第 (N+1) 次连续
    /// 命中才首次到顶）。N 越大步数越多越平缓。形状指数 `p` 固定在引擎里，N 只
    /// 控制 “到顶多少步”，不改变前几步的手感。
    cooldown_ramp_steps: u32 = 12,
    /// 达到这么多次冷却激活即禁用该渠道上的模型；目前没有代码路径读这个字段
    /// （选择由冷却状态门控）。
    cooldown_disable_streak: u32 = 3,
    /// 单独 429 阶梯的上限（ms）—— Throttled 冷却范围
    /// `cooldown_base_ms → throttle_max_ms`（默认 300ms → 1s），在固定步数到顶。
    /// 与 Fatal 的 `cooldown_max_ms` 解耦：429 是瞬时限流，所以上限刻意比 Fatal
    /// 上限（8s）低一个数量级。覆盖阶梯的 Retry-After 提示仍钳到
    /// `cooldown_max_ms`。
    throttle_max_ms: u64 = 1_000,
    /// EWMA 分数时间衰减常数 τ（ms）—— 更新前分数向默认值老化的时间尺度
    /// （`prior' = 1 - (1-prior)×exp(-Δt/τ)`；老化步骤由引擎拥有）。默认 15min；
    /// 半衰期 T½ = τ·ln2。`0` = 关闭（旧行为：分数永远冻结）。
    score_decay_tau_ms: u64 = 900_000,

    pub const initial: HealthSetting = .{};

    pub const ValidateError = error{
        AlphaOutOfRange,
        MinScoreOutOfRange,
        CooldownBaseExceedsMax,
        CooldownBaseExceedsThrottleMax,
    };

    /// 配置摄入校验 —— 返回首个违规字段的原因；配置整体校验、整体接受，非法值
    /// 绝不部分生效。
    /// - `alpha` / `min_score`：有限且 ∈ [0, 1]（NaN/Inf 与越界都拒绝）；
    /// - `cooldown_base_ms`：不得超过任一上限 `cooldown_max_ms` /
    ///   `throttle_max_ms`（阶梯起点必须 ≤ 上限，否则时长公式退化）。
    ///
    /// 两个调用方共享这一套规则：live-reload 入口（dispatch 引擎的
    /// `MemoryHealthTable.setConfig`）与 `api-gateway-state` 的启动出口（逐键
    /// option 读取只保证每键有默认值；跨字段违规只能在这里抓到）。构造器
    /// （`with_config` / `with_config_and_clock`）**不**调用它 —— 那些入口必须
    /// 支持确定性装配与宽松配置；校验只在配置摄入边界闭合。
    pub fn validate(self: HealthSetting) ValidateError!void {
        if (!std.math.isFinite(self.alpha) or self.alpha < 0.0 or self.alpha > 1.0) {
            return error.AlphaOutOfRange;
        }
        if (!std.math.isFinite(self.min_score) or self.min_score < 0.0 or self.min_score > 1.0) {
            return error.MinScoreOutOfRange;
        }

        if (self.cooldown_base_ms > self.cooldown_max_ms) {
            return error.CooldownBaseExceedsMax;
        }

        if (self.cooldown_base_ms > self.throttle_max_ms) {
            return error.CooldownBaseExceedsThrottleMax;
        }
    }

    /// 校验失败对应的静态原因文本。
    pub fn errorMessage(err: ValidateError) []const u8 {
        return switch (err) {
            error.AlphaOutOfRange => "alpha must be finite and in [0, 1]",
            error.MinScoreOutOfRange => "min_score must be finite and in [0, 1]",
            error.CooldownBaseExceedsMax => "cooldown_base_ms must not exceed cooldown_max_ms",
            error.CooldownBaseExceedsThrottleMax => "cooldown_base_ms must not exceed throttle_max_ms",
        };
    }
};

/// 健康表一条对外快照行（`entry key → state`）。
pub const HealthEntry = struct {
    unit_key: []const u8,
    state: HealthState,
};

/// 为 `T` 生成 `HealthHandle` 的函数表适配器：`T` 须提供 entries / setConfig / config。
/// 管理面端口保留可替换契约，因此按类型参数生成结构体。
fn HealthHandleImpl(comptime T: type) type {
    return struct {
        fn entries(context: *anyopaque, allocator: Allocator) Allocator.Error![]HealthEntry {
            const self: *T = @ptrCast(@alignCast(context));
            return self.entries(allocator);
        }
        fn config(context: *anyopaque) HealthSetting {
            const self: *T = @ptrCast(@alignCast(context));
            return self.config();
        }
        fn setConfig(context: *anyopaque, value: HealthSetting) void {
            const self: *T = @ptrCast(@alignCast(context));
            self.setConfig(value);
        }
    };
}

/// 管理面对运行中健康表的端口。
///
/// 只有管理面会做的操作：为面板列出每条记录、读取生效配置、live reload 时替换
/// 配置。引擎保留自己更丰富的热路径接口（`gateway_dispatch` 的健康表带
/// record / selection gating）；这个端口刻意不暴露它们，管理面无法长进请求路径。
///
/// 线程安全：实现必须可跨线程并发调用。
pub const HealthHandle = struct {
    context: *anyopaque,
    vtable: *const Vtable,

    pub const Vtable = struct {
        /// 整表读：`(unit_key, state)` 每条当前记录。只读，不结算过期冷却 ——
        /// 查询面没有数据面副作用。返回的切片与其中的 `unit_key` 归调用方所有
        /// （由调用方传入 allocator 并负责释放）。
        entries: *const fn (context: *anyopaque, allocator: Allocator) Allocator.Error![]HealthEntry,
        /// 当前生效配置（活值的复制）。
        config: *const fn (context: *anyopaque) HealthSetting,
        /// 运行时替换整份配置。只换参数：冷却/连续计数/EWMA 状态从不重置。
        set_config: *const fn (context: *anyopaque, config: HealthSetting) void,
    };

    pub fn entries(self: HealthHandle, allocator: Allocator) Allocator.Error![]HealthEntry {
        return self.vtable.entries(self.context, allocator);
    }

    pub fn config(self: HealthHandle) HealthSetting {
        return self.vtable.config(self.context);
    }

    pub fn setConfig(self: HealthHandle, value: HealthSetting) void {
        self.vtable.set_config(self.context, value);
    }

    pub fn from(comptime T: type, instance: *T) HealthHandle {
        const Impl = HealthHandleImpl(T);
        return .{
            .context = instance,
            .vtable = &.{ .entries = Impl.entries, .config = Impl.config, .set_config = Impl.setConfig },
        };
    }
};

test "慢启动系数遵循 ramp 契约" {
    var state = HealthState{};
    try std.testing.expectEqual(@as(f64, 1.0), state.slowStartFactor(5));
    state.request_count = 2;
    try std.testing.expectEqual(@as(f64, 0.4), state.slowStartFactor(5));
    state.ramp_pending = true;
    try std.testing.expectEqual(@as(f64, 0.2), state.slowStartFactor(5));
    state.ramp_exited = true;
    try std.testing.expectEqual(@as(f64, 1.0), state.slowStartFactor(5));
}

test "tps ema 按样本来源使用不同 alpha" {
    var state = HealthState{};
    state.updateTpsEma(.{ .measured = 100.0 });
    try std.testing.expectEqual(@as(f64, 100.0), state.tps_ema);
    state.updateTpsEma(.{ .measured = 200.0 });
    try std.testing.expectEqual(@as(f64, 120.0), state.tps_ema);
    state.updateTpsEma(.{ .estimated = 0.0 });
    try std.testing.expectApproxEqAbs(@as(f64, 108.0), state.tps_ema, 0.0001);
}

test "健康配置校验拒绝非法值" {
    var setting = HealthSetting{};
    try setting.validate();
    setting.alpha = 1.5;
    try std.testing.expectError(error.AlphaOutOfRange, setting.validate());
    setting = .{};
    setting.cooldown_base_ms = 9_000;
    try std.testing.expectError(error.CooldownBaseExceedsMax, setting.validate());
}
