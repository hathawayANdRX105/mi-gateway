//! `gateway_assembly` —— 进程唯一需要依赖的模块。
//!
//! `crates/gateway-facade` 的移植。它负责装配*策略*（链顺序、
//! 共享实例、插入点和旋钮接口），并重新导出消费者可能直接命名的
//! 词汇表与引擎类型，因此进程只需导入本模块以及自己的存储/配置，
//! 无需导入其他模块。
//!
//! ## 依赖规则
//!
//! `gateway_assembly` 依赖所有引擎。任何模块都不得反向依赖它：
//! 管理面（`api`、`http`）从不导入它，数据面进程
//! （`apps/gateway/`）只将它作为唯一的 `gateway_*` 模块导入。
//!
//! ## 不负责的内容
//!
//! - 请求路径逻辑（由各引擎负责），
//! - 数据加载（由进程的目录加载器负责），
//! - 进程形态（本模块不知道自身是否以嵌入方式运行）。

const std = @import("std");

pub const config = @import("config.zig");
pub const preset = @import("preset.zig");
pub const plane = @import("plane.zig");
pub const builder = @import("builder.zig");

// ── 装配接口 ──────────────────────────────────────────────────────────────
pub const Config = config.Config;
pub const Components = config.Components;
pub const Context = config.Context;
pub const State = config.State;
pub const Settle = config.Settle;
pub const ResponseCacheTuning = config.ResponseCacheTuning;
pub const RuntimeKnobs = config.RuntimeKnobs;
pub const Gateway = plane.Gateway;
pub const GatewayBuilder = builder.GatewayBuilder;
pub const Shape = preset.Shape;
pub const gate_names = preset.gate_names;

// ── 从共享核心重新导出的词汇表 ───────────────────────────────────────────
pub const RetryPolicy = @import("gateway_core").RetryPolicy;
pub const HealthSetting = @import("gateway_core").HealthSetting;
pub const SelectorKind = @import("gateway_core").SelectorKind;
pub const Timeouts = @import("gateway_core").Timeouts;
pub const Snapshot = @import("gateway_core").Snapshot;
pub const ChannelRecord = @import("gateway_core").ChannelRecord;
pub const ChannelKey = @import("gateway_core").ChannelKey;
pub const ChannelSettings = @import("gateway_core").ChannelSettings;
pub const RouteUnitRecord = @import("gateway_core").RouteUnitRecord;
pub const GroupRecord = @import("gateway_core").GroupRecord;
pub const TokenRecord = @import("gateway_core").TokenRecord;
pub const UserRecord = @import("gateway_core").UserRecord;
pub const UsageEvent = @import("gateway_core").UsageEvent;
pub const SyncMeta = @import("gateway_core").SyncMeta;
pub const DateTime = @import("gateway_core").DateTime;
pub const status_enabled = @import("gateway_core").status_enabled;

pub const Ledger = @import("gateway_core").Ledger;
pub const PriceTable = @import("gateway_core").PriceTable;
pub const SettleSink = @import("gateway_core").SettleSink;
pub const Hold = @import("gateway_core").Hold;
/// 内部计费单位与美元的换算率（`500_000` 单位 = $1）。宿主把 `UsageEvent.cost`
/// 写成 `usage_logs.cost` 的美元值时必须使用这一来源，不能另写字面量。
pub const internal_units_per_dollar = @import("gateway_core").gate.internal_units_per_dollar;

pub const ModelPrice = @import("gateway_core").ModelPrice;

// ── 门禁词汇表（快照由加载器填充） ────────────────────────────────────────
pub const TokenSnapshot = @import("gateway_gate").TokenSnapshot;
pub const TokenEntry = @import("gateway_gate").TokenEntry;
pub const QuotaGate = @import("gateway_gate").QuotaGate;
pub const UserSnapshot = @import("gateway_gate").UserSnapshot;
pub const GroupSnapshot = @import("gateway_core").gate.GroupSnapshot;
pub const GrantSnapshot = @import("gateway_core").gate.GrantSnapshot;
pub const GrantEntry = @import("gateway_core").gate.GrantEntry;
pub const GrantPrice = @import("gateway_core").gate.GrantPrice;
pub const GrantBudget = @import("gateway_core").gate.GrantBudget;
pub const GroupEntry = @import("gateway_core").gate.GroupEntry;
pub const QuotaSnapshot = @import("gateway_gate").QuotaSnapshot;
pub const PricingSnapshot = @import("gateway_gate").PricingSnapshot;
pub const PriceRow = @import("gateway_gate").PriceRow;
pub const IpPolicy = @import("gateway_gate").IpPolicy;
pub const SharedSnapshot = @import("gateway_gate").snapshot.SharedSnapshot;

pub const TokenSnapshotHandle = @import("gateway_gate").TokenSnapshotHandle;
pub const UserSnapshotHandle = @import("gateway_gate").UserSnapshotHandle;
pub const GroupSnapshotHandle = @import("gateway_gate").GroupSnapshotHandle;
pub const GrantSnapshotHandle = @import("gateway_gate").GrantSnapshotHandle;
pub const GrantGate = @import("gateway_gate").GrantGate;
pub const QuotaSnapshotHandle = @import("gateway_gate").QuotaSnapshotHandle;
pub const PricingSnapshotHandle = @import("gateway_gate").PricingSnapshotHandle;
pub const IpPolicyHandle = @import("gateway_gate").IpPolicyHandle;

// ── 消费者自定义阶段所需的管线词汇表 ──────────────────────────────────────
pub const Pipeline = @import("gateway_pipeline").Pipeline;
pub const Router = @import("gateway_pipeline").Router;
pub const Stage = @import("gateway_pipeline").Stage;
pub const StageError = @import("gateway_pipeline").StageError;
pub const StageOutcome = @import("gateway_pipeline").StageOutcome;
pub const StageRunOutcome = @import("gateway_pipeline").StageRunOutcome;
pub const RequestCtx = @import("gateway_pipeline").RequestCtx;
pub const RequestMeta = @import("gateway_pipeline").RequestMeta;
pub const Response = @import("gateway_pipeline").Response;
pub const Body = @import("gateway_pipeline").Body;
pub const ByteStream = @import("gateway_pipeline").ByteStream;
pub const PipeStream = @import("gateway_pipeline").PipeStream;
pub const Header = @import("gateway_pipeline").Header;
pub const errorToResponse = @import("gateway_pipeline").errorToResponse;
pub const buildRouter = @import("gateway_pipeline").buildRouter;

// ── 进程可以合法直接命名的引擎类型 ────────────────────────────────────────
pub const Egress = @import("gateway_forward").Egress;
pub const DirectEgress = @import("gateway_forward").DirectEgress;
pub const ForwardStage = @import("gateway_forward").ForwardStage;
pub const ProxyPool = @import("gateway_proxy").ProxyPool;
pub const ProxyNode = @import("gateway_proxy").ProxyNode;
pub const ProxySnapshot = @import("gateway_proxy").ProxySnapshot;
pub const FilterConfig = @import("gateway_security").FilterConfig;
pub const ResponseCache = @import("gateway_cache").ResponseCache;
pub const MemoryLedger = @import("gateway_metering").ledger.MemoryLedger;
pub const priceOf = @import("gateway_metering").pricing.priceOf;

test {
    std.testing.refAllDecls(@This());
}
