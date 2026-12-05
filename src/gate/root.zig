//! # gateway_gate —— 过滤层（auth / state / quota / ratelimit / model / graylist /
//! concurrency）
//!
//! 请求主路径的**过滤层**，按 Tower / Axum 中间件的洋葱模型设计。闸门失败 →
//! `ShortCircuit`，派发永不进入（只有 `Rejection.auth_skipped` 这个装配错误映射
//! 500）。
//!
//! ## 模块地图（七个闸门，一次调用全部走完）
//!
//! | 模块 | 闸门 | 失败码 |
//! |------|------|--------|
//! | [`auth`]        | ① key 哈希查询 + auth_version | INVALID_API_KEY / TOKEN_EXPIRED |
//! | [`state`]       | ② enabled / 过期 / IP 白名单 / 用户禁用 | USER_DISABLED / IP_NOT_ALLOWED |
//! | [`model`]       | ③ token.allowed_models 白名单（外加组级模型闸门） | MODEL_FORBIDDEN |
//! | [`quota`]       | ④ 余额与估算成本 | INSUFFICIENT_QUOTA |
//! | [`ratelimit`]   | ⑤ 每密钥 / 每分组 RPM | RATE_LIMITED |
//! | [`graylist`]    | ⑥ 连续失败封禁 | GRAYLISTED |
//! | [`concurrency`] | ⑦ 派发后，每通道信号量（满槽不排队；ctx 析构时归还） | RATE_LIMITED (429) |
//! | [`snapshot`]    | （数据源）身份 / 额度 / IP 策略 | CATALOG_NOT_READY |
//!
//! ```text
//! 请求 → auth → state → model → group_model → quota → ratelimit → graylist
//!                                              ↓ （派发后）
//!                                       并发
//!          ↑ 所有查询都命中本地内存快照，零跨网络调用
//! ```
//!
//! ## Rust → Zig 的 API 对应
//!
//! - `async fn check(&self, &mut GateCtx) -> Result<(), Rejection>` →
//!   `fn check(self, *GateCtx) anyerror!?Rejection`（`null` = 放行）。
//! - 构造函数 `new` → `init`；`Arc<ArcSwap<T>>` → `*SharedSnapshot(T)`（见 [`snapshot`]）。
//! - 记录视图 trait（`UserView` / `TokenView`）→ 同名命名空间的自由函数。
//! - `rewrite_body` → [`rewriteBody`]。

const std = @import("std");

pub const auth = @import("auth.zig");
pub const chain = @import("chain.zig");
pub const concurrency = @import("concurrency.zig");
/// Rust 的 `error` 模块；`error` 是 Zig 关键字，故用引号标识符保留原名。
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

pub const GroupModelGate = model.GroupModelGate;
pub const GrantGate = grant.GrantGate;
pub const ModelGate = model.ModelGate;
pub const ModelParseGate = model.ModelParseGate;

pub const QuotaGate = quota.QuotaGate;

pub const LimitScope = ratelimit.LimitScope;
pub const RateLimitGate = ratelimit.RateLimitGate;
pub const RateLimiter = ratelimit.RateLimiter;

pub const InjectSpec = rewrite.InjectSpec;
pub const rewriteBody = rewrite.rewriteBody;

pub const StateGate = state.StateGate;

// snapshot 重导出
pub const IpPolicy = snapshot.IpPolicy;
pub const PriceRow = snapshot.PriceRow;
pub const PricingSnapshot = snapshot.PricingSnapshot;
pub const QuotaSnapshot = snapshot.QuotaSnapshot;
pub const GroupSnapshotHandle = snapshot.GroupSnapshotHandle;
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
// 测试与实现同文件：各功能文件末尾的 `test_*` 容器由本模块的 import 图发现。
// ============================================================================

test {
    std.testing.refAllDecls(@This());
}
