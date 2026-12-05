//! 交给组合根的已装配数据面。
//!
//! 移植自 `crates/gateway-facade` 的 `gateway.rs`。仅暴露出口：消费者
//! 用它提供服务（[`Gateway.routerHandle`]）、读取计数器，或通过
//! [`Gateway.knobs`] 重新调参。消费者从不越过此对象直接访问引擎。

const std = @import("std");
const gateway_cache = @import("gateway_cache");
const gateway_core = @import("gateway_core");
const gateway_dispatch = @import("gateway_dispatch");
const gateway_gate = @import("gateway_gate");
const gateway_pipeline = @import("gateway_pipeline");

const Allocator = std.mem.Allocator;

/// 已装配的数据面及其出口。
pub const Gateway = struct {
    allocator: Allocator,
    /// 管线：门禁链 →（消费者阶段）→ ForwardStage → 协议桥。
    pipeline: *gateway_pipeline.Pipeline,
    /// 覆盖管线的传输无关路由器（包含 `/v1`、`/v1beta`、`/healthz` 守卫）。
    router: gateway_pipeline.Router,
    /// 分派状态；同时也是管理面的重载端口。
    dispatcher: *gateway_dispatch.Dispatcher,
    /// 渠道健康表（读数 + 实时配置替换）。
    health: *gateway_dispatch.MemoryHealthTable,
    /// 形态挂载时的前缀缓存粘性表。
    sticky: ?*gateway_dispatch.StickyTable = null,
    /// 启动配置启用时的窗口化延迟摘要。
    digest: ?*gateway_dispatch.LatencyDigestTable = null,
    /// 与分派器共享的每渠道并发状态。
    concurrency: *gateway_gate.ConcurrencyState,
    /// 灰名单状态槽：消费者记录结果并读取封禁信息。
    graylist: gateway_gate.graylist.GrayListStateHandle,
    /// 状态门禁 IP 策略槽。
    ip_policy: gateway_gate.IpPolicyHandle,
    /// 运行时可变配置接口。
    knobs: *RuntimeKnobsHandle,
    /// 响应缓存读数（缓存关闭时为 `null`）。
    response_cache: ?*gateway_cache.ResponseCache = null,
    /// 准入链（保留用于内省：查看实际运行哪些门禁）。
    chain: *gateway_gate.GateChain,
    /// 目录快照句柄 —— 重载端口替换其中的值，实例本身保持不变。
    token_snapshot: gateway_gate.TokenSnapshotHandle,
    user_snapshot: gateway_gate.UserSnapshotHandle,
    /// 计价 / 余额快照句柄；`null` = 该形态没有对应消费方。
    pricing_snapshot: ?gateway_gate.PricingSnapshotHandle = null,
    quota_snapshot: ?gateway_gate.QuotaSnapshotHandle = null,
    /// 权益快照句柄；热重载时替换其中的权益代。
    grant_snapshot: gateway_gate.GrantSnapshotHandle,
    /// 准入账本端口；`null` = 本形态没有预扣。热重载用它把新额度快照重新播种进
    /// 内存余额，而不必重建数据面。
    ledger: ?gateway_core.Ledger = null,

    /// 路由器出口：将其交给传输层。
    pub fn routerHandle(self: *const Gateway) gateway_pipeline.Router {
        return self.router;
    }

    /// 分派器端口（与转发阶段的重试循环共享同一实例）。
    pub fn dispatcherHandle(self: *const Gateway) gateway_dispatch.Dispatch {
        return self.dispatcher.dispatch();
    }

    /// 响应缓存命中/未命中计数器。
    pub fn cacheStats(self: *const Gateway) ?gateway_cache.CacheStats {
        const cache = self.response_cache orelse return null;
        return cache.stats();
    }
};

/// 旋钮指针的类型别名，放在这里是为了让 `Gateway` 不必导入配置模块的完整接口。
pub const RuntimeKnobsHandle = @import("config.zig").RuntimeKnobs;
