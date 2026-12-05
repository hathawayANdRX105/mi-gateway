//! 链装配：先选择预设，再进行组合。
//!
//! `crates/gateway-facade/src/builder.rs` 的移植。构建器负责装配
//! *策略* —— 链顺序、哪些实例必须共享、插入点 —— 不负责请求路径行为。
//!
//! 工作拆分方式与上游一致：[`buildSignals`] 构建分派侧状态，其实例必须
//! *共享*才能保持一致；[`preset.buildGateChain`] 装配门禁，[`build`] 将它们
//! 排序并交出句柄。

const std = @import("std");
const gateway_cache = @import("gateway_cache");
const gateway_core = @import("gateway_core");
const gateway_dispatch = @import("gateway_dispatch");
const gateway_gate = @import("gateway_gate");
const gateway_forward = @import("gateway_forward");
const gateway_pipeline = @import("gateway_pipeline");
const gateway_protocol_bridge = @import("gateway_protocol_bridge");

const config_mod = @import("config.zig");
const plane_mod = @import("plane.zig");
const preset = @import("preset.zig");

const Allocator = std.mem.Allocator;

pub const Config = config_mod.Config;
pub const Components = config_mod.Components;
pub const Context = config_mod.Context;
pub const State = config_mod.State;
pub const Gateway = plane_mod.Gateway;
pub const Shape = preset.Shape;

/// 必须在选择器、健康表、门禁链和出口之间共享的分派侧状态。
const Signals = struct {
    health: *gateway_dispatch.MemoryHealthTable,
    concurrency: *gateway_gate.ConcurrencyState,
    token_budget: *gateway_dispatch.TokenBudgetState,
    sticky: ?*gateway_dispatch.StickyTable,
    digest: ?*gateway_dispatch.LatencyDigestTable,
    dispatcher: *gateway_dispatch.Dispatcher,
    retry_policy: *gateway_core.gate.SharedSnapshot(gateway_core.RetryPolicy),
};

