//! 预设准入链 —— `Shape` 与每种形态挂载的门禁。
//!
//! `crates/gateway-facade/src/preset.rs` 的移植。这三种形态是
//! 受支持的进程配置：
//!
//! - `Relay`：完整链，消费者提供配额门禁时安装。
//! - `NoBilling`：不含配额的完整链（注入的配额门禁会被丢弃，
//!   因此该形态是明确决策，而非一厢情愿）。
//! - `Open`：仅解析模型 —— 调用方自行在前置入口处理认证。
//!
//! `gate_names` 是消费者可以按名称移除的门禁名称并集；它与每个门禁的
//! `name()` 保持同步。

const std = @import("std");
const gateway_core = @import("gateway_core");
const gateway_gate = @import("gateway_gate");

const Allocator = std.mem.Allocator;

pub const Shape = enum { relay, no_billing, open };

pub const gate_names = [_][]const u8{
    "auth",
    "state",
    "model",
    "model-parse",
    "group_model",
    "quota",
    "ratelimit",
    "graylist",
};

/// 预设构建的门禁与已装配数据面共享的运行时状态。
///
/// 由构建器创建并交给 [`RuntimeKnobs`]，因此通过旋钮重新调参会立即对链
/// 实际运行的同一组门禁实例生效。
pub const GateParts = struct {
    rate_limiter: *gateway_gate.RateLimiter,
    graylist: gateway_gate.graylist.GrayListStateHandle,
    ip_policy: gateway_gate.IpPolicyHandle,
};

/// 为 `shape` 构建准入链。
///
/// 配额门禁插在组门禁之后、限流之前，位置与历史链完全一致；`null` = 未安装。
pub fn buildGateChain(
    allocator: Allocator,
    shape: Shape,
    tokens: gateway_gate.TokenSnapshotHandle,
    users: gateway_gate.UserSnapshotHandle,
    groups: gateway_gate.GroupSnapshotHandle,
    quota_gate: ?*gateway_gate.QuotaGate,
    grant_gate: ?*gateway_gate.GrantGate,
    ledger: ?gateway_core.Ledger,
    parts: GateParts,
) Allocator.Error!*gateway_gate.GateChain {
    const chain = try allocator.create(gateway_gate.GateChain);
    chain.* = gateway_gate.GateChain.init(allocator);
    if (ledger) |active| _ = chain.withLedger(active);

    // Open：只解析模型，不执行其他操作。其他所有内置门禁都会读取 token
    //（白名单 / 限流作用域 / 灰名单键），因此无 token 的链不能包含它们；
    // 调用方的前置入口负责该策略。
    if (shape == .open) {
        const parse_gate = try allocator.create(gateway_gate.ModelParseGate);
        parse_gate.* = .{};
        _ = try chain.push(gateway_gate.ModelParseGate, parse_gate);
        return chain;
    }

    // 基础准入按身份、状态、模型和群组顺序解析。
    const auth_gate = try allocator.create(gateway_gate.AuthGate);
    auth_gate.* = gateway_gate.AuthGate.init(tokens);
    _ = try chain.push(gateway_gate.AuthGate, auth_gate);

    const state_gate = try allocator.create(gateway_gate.StateGate);
    state_gate.* = gateway_gate.StateGate.init(users, parts.ip_policy);
    _ = try chain.push(gateway_gate.StateGate, state_gate);

    const model_gate = try allocator.create(gateway_gate.ModelGate);
    model_gate.* = .{};
    _ = try chain.push(gateway_gate.ModelGate, model_gate);

    const group_gate = try allocator.create(gateway_gate.GroupModelGate);
    group_gate.* = gateway_gate.GroupModelGate.init(groups);
    _ = try chain.push(gateway_gate.GroupModelGate, group_gate);

    // 权益闸门挂在组模型闸门之后做覆盖判定：命中则本次请求按 Grant 准入与计价，
    // 未命中回落到原有的组路径（新旧双读）。
    if (grant_gate) |grant| _ = try chain.push(gateway_gate.GrantGate, grant);

    // 配额位于组门禁之后、限流之前；只有携带价格表和结算链的形态才会获得它。
    if (shape == .relay) {
        if (quota_gate) |quota| _ = try chain.push(gateway_gate.QuotaGate, quota);
    }

    const rate_gate = try allocator.create(gateway_gate.RateLimitGate);
    rate_gate.* = gateway_gate.RateLimitGate.init(parts.rate_limiter);
    _ = try chain.push(gateway_gate.RateLimitGate, rate_gate);

    const gray_gate = try allocator.create(gateway_gate.GrayListGate);
    gray_gate.* = gateway_gate.GrayListGate.init(parts.graylist);
    _ = try chain.push(gateway_gate.GrayListGate, gray_gate);

    return chain;
}
