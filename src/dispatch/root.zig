//! `gateway_dispatch` —— 候选选择与实时表。
//!
//! 职责划分：
//!
//! - [`dispatcher`]：从目录快照选出可转发的候选，并维护
//!   健康表 / 限流 / token 预算的注册；
//! - [`selector`]：P2C（先验采样 + 后验比较）与加权随机两种策略；
//! - [`layer`]：目录策略标签的解析、上下文层边界与优先顺序；
//! - [`health`]：结果分类、EWMA 分数、冷却阶梯、慢启动斜坡、tps EMA；
//! - [`retry`]：一次请求的 failover 状态机（排除集 + 尝试/时间预算）；
//! - [`stage`]：`DispatchStage` —— 把选择结果写进流水线 `RequestCtx`；
//! - [`sticky`]：前缀缓存粘性绑定表；
//! - [`ratelimit`] / [`token_budget`]：滑动窗口限流与 token 预算；
//! - [`tdigest`] / [`latency_digest`]：分位数草图与窗口化延迟信号。
//!
//! ## 实现约定（语义不变）
//!
//! - 时钟是 [`Clock`]（真实 `std.Io` 时钟或 `(context, fn)` 注入时钟），
//!   因为 Zig 0.17 的墙钟需要 `Io` 句柄；
//! - 分派和健康记账直接使用 [`Dispatcher`] 与 [`MemoryHealthTable`]；
//! - [`Selector`] 通过函数表调用不同的选路策略，`retry.TimeControl` 支持真实与测试时钟；
//! - 领域拒绝（`DispatchError`）是值联合而非 error set（Zig 的 error 不携带
//!   负载），分配/IO 失败仍在 error union 里；
//! - 资源释放用显式 `deinit`（token 句柄、候选、表）。

const std = @import("std");

pub const candidate = @import("candidate.zig");
pub const dispatcher = @import("dispatcher.zig");
pub const health = @import("health.zig");
pub const latency_digest = @import("latency_digest.zig");
pub const layer = @import("layer.zig");
pub const ratelimit = @import("ratelimit.zig");
pub const retry = @import("retry.zig");
pub const selector = @import("selector.zig");
pub const stage = @import("stage.zig");
pub const sticky = @import("sticky.zig");
pub const tdigest = @import("tdigest.zig");
pub const token_budget = @import("token_budget.zig");

pub const Candidate = candidate.Candidate;
pub const status_enabled = candidate.status_enabled;
pub const resolveCandidate = candidate.resolveCandidate;

pub const Dispatch = dispatcher.Dispatch;
pub const DispatchError = dispatcher.DispatchError;
pub const Dispatcher = dispatcher.Dispatcher;
pub const candidatesFromSnapshot = dispatcher.candidatesFromSnapshot;
pub const unixMillis = realNowMs;

/// 管理面/引擎共享的目录快照（定义在注入面，管理面无需依赖本引擎）。
pub const Snapshot = @import("gateway_core").dispatch.Snapshot;

pub const AttemptReport = health.AttemptReport;
pub const FailureClass = health.FailureClass;
pub const HealthState = health.HealthState;
pub const HealthTable = health.HealthTable;
pub const MemoryHealthTable = health.MemoryHealthTable;
pub const TpsSample = health.TpsSample;

pub const LatencyDigestTable = latency_digest.LatencyDigestTable;

pub const RateLimitSpec = ratelimit.RateLimitSpec;
pub const SlidingWindow = ratelimit.SlidingWindow;

pub const Attempt = retry.Attempt;
pub const AttemptOutcome = retry.AttemptOutcome;
pub const Failover = retry.Failover;
pub const FakeTimeControl = retry.FakeTimeControl;
pub const ModelRetryPolicies = retry.ModelRetryPolicies;
pub const RealTimeControl = retry.RealTimeControl;
pub const RetryLoop = retry.RetryLoop;
pub const RetryPolicy = retry.RetryPolicy;
pub const TimeControl = retry.TimeControl;
pub const runRetryLoop = retry.runRetryLoop;

pub const initial_explore_rate = selector.initial_explore_rate;
pub const initial_sticky_boost = selector.initial_sticky_boost;
pub const P2cSelector = selector.P2cSelector;
pub const Selector = selector.Selector;
pub const SelectorKind = selector.SelectorKind;
pub const validateRouteUnits = layer.validateUnits;
pub const WeightedRandom = selector.WeightedRandom;
pub const clampStickyBoost = selector.clampStickyBoost;

pub const DispatchStage = stage.DispatchStage;

pub const StickyEntry = sticky.StickyEntry;
pub const StickyKey = sticky.StickyKey;
pub const StickyTable = sticky.StickyTable;

pub const completion_ema_init = token_budget.completion_ema_init;
pub const TokenBudgetState = token_budget.TokenBudgetState;
pub const TokenHandle = token_budget.TokenHandle;

// ============================================================================
// 时钟 —— 真实墙钟与可注入时钟的统一表示
// ============================================================================