/// 网关数据面的链构建器。
pub const GatewayBuilder = struct {
    allocator: Allocator,
    ctx: Context,
    shape: Shape,
    chain: ?*gateway_gate.GateChain = null,
    /// 由消费者追加到预设自带门禁之后的门禁。
    extra_gates: std.ArrayListUnmanaged(gateway_gate.Gate) = .empty,
    /// 要从预设链移除的门禁名称。
    drop_gates: std.ArrayListUnmanaged([]const u8) = .empty,
    /// 插在转发阶段之前的阶段。
    pre_forward: std.ArrayListUnmanaged(gateway_pipeline.Stage) = .empty,
    /// 追加到整条链之后的阶段。
    post: std.ArrayListUnmanaged(gateway_pipeline.Stage) = .empty,

    /// 完整中继形态（auth → state → model → group → quota? → rate → gray）。
    pub fn relay(allocator: Allocator, ctx: Context) GatewayBuilder {
        return withShape(allocator, ctx, .relay);
    }

    /// 无计费形态：去掉配额门禁的中继链。
    pub fn noBilling(allocator: Allocator, ctx: Context) GatewayBuilder {
        return withShape(allocator, ctx, .no_billing);
    }

    /// 开放形态：仅模型解析门禁。
    pub fn open(allocator: Allocator, ctx: Context) GatewayBuilder {
        return withShape(allocator, ctx, .open);
    }

    /// 从显式形态开始。
    pub fn withShape(allocator: Allocator, ctx: Context, shape: Shape) GatewayBuilder {
        return .{ .allocator = allocator, .ctx = ctx, .shape = shape };
    }

    /// 替换配置值。
    pub fn withConfig(self: GatewayBuilder, config: Config) GatewayBuilder {
        var out = self;
        out.ctx.config = config;
        return out;
    }

    /// 在准入链末尾追加一个门禁。
    pub fn withGate(self: GatewayBuilder, comptime T: type, gate: *T) GatewayBuilder {
        var out = self;
        out.extra_gates.append(self.allocator, gateway_gate.Gate.from(T, gate)) catch @panic("out of memory");
        return out;
    }

    /// 将一条完整组合好的门禁链交给构建器，替换预设提供的链。
    pub fn withGates(self: GatewayBuilder, chain: *gateway_gate.GateChain) GatewayBuilder {
        var out = self;
        out.chain = chain;
        return out;
    }

    /// 按名称移除预设门禁（参见 [`preset.gate_names`]）。
    pub fn withoutGate(self: GatewayBuilder, name: []const u8) GatewayBuilder {
        var out = self;
        out.drop_gates.append(self.allocator, name) catch @panic("out of memory");
        return out;
    }

    /// 在门禁链与转发阶段之间插入一个阶段。
    pub fn withStageBeforeForward(self: GatewayBuilder, comptime T: type, stage: *T) GatewayBuilder {
        var out = self;
        out.pre_forward.append(self.allocator, gateway_pipeline.Stage.from(T, stage)) catch @panic("out of memory");
        return out;
    }

    /// 在整条链之后追加一个阶段。
    pub fn withStageAfterChain(self: GatewayBuilder, comptime T: type, stage: *T) GatewayBuilder {
        var out = self;
        out.post.append(self.allocator, gateway_pipeline.Stage.from(T, stage)) catch @panic("out of memory");
        return out;
    }

    /// 连接确定性链。
    ///
    /// 除分配外没有失败点的纯接线：启动时可能失败的操作（迁移、快照 /
    /// 旋钮 / 代理行加载）都已由此前的组合根完成。
    pub fn build(self: GatewayBuilder) !Gateway {
        const a = self.allocator;
        const io = self.ctx.components.io;
        const cfg = self.ctx.config;

        // 出站代理池：消费者已将启用的行加载到快照中；这里负责安装。
        self.ctx.components.proxies.install(self.ctx.components.proxy_snapshot);

        const signals = try buildSignals(a, io, cfg, self.ctx.components.state.dispatch);

        // 准入链：使用消费者提供的组合，或使用预设。
        const rate_limiter = try a.create(gateway_gate.RateLimiter);
        rate_limiter.* = gateway_gate.RateLimiter.init(a, cfg.ratelimit_max_requests, cfg.ratelimit_window_seconds);

        const graylist_state = gateway_gate.graylist.GrayListState.init(a);
        const graylist = try gateway_gate.snapshot.SharedSnapshot(gateway_gate.GrayListState).init(a, graylist_state);

        const ip_policy = try gateway_gate.snapshot.SharedSnapshot(gateway_gate.IpPolicy).init(a, gateway_gate.IpPolicy.allowsEveryone());

        const parts = preset.GateParts{
            .rate_limiter = rate_limiter,
            .graylist = graylist,
            .ip_policy = ip_policy,
        };

        var chain = if (self.chain) |provided| provided else try preset.buildGateChain(
            a,
            self.shape,
            self.ctx.components.state.token_snapshot,
            self.ctx.components.state.user_snapshot,
            self.ctx.components.state.group_snapshot,
            self.ctx.components.quota_gate,
            self.ctx.components.grant_gate,
            self.ctx.components.ledger,
            parts,
        );

        // 消费者提供的链：只有账本存在时才挂载（`null` = 未配置账本，不能把
        // `undefined` 塞进端口；预设链已由 `preset.buildGateChain` 自行挂载）。
        if (self.chain != null) {
            if (self.ctx.components.ledger) |ledger| _ = chain.withLedger(ledger);
        }

        // 先追加消费者门禁，再按名称删除预设门禁，得到最终准入链。
        for (self.extra_gates.items) |gate| _ = try chain.pushGate(gate);
        for (self.drop_gates.items) |name| _ = chain.remove(name);

        // 管线顺序：门禁链 → 消费者阶段 → 转发阶段 → 协议桥 → 消费者阶段。
        // 选路、重试与并发都由转发阶段内部驱动，不再挂独立 DispatchStage。
        const pipeline = try a.create(gateway_pipeline.Pipeline);
        pipeline.* = gateway_pipeline.Pipeline.init(a);
        if (self.ctx.components.ledger) |ledger| _ = pipeline.withLedger(ledger);
        _ = try pipeline.pushShared(chain.stage());

        for (self.pre_forward.items) |stage| _ = try pipeline.pushShared(stage);

        const formats = try a.create(gateway_protocol_bridge.FormatRegistry);
        formats.* = try gateway_protocol_bridge.FormatRegistry.withDefaults(a);

        // 全局容量在此一次性设置；渠道容量由分派器在装载快照时注册。
        try signals.concurrency.setGlobalCapacity(cfg.global_max_concurrency);
        const forward_stage = try a.create(gateway_forward.ForwardStage);
        forward_stage.* = gateway_forward.ForwardStage.init(
            io,
            self.ctx.components.egress,
            formats,
            signals.dispatcher,
            signals.retry_policy,
            cfg.timeouts,
            signals.concurrency,
            signals.token_budget,
        );
        if (signals.sticky) |sticky| _ = forward_stage.withStickyTable(sticky);
        _ = forward_stage.withGroups(self.ctx.components.state.group_snapshot);
        // 结算：价格表 + sink 成对安装；账本仍由准入链与流式结算共享同一实例。
        if (self.ctx.components.settle) |settle| {
            _ = forward_stage.withSettlement(settle.price_table, settle.sink);
        }
        if (self.ctx.components.ledger) |ledger| _ = forward_stage.withLedger(ledger);
        _ = try pipeline.push(gateway_forward.ForwardStage, forward_stage);

        const bridge = try a.create(gateway_protocol_bridge.ProtocolBridgeStage);
        bridge.* = gateway_protocol_bridge.ProtocolBridgeStage.init(formats);
        _ = try pipeline.push(gateway_protocol_bridge.ProtocolBridgeStage, bridge);

        for (self.post.items) |stage| _ = try pipeline.pushShared(stage);

        const response_cache = if (cfg.response_cache) |tuning| try gateway_cache.ResponseCache.withLimits(
            a,
            io,
            @as(u64, tuning.ttl_secs) * std.time.ns_per_s,
            tuning.max_total_bytes,
            tuning.max_entry_bytes,
        ) else null;

        const knobs = try a.create(config_mod.RuntimeKnobs);
        knobs.* = .{
            .retry_policy = signals.retry_policy,
            .health = signals.health,
            .rate_limiter = rate_limiter,
            .token_budget = signals.token_budget,
        };

        // XFF 信任边界：空配置 = 不信任任何代理，客户端无法伪造来源 IP。
        var router = gateway_pipeline.buildRouter(pipeline);
        router.trusted_proxies = try gateway_pipeline.TrustedProxies.parse(a, cfg.trusted_proxies);

        return .{
            .allocator = a,
            .pipeline = pipeline,
            .router = router,
            .dispatcher = signals.dispatcher,
            .health = signals.health,
            .sticky = signals.sticky,
            .digest = signals.digest,
            .concurrency = signals.concurrency,
            .graylist = graylist,
            .ip_policy = ip_policy,
            .knobs = knobs,
            .response_cache = response_cache,
            .chain = chain,
            .token_snapshot = self.ctx.components.state.token_snapshot,
            .user_snapshot = self.ctx.components.state.user_snapshot,
            .group_snapshot = self.ctx.components.state.group_snapshot,
            .pricing_snapshot = self.ctx.components.state.pricing_snapshot,
            .quota_snapshot = self.ctx.components.state.quota_snapshot,
            .ledger = self.ctx.components.ledger,
        };
    }

    /// 释放 [`build`] 分配的所有资源。管线、链和快照的寿命都长于单个请求。
    pub fn deinit(self: *GatewayBuilder) void {
        self.extra_gates.deinit(self.allocator);
        self.drop_gates.deinit(self.allocator);
        self.pre_forward.deinit(self.allocator);
        self.post.deinit(self.allocator);
    }
};

