//! 冷却阶梯与空闲退火 —— `health` 父模块的 cooldown 子模块（第 4 步拆出，逻辑逐字
//! 不变）。
//!
//! 归属：Fatal 递增阶梯 [`cooldownDurationMs`] 与独立 429 阶梯
//! [`throttleCooldownDurationMs`]（幂律形状，共用私有 `SHAPE_EXPONENT`），以及冷却
//! 进入/退出（`startCooldown` / `finishCooldown`）与空闲退火 `annealStreak`。结果侧
//! 记账住在 `outcome` 子模块。

const std = @import("std");

const health = @import("../health.zig");
const outcome = @import("outcome.zig");

const ChannelOutcome = health.ChannelOutcome;
const HealthSetting = health.HealthSetting;
const HealthState = health.HealthState;

/// 冷却阶梯的形状指数 `p`（见 [`cooldownDurationMs`]）。
///
/// `p > 1` 凸 = 起步温和、后面陡（先慢后快）；`p < 1` 凹 = 起步陡。取 2.0：在
/// base=300ms / max=8s / N=12 下第一步只加 53ms（base 的 18%）—— 亚秒起步要求
/// “第一次失败几乎无惩罚”，幂律是达到该效果的最简形式。
const shape_exponent: f64 = 2.0;

/// 幂律阶梯的共享形状（[`cooldownDurationMs`] / [`throttleCooldownDurationMs`]）：
/// 把 `streak` 映射到 `[base, max]` 内的时长，在 `steps` 档到顶。
fn powerLawDurationMs(base: u64, max: u64, steps_in: f64, streak: u32) u64 {
    const steps = @max(steps_in, 1.0);
    const n = std.math.clamp(@as(f64, @floatFromInt(streak)), 0.0, steps);
    const ramp = std.math.pow(f64, n / steps, shape_exponent);
    const base_f: f64 = @floatFromInt(base);
    const max_f: f64 = @floatFromInt(max);
    const raw = base_f + (max_f - base_f) * ramp;
    return @trunc(std.math.clamp(raw, base_f, max_f));
}

/// 冷却时长随连续失败次数增长，逼近 `cooldown_max_ms` 上限。base/max 均为毫秒。
///
/// ```text
/// duration(n) = min(max_ms, base_ms + (max_ms - base_ms) × (n/N)^p)
/// 其中        N = cooldown_ramp_steps，p = SHAPE_EXPONENT
/// ```
///
/// **为什么是幂律**：`p = 2` 时函数严格凸 —— 向前（累积失败）步长递增，先慢后快；
/// 向后（`annealStreak` 逐窗口递减 streak）走同一条曲线回退，步长递减，先快后慢。
/// **一个公式服务两个方向**，恢复不需要单独的衰减律。
///
/// **为什么不用 tan**：tan 的 `φ(n) = n·π/(2N)` 用同一个 `N` 同时决定早期斜率与
/// 到顶点 —— 放慢起步需要更大的 `N`，但更大的 `N` 也把到顶点推后（N=40 时 20 档才
/// 到顶，前 9 步几乎不变，凸性被压平成直线）。幂律**把形状（p）与地平线（N）解耦**：
/// p 单独控制起步多温和，N 单独控制到顶多少档。
///
/// 默认阶梯（300ms → 8s，N=12，p=2）：0.35 → 0.51 → 0.78 → 1.16 → 1.64 → 2.23 →
/// 2.92 → 3.72 → 4.63 → 5.65 → 6.77 → 8.00s，步长 53 / 160 / 267 / 374 / 481 / 588
/// / 695 / 802 / 909 / 1016 / 1123 / 1230ms，严格递增。
///
/// 对 `n ≥ N`，`(n/N)^p ≥ 1` 被 `min(max, …)` 钳住，所以冷却时长永远 ≤ `max`。
pub fn cooldownDurationMs(cfg: *const HealthSetting, streak: u32) u64 {
    const base = cfg.cooldown_base_ms;
    const max = cfg.cooldown_max_ms;
    if (base == 0 or max == 0 or max <= base) return base;
    return powerLawDurationMs(base, max, @floatFromInt(@max(cfg.cooldown_ramp_steps, 1)), streak);
}

/// 独立的 429 阶梯 —— 冷却时长随 `throttle_streak` 增长，逼近 `throttle_max_ms`
/// 上限（与 Fatal 的 `cooldown_max_ms` 解耦）。
///
/// ```text
/// duration(n) = min(throttle_max_ms,
///              cooldown_base_ms + (throttle_max_ms - cooldown_base_ms)
///              × (n/THROTTLE_RAMP_STEPS)^p)   p = SHAPE_EXPONENT
/// ```
///
/// 形状同 [`cooldownDurationMs`]（复用幂律与 `SHAPE_EXPONENT`），但地平线固定在
/// `THROTTLE_RAMP_STEPS` = 4 档到顶 —— 429 是瞬时限流，阶梯短而陡；默认
/// 300ms → 1s 下是 343 → 475 → 693 → 1000ms（截断）。对 `n ≥ N`，`(n/N)^p ≥ 1`
/// 被钳住，所以时长永远 ≤ `throttle_max_ms`。
pub fn throttleCooldownDurationMs(cfg: *const HealthSetting, streak: u32) u64 {
    const base = cfg.cooldown_base_ms;
    const max = cfg.throttle_max_ms;
    if (base == 0 or max == 0 or max <= base) return base;
    return powerLawDurationMs(base, max, @floatFromInt(@max(outcome.throttle_ramp_steps, 1)), streak);
}

