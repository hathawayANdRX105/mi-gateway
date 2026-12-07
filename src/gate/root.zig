//! # gateway_gate —— 过滤层（auth / state / quota / ratelimit / model / graylist /
//! concurrency）
//!
//! 请求主路径的**过滤层**，按洋葱式中间件模型设计。闸门失败 →
//! `ShortCircuit`，派发永不进入（只有 `Rejection.auth_skipped` 这个装配错误映射
//! 500）。
//!
//! ## 模块地图（七个闸门，一次调用全部走完）
//!
//! | 模块 | 闸门 | 失败码 |
//! |------|------|--------|
//! | [`auth`]        | ① key 哈希查询 + auth_version | INVALID_API_KEY / TOKEN_EXPIRED |
//! | [`state`]       | ② enabled / 过期 / IP 白名单 / 用户禁用 | USER_DISABLED / IP_NOT_ALLOWED |
//! | [`model`]       | ③ token.allowed_models 白名单 | MODEL_FORBIDDEN |
//! | [`quota`]       | ④ 余额与估算成本 | INSUFFICIENT_QUOTA |
//! | [`ratelimit`]   | ⑤ 每密钥 / 每分组 RPM | RATE_LIMITED |
//! | [`graylist`]    | ⑥ 连续失败封禁 | GRAYLISTED |
//! | [`concurrency`] | ⑦ 派发后，每通道信号量（满槽不排队；ctx 析构时归还） | RATE_LIMITED (429) |
//! | [`snapshot`]    | （数据源）身份 / 额度 / IP 策略 | CATALOG_NOT_READY |
//!
//! ```text
//! 请求 → auth → state → model → quota → ratelimit → graylist
//!                                              ↓ （派发后）
//!                                       并发
//!          ↑ 所有查询都命中本地内存快照，零跨网络调用
//! ```
//!
//! ## API 约定
//!
//! - `check(self, *GateCtx) anyerror!?Rejection`（`null` = 放行）。
//! - 构造函数 `init`；共享快照句柄是 `*SharedSnapshot(T)`（见 [`snapshot`]）。
//! - 记录视图 `UserView` / `TokenView` 是同名命名空间下的自由函数。
//! - 请求体重写入口是 [`rewriteBody`]。

const std = @import("std");

pub const auth = @import("auth.zig");
pub const chain = @import("chain.zig");
pub const concurrency = @import("concurrency.zig");
/// `error` 模块；`error` 是 Zig 关键字，故用引号标识符保留原名。
pub const errors = @import("error.zig");
pub const graylist = @import("graylist.zig");
pub const grant = @import("grant.zig");
pub const model = @import("model.zig");
pub const quota = @import("quota.zig");
pub const ratelimit = @import("ratelimit.zig");
pub const rewrite = @import("rewrite.zig");
pub const snapshot = @import("snapshot.zig");
pub const state = @import("state.zig");

pub const AuthGate = auth.AuthGate;
pub const sha256 = auth.sha256;

pub const Gate = chain.Gate;
pub const GateChain = chain.GateChain;
pub const GateCtx = chain.GateCtx;
pub const Gated = chain.Gated;
pub const TokenInfo = chain.TokenInfo;
pub const UserInfo = chain.UserInfo;

pub const ConcurrencyGate = concurrency.ConcurrencyGate;
pub const ConcurrencyState = concurrency.ConcurrencyState;

pub const Rejection = errors.Rejection;
pub const rejectionToResponse = errors.rejectionToResponse;

pub const block_duration = graylist.block_duration;
pub const fail_streak_threshold = graylist.fail_streak_threshold;
pub const FailEntry = graylist.FailEntry;
pub const GrayListGate = graylist.GrayListGate;
pub const GrayListState = graylist.GrayListState;
pub const streak_window = graylist.streak_window;

pub const GrantGate = grant.GrantGate;
pub const ModelGate = model.ModelGate;
pub const ModelParseGate = model.ModelParseGate;

pub const QuotaGate = quota.QuotaGate;

pub const LimitScope = ratelimit.LimitScope;
pub const RateLimitGate = ratelimit.RateLimitGate;
pub const RateLimiter = ratelimit.RateLimiter;
pub const RequestRateLimits = ratelimit.RequestRateLimits;

pub const InjectSpec = rewrite.InjectSpec;
pub const rewriteBody = rewrite.rewriteBody;

pub const StateGate = state.StateGate;

// snapshot 重导出
pub const IpPolicy = snapshot.IpPolicy;
pub const PriceRow = snapshot.PriceRow;
pub const PricingSnapshot = snapshot.PricingSnapshot;
pub const QuotaSnapshot = snapshot.QuotaSnapshot;
pub const GrantSnapshotHandle = snapshot.GrantSnapshotHandle;
pub const IpPolicyHandle = snapshot.IpPolicyHandle;
pub const PricingSnapshotHandle = snapshot.PricingSnapshotHandle;
pub const QuotaSnapshotHandle = snapshot.QuotaSnapshotHandle;
pub const TokenSnapshotHandle = snapshot.TokenSnapshotHandle;
pub const UserSnapshotHandle = snapshot.UserSnapshotHandle;
pub const TokenEntry = snapshot.TokenEntry;
pub const TokenSnapshot = snapshot.TokenSnapshot;
pub const UserSnapshot = snapshot.UserSnapshot;

// ============================================================================
// 测试与实现同文件：各功能文件的 `test_*` 容器在此统一引用，
// 文件内不再各自声明 `test` 块；文件级（非容器内）的 test 声明由
// `refAllDecls(@This())` 经 import 图发现。
// ============================================================================

test {
    std.testing.refAllDecls(@This());

    // 就地测试容器（嵌套 struct 内的 test 声明只有引用容器才会运行）：
    std.testing.refAllDecls(auth.test_gate_tests_gate);
    std.testing.refAllDecls(chain.test_gate_tests_gate);
    std.testing.refAllDecls(chain.test_gate_tests_quota_prehold);
    std.testing.refAllDecls(concurrency.test_gate_tests_gate);
    std.testing.refAllDecls(graylist.test_gate_tests_gate);
    std.testing.refAllDecls(quota.test_gate_tests_gate);
    std.testing.refAllDecls(quota.test_gate_tests_quota_estimate_unit);
    std.testing.refAllDecls(quota.test_gate_tests_quota_prehold);
    std.testing.refAllDecls(ratelimit.test_gate_tests_gate);
    std.testing.refAllDecls(rewrite.test_gate_tests_rewrite_body);
    std.testing.refAllDecls(snapshot.test_gate_tests_gate);
    std.testing.refAllDecls(state.test_gate_tests_gate);
}