/// 构建必须保持共享的分派侧状态。
fn buildSignals(
    a: Allocator,
    io: std.Io,
    cfg: Config,
    snapshot: *gateway_core.Snapshot,
) !Signals {
    const concurrency = try a.create(gateway_gate.ConcurrencyState);
    concurrency.* = gateway_gate.ConcurrencyState.init(a);

    const health = try a.create(gateway_dispatch.MemoryHealthTable);
    health.* = gateway_dispatch.MemoryHealthTable.initWithConfig(a, io, cfg.health);

    const digest = if (cfg.digest_enabled) blk: {
        const table = try a.create(gateway_dispatch.LatencyDigestTable);
        table.* = gateway_dispatch.LatencyDigestTable.init(a, io);
        health.* = health.withDigest(table);
        break :blk table;
    } else null;

    const sticky = if (cfg.sticky_enabled) blk: {
        const table = try a.create(gateway_dispatch.StickyTable);
        table.* = gateway_dispatch.StickyTable.init(a, io);
        break :blk table;
    } else null;

    const token_budget = gateway_dispatch.TokenBudgetState.init(a, io);
    token_budget.setGlobalDefault(cfg.token_tpm_default);

    const dispatcher = try a.create(gateway_dispatch.Dispatcher);
    dispatcher.* = gateway_dispatch.Dispatcher.init(a, snapshot, health, concurrency, io);
    _ = dispatcher.withTokenBudget(token_budget);
    if (digest) |table| _ = dispatcher.withLatencyDigest(table);
    _ = dispatcher.withStickyBoost(cfg.sticky_boost);

    if (cfg.selector == .weighted_random) {
        const selector = try a.create(gateway_dispatch.WeightedRandom);
        selector.* = gateway_dispatch.WeightedRandom.init(cfg.sticky_boost);
        _ = dispatcher.withSelector(selector.selector());
    }

    const retry_policy = try gateway_core.gate.SharedSnapshot(gateway_core.RetryPolicy).init(a, cfg.retry_policy);

    return .{
        .health = health,
        .concurrency = concurrency,
        .token_budget = token_budget,
        .sticky = sticky,
        .digest = digest,
        .dispatcher = dispatcher,
        .retry_policy = retry_policy,
    };
}