/// 进入冷却，并把每个结果类统一钳到 `cooldown_max_ms`。
///
/// 连续 401/403 升级与其他致命失败走 Fatal 阶梯（`cooldown_streak` →
/// [`cooldownDurationMs`]）；429 走独立阶梯（`throttle_streak` →
/// [`throttleCooldownDurationMs`]），有 Retry-After 提示时直接覆盖阶梯（钳到
/// `cooldown_max_ms`）。任何冷却都不会超过配置上限。
pub fn startCooldown(
    st: *HealthState,
    cfg: *const HealthSetting,
    now_ms: u64,
    outcome_value: ChannelOutcome,
    retry_after_ms: ?u64,
) void {
    const max_ms = cfg.cooldown_max_ms;
    const requested_ms: u64 = switch (outcome_value) {
        .fatal => blk: {
            if (st.unauthorized_run >= outcome.unauthorized_escalation_threshold) {
                st.cooldown_streak += 1;
                break :blk max_ms;
            }
            // 先取当前 streak 的档位再自增：第一次失败 = 第 0 档 = base，与幂律阶梯
            // 文档一致（第 k 次失败落在第 k-1 档）。
            const ladder_ms = cooldownDurationMs(cfg, st.cooldown_streak);
            st.cooldown_streak += 1;
            break :blk ladder_ms;
        },
        .throttled => blk: {
            // 429 是上游发起的限流，不是渠道故障：独立阶梯 343→475→693→1000ms
            //（默认范围），且不写 `cooldown_streak`。有 Retry-After 提示时直接覆盖
            // 阶梯 —— 上游比本地估计更清楚该等多久。
            st.throttle_streak += 1;
            const ladder_ms = throttleCooldownDurationMs(cfg, st.throttle_streak);
            break :blk if (retry_after_ms) |hint_ms| @min(hint_ms, max_ms) else ladder_ms;
        },
        // Neutral 永远走不到这里（apply_outcome 提前返回）；保守取 base。
        .neutral, .success => blk: {
            const ladder_ms = cooldownDurationMs(cfg, st.cooldown_streak);
            st.cooldown_streak += 1;
            break :blk ladder_ms;
        },
    };

    const d = @min(requested_ms, max_ms);
    if (d == 0) return;

    st.last_cooling_outcome = outcome_value;
    st.request_count = 0;
    st.ramp_exited = false;
    st.cooldown_until_ms = now_ms + d;
}

/// 结束冷却 —— phase0 `finishCooldownLocked`：清冷却并挂上慢启动斜坡。`now_ms`
/// 成为退火锚点：若渠道随后保持空闲，两个 streak 账本按同样大小的 base 窗口衰减。
pub fn finishCooldown(st: *HealthState, now_ms: u64) void {
    st.cooldown_until_ms = 0;
    st.request_count = 0;
    st.ramp_exited = false;
    st.ramp_pending = true;
    st.anneal_since_ms = now_ms;
}

/// 空闲退火 —— 冷却过期后若流量持续缺席，`cooldown_streak` 与 `throttle_streak`
/// 都随时间线性下降（复用同一个 base 窗口，不引入新配置）。
///
/// 退火窗口复用 `cooldown_base_ms`：每满一个窗口两个账本各降 1（饱和到 0），余数
/// 结转到下次结算。活跃流量本身会通过 `apply_outcome` 的 Success 分支递减两个账本
/// 并清除锚点，所以退火只处理“静默”渠道；锚点为 0（发生过成功）时休眠，直到下一次
/// 冷却结束设置新锚点。
///
/// 只在读路径（`isSelectable`）惰性调用 —— record 本身是活跃事件，不需要退火。
pub fn annealStreak(st: *HealthState, cfg: *const HealthSetting, now_ms: u64) void {
    if (st.cooldown_until_ms != 0 or
        st.anneal_since_ms == 0 or
        (st.cooldown_streak == 0 and st.throttle_streak == 0))
    {
        return;
    }
    const window_ms = cfg.cooldown_base_ms;
    if (window_ms == 0) return;
    const steps = (now_ms -| st.anneal_since_ms) / window_ms;
    if (steps == 0) return;
    // steps 是退火窗口数；streak 账本是 u32，任何装不进 u32 的步数都已超过任何
    // streak 并把它们抽干 —— 饱和而不是截断回绕。
    const steps_u32: u32 = std.math.cast(u32, steps) orelse std.math.maxInt(u32);
    st.cooldown_streak = st.cooldown_streak -| steps_u32;
    st.throttle_streak = st.throttle_streak -| steps_u32;
    st.anneal_since_ms += steps * window_ms;
    if (st.cooldown_streak == 0 and st.throttle_streak == 0) {
        st.anneal_since_ms = 0;
    }
}