/// 毫秒时钟：生产用 [`Clock.real`]（`std.Io` 墙钟），测试注入 [`Clock.custom`]。
///
/// 本模块的所有装配点（`Dispatcher` / `MemoryHealthTable` / `SlidingWindow` /
/// `TokenBudgetState` / `LatencyDigestTable`）共用这一种表示，避免同一表达式在
/// 多处复制。`sticky::StickyTable` 有自己的一套约定（负值 → `u64::MAX`），但也
/// 用同一个类型。
pub const Clock = union(enum) {
    /// 真实墙钟（epoch 毫秒；负值钳到 0）。
    real: std.Io,
    /// 注入时钟：`call(context)` 返回 epoch 毫秒。
    custom: Custom,

    pub const Custom = struct {
        context: ?*anyopaque = null,
        call: *const fn (context: ?*anyopaque) u64,

        pub fn nowMs(self: Custom) u64 {
            return self.call(self.context);
        }
    };

    pub fn nowMs(self: Clock) u64 {
        return switch (self) {
            .real => |io| realNowMs(io),
            .custom => |custom| custom.nowMs(),
        };
    }

    /// 常量时钟（测试）：`value` 必须活得比时钟久（通常是测试里的 `var`）。
    pub fn fixed(value: *const u64) Clock {
        return .{ .custom = .{ .context = @ptrCast(@constCast(value)), .call = fixedNow } };
    }

    fn fixedNow(context: ?*anyopaque) u64 {
        const value: *const u64 = @ptrCast(@alignCast(context.?));
        return value.*;
    }
};

/// 真实墙钟的 epoch 毫秒（1970 前为负时钳到 0）。
pub fn realNowMs(io: std.Io) u64 {
    const millis = std.Io.Clock.real.now(io).toMilliseconds();
    return if (millis < 0) 0 else @intCast(millis);
}

test {
    _ = layer;
    std.testing.refAllDecls(@This());

    // 就地测试容器（嵌套 struct 内的 test 声明只有引用容器才会运行）：
    std.testing.refAllDecls(candidate.test_dispatch_tests_dispatch);
    std.testing.refAllDecls(dispatcher.test_dispatch_tests_concurrency);
    std.testing.refAllDecls(dispatcher.test_dispatch_tests_dispatch);
    std.testing.refAllDecls(dispatcher.test_dispatch_tests_dispatch_filters);
    std.testing.refAllDecls(dispatcher.test_dispatch_tests_ratelimit);
    std.testing.refAllDecls(health.test_dispatch_tests_concurrency);
    std.testing.refAllDecls(health.test_dispatch_tests_cooldown);
    std.testing.refAllDecls(health.test_dispatch_tests_dispatch);
    std.testing.refAllDecls(health.test_dispatch_tests_health_anneal);
    std.testing.refAllDecls(health.test_dispatch_tests_health_input_guard);
    std.testing.refAllDecls(health.test_dispatch_tests_health_latency);
    std.testing.refAllDecls(health.test_dispatch_tests_health_readout);
    std.testing.refAllDecls(health.test_dispatch_tests_health_streak);
    std.testing.refAllDecls(health.test_dispatch_tests_health_tps);
    std.testing.refAllDecls(health.test_dispatch_tests_health_digest_window);
    std.testing.refAllDecls(latency_digest.test_dispatch_tests_health_digest_window);
    std.testing.refAllDecls(ratelimit.test_dispatch_tests_concurrency);
    std.testing.refAllDecls(ratelimit.test_dispatch_tests_ratelimit);
    std.testing.refAllDecls(retry.test_dispatch_tests_budget);
    std.testing.refAllDecls(retry.test_dispatch_tests_channel_downgrade);
    std.testing.refAllDecls(retry.test_dispatch_tests_dispatch);
    std.testing.refAllDecls(retry.test_dispatch_tests_retry_policy);
    std.testing.refAllDecls(retry.test_dispatch_tests_retry_ownership);
    std.testing.refAllDecls(selector.test_dispatch_tests_dispatch);
    std.testing.refAllDecls(selector.test_dispatch_tests_p2c_selector);
    std.testing.refAllDecls(selector.test_dispatch_tests_p2c_token_load);
    std.testing.refAllDecls(selector.test_dispatch_tests_p2c_tps);
    std.testing.refAllDecls(selector.test_dispatch_tests_p2c_vs_brpc);
    std.testing.refAllDecls(selector.test_dispatch_tests_selector_recall);
    std.testing.refAllDecls(selector.test_dispatch_tests_selector_weighted);
    std.testing.refAllDecls(selector.test_dispatch_tests_sticky_prior);
    std.testing.refAllDecls(stage.test_dispatch_tests_assemble);
    std.testing.refAllDecls(stage.test_dispatch_tests_dispatch);
    std.testing.refAllDecls(stage.test_dispatch_tests_sticky_table);
    std.testing.refAllDecls(sticky.test_dispatch_tests_sticky_table);
    std.testing.refAllDecls(tdigest.test_dispatch_tests_tdigest);
    std.testing.refAllDecls(token_budget.test_dispatch_tests_token_budget);
}
