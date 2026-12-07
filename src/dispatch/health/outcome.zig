//! 结果分类与记账 —— `health` 父模块的 outcome 子模块（第 4 步拆出；逻辑不变）。
//!
//! 归属：引擎侧负载 [`FailureClass`] 与 [`AttemptReport`]、429 阶梯常量，以及
//! `classify`（状态码 → 结果，含 401/403 连续升级）与 `applyOutcome`（记账入口：
//! EWMA 观测、冷却、慢启动）。共享词汇（`ChannelOutcome` / `TpsSample` / EWMA 常量）
//! 住在词汇 crate（`gateway_core`）并由父模块重导出。阶梯时长本身住在
//! `cooldown` 子模块。

const std = @import("std");

const health = @import("../health.zig");
const cooldown = @import("cooldown.zig");

const ChannelOutcome = health.ChannelOutcome;
const HealthSetting = health.HealthSetting;
const HealthState = health.HealthState;
const TpsSample = health.TpsSample;

/// 可重试错误分类 —— 决定状态机是否退避到下一个候选。健康分类与重试决策相互独立：
/// 健康看上游状态码，重试看客户端可恢复性。
pub const FailureClass = enum {
    /// 传输层失败（超时/连接）→ 换候选并重试。
    retryable,
    /// 客户端或凭据问题（4xx）→ 不重试。
    fatal,
};

/// 429 的 EWMA 观测（轻度降权，不致命）。
pub const throttled_observation: f64 = 0.7;
/// 连续 401/403 达到该次数即升级为 Fatal。
pub const unauthorized_escalation_threshold: u32 = 3;

/// 独立 429 阶梯的地平线 N（步数）：第 N 次连续 429 达到 `throttle_max_ms`（见
/// [`throttleCooldownDurationMs`](cooldown.throttleCooldownDurationMs)）。
/// 429 是瞬时限流，所以阶梯刻意短而陡：固定 4 档（无配置旋钮）—— 比 Fatal 曲线
///（N=12）短得多，避免为持续被限流的渠道烧掉长冷却；Retry-After 提示覆盖是 429
/// 时长的主要机制。
pub const throttle_ramp_steps: u32 = 4;

/// 健康结果 —— `Result<u16, FailureClass>` 的 Zig 形状（Zig 的 error 不携带负载，
/// 所以成功状态码与失败分类都作为值）。
pub const HealthOutcome = union(enum) {
    value: u16,
    failure: FailureClass,
};

/// 一次尝试的健康上报负载 —— `MemoryHealthTable.record` / `Dispatcher.report` 的统一结构。
/// 构造函数不钳值：非物理负载（如 NaN/Inf/≤0 的吞吐样本）在 `MemoryHealthTable` 摄入边界
///（`record` / `recordTps` 的守卫）丢弃；负载只负责携带。
pub const AttemptReport = struct {
    /// `ok(status)` 按状态码分类；`err(class)` 传输/客户端失败。
    outcome: HealthOutcome,
    /// 本次尝试的上游往返延迟（ms）；失败或无观测 = null。
    latency_ms: ?u32 = null,
    /// 上游 429 的 `Retry-After` 提示（ms）；只对 Throttled 有意义，其余丢弃。
    retry_after_ms: ?u64 = null,
    /// 生成吞吐样本（tok/s）；非流式/中断流/未计算 = null。
    tps: ?TpsSample = null,

    /// 构造基础上报（`tps` 默认 null）；需要吞吐样本时链式 [`withTps`]。
    pub fn init(outcome: HealthOutcome, latency_ms: ?u32, retry_after_ms: ?u64) AttemptReport {
        return .{ .outcome = outcome, .latency_ms = latency_ms, .retry_after_ms = retry_after_ms };
    }

    /// 附上生成吞吐样本（消费 self，返回带 tps 的新值）。
    pub fn withTps(self: AttemptReport, sample: TpsSample) AttemptReport {
        var out = self;
        out.tps = sample;
        return out;
    }
};

