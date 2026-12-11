//! # gateway_core —— 网关数据面的词汇与端口
//!
//! 每个数据面消费方共享的唯一真源：引擎传递这些类型，管理面点名它们却不依赖任何
//! 引擎，`gateway-facade` 重导出整个面，消费方只依赖一个模块。
//!
//! 这里只有两类东西：
//!
//! - **词汇**：双方传递的纯数据 —— 目录记录、快照、重试策略、超时、健康与计量
//!   词汇、代理节点、协议方言、用量事件、错误码表。
//! - **端口**：管理面对运行中数据面执行的少量操作（账本、结算 sink、价格表、
//!   派发/健康/代理池句柄）。引擎保留自己更丰富的接口；这里只有消费方真正调用
//!   的东西。
//!
//! ## 依赖纪律（硬规则）
//!
//! 只有纯数据与纯序列化依赖（JSON、base64、Uri、时间戳、错误文本）。禁用
//! 任何引擎模块 —— 正是这一点让契约面保持 wasm-safe、不让实现重新长
//! 回表面里。
//!
//! 本模块仅依赖 `std`（JSON、base64、Uri、格式化、原子锁）。模块内用相对
//! 文件 import，因此 build.zig 只需为本模块（名 `gateway_core`）指定
//! `root_source_file = src/core/root.zig`，无需任何 import 依赖。
//!
//! ## 模块地图
//!
//! | 模块 | 内容 |
//! |---|---|
//! | [`error`] | 跨面错误码表 + 网关错误体 + `NormalizedError` |
//! | [`records`] | 目录 / 路由 / 身份 / 用量记录 |
//! | [`dispatch`] | `Snapshot`、`RetryPolicy`、`STATUS_ENABLED`、`DispatcherHandle` |
//! | [`health`] | 健康词汇：状态、设置、结果、tps 样本、`HealthHandle` |
//! | [`gate`] | token / user / quota / group / pricing 快照、`PriceRow`、`estimate_cost` |
//! | [`metering`] | `ModelPrice`、`PriceTable`、`SettleSink`、`Hold`、`Ledger` |
//! | [`egress`] | `Timeouts` —— 连接 / 首字节 / 总预算 |
//! | [`protocol`] | `ProtocolKind`、`RequestPath` —— 入站方言与 URL 形状 |
//! | [`proxy`] | `node`（URL/分享链接解析）、`pool`（快照、节点统计、`ProxyPoolHandle`） |

const std = @import("std");

pub const dispatch = @import("dispatch.zig");
pub const egress = @import("egress.zig");
/// `error` 是 Zig 关键字，故模块名用 `errors`，文件名保留 `error.zig`。
pub const errors = @import("error.zig");
pub const failure_scope = @import("failure_scope.zig");
pub const gate = @import("gate.zig");
pub const health = @import("health.zig");
pub const metering = @import("metering.zig");
pub const protocol = @import("protocol.zig");
pub const proxy = struct {
    pub const node = @import("proxy/node.zig");
    pub const pool = @import("proxy/pool.zig");
    pub const sharelink = @import("proxy/sharelink.zig");
};
pub const records = @import("records.zig");

pub const DispatcherHandle = dispatch.DispatcherHandle;
pub const RetryPolicy = dispatch.RetryPolicy;
pub const status_enabled = dispatch.status_enabled;
pub const SelectorKind = dispatch.SelectorKind;
pub const LayerStrategy = dispatch.LayerStrategy;
pub const Snapshot = dispatch.Snapshot;

pub const ErrorCode = errors.ErrorCode;
pub const NormalizedError = errors.NormalizedError;
pub const GatewayErrorBody = errors.GatewayErrorBody;
pub const GatewayErrorDetail = errors.GatewayErrorDetail;
pub const classifyHttpStatus = errors.classifyHttpStatus;

pub const FailureScope = failure_scope.FailureScope;
pub const classifyChannelScope = failure_scope.classifyChannelScope;
pub const isContextOverflow = failure_scope.isContextOverflow;

pub const HealthHandle = health.HealthHandle;
pub const HealthSetting = health.HealthSetting;
pub const HealthState = health.HealthState;
pub const ChannelOutcome = health.ChannelOutcome;
pub const TpsSample = health.TpsSample;

pub const Hold = metering.Hold;
pub const Insufficient = metering.Insufficient;
pub const Ledger = metering.Ledger;
pub const ModelPrice = metering.ModelPrice;
pub const PriceTable = metering.PriceTable;
pub const SettleSink = metering.SettleSink;

pub const ProtocolKind = protocol.ProtocolKind;
pub const RequestPath = protocol.RequestPath;

pub const Timeouts = egress.Timeouts;

pub const NodeStats = proxy.pool.NodeStats;
pub const ProxyPoolHandle = proxy.pool.ProxyPoolHandle;
pub const ProxySnapshot = proxy.pool.ProxySnapshot;
pub const ProxyNode = proxy.node.ProxyNode;
pub const ProxyScheme = proxy.node.ProxyScheme;
pub const BasicAuth = proxy.node.BasicAuth;
pub const NodeOpts = proxy.node.NodeOpts;
pub const ShareLinkBatch = proxy.sharelink.ShareLinkBatch;
pub const VmessShareLink = proxy.sharelink.VmessShareLink;
pub const maskLink = proxy.sharelink.maskLink;
pub const parseShareLink = proxy.sharelink.parseShareLink;
pub const parseShareLinks = proxy.sharelink.parseShareLinks;

pub const ChannelKey = records.ChannelKey;
pub const ChannelRecord = records.ChannelRecord;
pub const ChannelSettings = records.ChannelSettings;
pub const GroupRecord = records.GroupRecord;
pub const max_context_window = records.max_context_window;
pub const RouteUnitRecord = records.RouteUnitRecord;
pub const SyncMeta = records.SyncMeta;
pub const DateTime = records.DateTime;
pub const TokenRecord = records.TokenRecord;
pub const UsageEvent = records.UsageEvent;
pub const UserRecord = records.UserRecord;

test {
    std.testing.refAllDecls(@This());

    // 就地测试容器（嵌套 struct 内的 test 声明只有引用容器才会运行）：
    std.testing.refAllDecls(errors.test_core_tests_error_status);
    std.testing.refAllDecls(failure_scope.test_core_tests_failure_scope);
    std.testing.refAllDecls(failure_scope.test_dispatch_tests_dispatch_filters);
    std.testing.refAllDecls(protocol.test_core_tests_protocol_path);
    std.testing.refAllDecls(records.channel.test_core_tests_channel_settings);
}