/// 按结果分类并记账，保留既有结果、健康分、冷却与慢启动语义。
/// `retry_after_ms`：上游 429 的 `Retry-After` 提示（ms）—— 只在结果被分类为
/// Throttled 时作为覆盖传给冷却阶梯（钳到 `cooldown_max_ms`）；其他结果丢弃。
pub fn applyOutcome(
    st: *HealthState,
    result: HealthOutcome,
    cfg: *const HealthSetting,
    now_ms: u64,
    retry_after_ms: ?u64,
) void {
    if (!cfg.enabled) return;

    // 先结算已过期的冷却（过期后的结果干净地重新进入慢启动斜坡）。
    if (st.cooldown_until_ms != 0 and !st.isCooling(now_ms)) {
        cooldown.finishCooldown(st, now_ms);
    }

    const outcome = classify(st, result);

    // 成功先恢复 streak；致命与限流惩罚统一留给后面的冷却阶段。
    switch (outcome) {
        .success => {
            // 活跃事件重新武装周期：清除退火锚点，空闲窗口从零重算。
            st.anneal_since_ms = 0;
            // 冷却过期后的干净成功递减冷却 streak（下次失败从更短的时长起步）。
            if (st.cooldown_streak > 0 and st.cooldown_until_ms == 0) {
                st.cooldown_streak -= 1;
            }
            // 独立 429 账本同样递减：成功证明限流已缓解。
            if (st.throttle_streak > 0 and st.cooldown_until_ms == 0) {
                st.throttle_streak -= 1;
            }
        },
        // Neutral（400/404/孤立 401）：渠道无过错 —— 不改分数、不记请求数、不冷却；
        // 下面观测分支提前返回。
        // 所有 Fatal / Throttled 惩罚都由 startCooldown 承担，所以这里不需要累计
        // 计数器。
        .neutral, .fatal, .throttled => {},
    }

    // EWMA 观测。Neutral 在这里提前返回（不改分数 / 不记请求数 / 不冷却）。
    const observation: f64 = switch (outcome) {
        .success => 1.0,
        .fatal => 0.0,
        .throttled => throttled_observation,
        .neutral => return,
    };

    st.request_count += 1;
    st.ramp_pending = false;

    // 真实失败立即退出斜坡。
    if (outcome == .fatal) {
        st.ramp_exited = true;
    }

    // MinRequests 之前不更新 EWMA（信任新渠道）。
    if (st.request_count > cfg.min_requests) {
        // 更新前按 Δt 把分数向默认值老化（`score_decay_tau_ms` 时间常数）：空闲
        // 渠道的旧惩罚随时间过期；半衰期 T½ = τ·ln2。
        const prior = health.ageEwmaScore(st, cfg, now_ms);
        st.ewma_score = cfg.alpha * observation + (1.0 - cfg.alpha) * prior;
        if (st.ewma_score < cfg.min_score) st.ewma_score = cfg.min_score;
        st.score_updated_at_ms = now_ms;
    }

    // 任何致命/限流结果立即进入冷却 —— 不再有“连续 N 次”阈值。完整惩罚强度来自
    // 时长阶梯（Fatal 300ms → 8s；429 300ms → 1s）：第一次失败只移除 base 档
    //（Fatal 300ms、首个 429 档 343ms；很快回来）；只有反复命中才拉长时长。若保留
    // 阈值，坏渠道在计数累积期间仍会收到流量，而重试（mark_tried 保证同一请求内
    // 不重选同一单元）永远观察不到“持续失败”，没人填那个窗口。
    if (outcome == .fatal or outcome == .throttled) {
        cooldown.startCooldown(st, cfg, now_ms, outcome, retry_after_ms);
    }
}

/// 分类 —— phase0 `classifyChannelOutcomeUnlocked` + `UnauthorizedRun` 升级。
/// 401/403 有单独分支（P1-A）：孤立的凭据错误保持 Neutral 语义（渠道无过错、分数
/// 不变），但计入 `unauthorized_run`；连续达到阈值 → Fatal。其他分支（成功/429/5xx/
/// 其他 4xx/传输/客户端错误）都重置它。
pub fn classify(st: *HealthState, result: HealthOutcome) ChannelOutcome {
    switch (result) {
        .value => |status| {
            if (status == 401 or status == 403) {
                if (st.unauthorized_run < unauthorized_escalation_threshold) {
                    st.unauthorized_run += 1;
                }
                return if (st.unauthorized_run >= unauthorized_escalation_threshold)
                    .fatal
                else
                    .neutral;
            }
            st.unauthorized_run = 0;
            return classifyChannelOutcome(status);
        },
        .failure => |class| {
            st.unauthorized_run = 0;
            // 传输层失败（超时/连接）→ 渠道当前不可用；客户端问题 → 渠道无过错。
            return switch (class) {
                .retryable => .fatal,
                .fatal => .neutral,
            };
        },
    }
}

/// 状态码 → 结果（401/403 的连续升级由 [`classify`] 处理）。
pub fn classifyChannelOutcome(status: u16) ChannelOutcome {
    if (status >= 200 and status <= 299) return .success;
    if (status == 429) return .throttled;
    if (status >= 500 and status <= 599) return .fatal;
    // 其他 4xx（400/404/422 等）：渠道无过错，不改分数。
    return .neutral;
}
