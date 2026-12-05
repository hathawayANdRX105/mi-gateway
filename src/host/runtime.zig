//! 独立数据面的进程组合：控制面目录 → 快照 → Egress → GatewayBuilder。
//!
//! 数据面进程没有数据库：目录由管理面的控制面 HTTP 端点提供（见
//! `src/host/control_client.zig`），结算事件也通过同一通道回传。本文件只负责
//! 进程生命周期（HTTP 客户端、快照发布、结算队列、周期重载）；目录内容与计费
//! 持久化都属于管理面。
//!
//! `check` 子命令复用同一条目录读取路径但不装配网络出口；`serve` 才启动重载线程。

const std = @import("std");
const assembly = @import("gateway_assembly");
const control = @import("control_client.zig");

const config_mod = @import("env.zig");
const Config = config_mod.Config;

/// 快照的长期分配器。目录代在最后一个租约释放时回收，因此分配它的分配器必须
/// 真正实现 `free`，并且能从重载线程与请求线程同时使用。
const snapshot_allocator = std.heap.smp_allocator;

/// 已装配的数据面 + 控制面客户端 + 结算队列。
///
/// `gateway` 是消费方唯一需要的出口；`control` 与 `sink` 由本结构拥有，`deinit`
/// 负责停掉重载线程、排空队列并关闭连接池。
pub const Runtime = struct {
    gateway: *assembly.Gateway,
    control: *control.Client,
    io: std.Io,
    sink: ?*control.UsageSink = null,
    ledger: ?*assembly.MemoryLedger = null,
    reload_secs: u32,
    reload_lock: std.Io.Mutex = .init,
    stop: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    pub fn init(io: std.Io, cfg: Config, out: *std.Io.Writer) !Runtime {
        const client = try snapshot_allocator.create(control.Client);
        errdefer snapshot_allocator.destroy(client);
        client.* = try control.Client.init(snapshot_allocator, io, cfg.control_url, cfg.control_token);
        errdefer client.deinit();

        var catalog = try client.fetchCatalog(snapshot_allocator);
        defer catalog.deinit(snapshot_allocator);

        const sink = try snapshot_allocator.create(control.UsageSink);
        errdefer snapshot_allocator.destroy(sink);
        try sink.init(snapshot_allocator, io, client, control.queue_capacity);
        errdefer sink.deinit();
        const assembled = try assemble(io, cfg, &catalog, sink, out);
        return .{
            .gateway = assembled.gateway,
            .control = client,
            .io = io,
            .sink = sink,
            .ledger = assembled.ledger,
            .reload_secs = cfg.reload_secs,
        };
    }

    pub fn deinit(self: *Runtime) void {
        self.stopReload();
        if (self.sink) |sink| sink.deinit();
        self.control.deinit();
        snapshot_allocator.destroy(self.control);
    }

    /// 启动周期重载线程；间隔为 0 或线程已存在时不做事。
    pub fn startReload(self: *Runtime) !void {
        if (self.reload_secs == 0 or self.thread != null) return;
        self.stop.store(false, .release);
        self.thread = try std.Thread.spawn(.{}, reloadLoop, .{self});
    }

    /// 停止并等待周期重载线程。重载循环按秒切片睡眠，因此停止最多等一秒。
    pub fn stopReload(self: *Runtime) void {
        self.stop.store(true, .release);
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }
    }

    /// 读取一份新目录并发布全部快照。先排空结算队列，再拉目录，使管理面在计算
    /// 下一份余额前已经收到此进程的所有用量事件。
    ///
    /// 任何失败都发生在发布第一个值之前：代先全部预留，发布本身没有失败点，
    /// 因此不会留下半提交的快照集。
    pub fn reloadOnce(self: *Runtime) !void {
        self.reload_lock.lockUncancelable(self.io);
        defer self.reload_lock.unlock(self.io);

        if (self.sink) |sink| sink.flush();

        var fetched = try self.control.fetchCatalog(snapshot_allocator);
        defer fetched.deinit(snapshot_allocator);

        const gateway = self.gateway;

        const token_generation = try gateway.token_snapshot.reserve();
        errdefer gateway.token_snapshot.discard(token_generation);

        const user_generation = try gateway.user_snapshot.reserve();
        errdefer gateway.user_snapshot.discard(user_generation);

        const group_generation = try gateway.group_snapshot.reserve();
        errdefer gateway.group_snapshot.discard(group_generation);

        const pricing_generation = if (gateway.pricing_snapshot) |handle| try handle.reserve() else null;
        errdefer if (gateway.pricing_snapshot) |handle| {
            if (pricing_generation) |generation| handle.discard(generation);
        };

        const quota_generation = if (gateway.quota_snapshot) |handle| try handle.reserve() else null;
        errdefer if (gateway.quota_snapshot) |handle| {
            if (quota_generation) |generation| handle.discard(generation);
        };

        // 派发器先发布：它会让新目录的每渠道并发 / token 预算先注册，失败时
        // 旧目录保持不变（所有权归调用方）。
        try gateway.dispatcher.setSnapshot(fetched.dispatch);
        fetched.dispatch_owned = false;

        // 发布阶段只有在独占锁上等待读者，不再有分配失败点。字段移进代后清除
        // 目录的所有权标记，`defer fetched.deinit` 不会再释放它们。
        token_generation.* = fetched.tokens;
        fetched.tokens_owned = false;
        gateway.token_snapshot.publish(token_generation);

        user_generation.* = fetched.users;
        fetched.users_owned = false;
        gateway.user_snapshot.publish(user_generation);

        group_generation.* = fetched.groups;
        fetched.groups_owned = false;
        gateway.group_snapshot.publish(group_generation);

        if (gateway.pricing_snapshot) |handle| {
            const generation = pricing_generation.?;
            generation.* = fetched.pricing;
            fetched.pricing_owned = false;
            handle.publish(generation);
        }

        if (gateway.quota_snapshot) |handle| {
            const generation = quota_generation.?;
            generation.* = fetched.quotas;
            fetched.quotas_owned = false;
            handle.publish(generation);

            if (self.ledger) |ledger| {
                const lease = handle.acquire();
                defer lease.release();
                ledger.reseed(lease.value);
            }
        }
    }
};

/// `check` 子命令：读取一次目录并报告计数，不装配网络出口。
pub fn check(io: std.Io, cfg: Config, out: *std.Io.Writer) !void {
    var client = try control.Client.init(snapshot_allocator, io, cfg.control_url, cfg.control_token);
    defer client.deinit();

    var catalog = try client.fetchCatalog(snapshot_allocator);
    defer catalog.deinit(snapshot_allocator);

    try out.print(
        "catalog: channels={d} units={d} users={d} groups={d} tokens={d} prices={d}\n",
        .{
            catalog.dispatch.channelCount(),
            catalog.dispatch.unitCount(),
            catalog.users.count(),
            catalog.groups.count(),
            catalog.tokens.count(),
            catalog.pricing.count(),
        },
    );
}

/// 周期重载线程。按秒切片睡眠，使停止请求无需等待完整周期。
fn reloadLoop(self: *Runtime) void {
    const interval_ns: u64 = @as(u64, self.reload_secs) * std.time.ns_per_s;
    const tick_ns: u64 = std.time.ns_per_s;
    var elapsed_ns: u64 = 0;

    while (!self.stop.load(.acquire)) {
        const sleep_ns = @min(interval_ns - elapsed_ns, tick_ns);
        std.Io.sleep(self.io, .fromNanoseconds(@intCast(sleep_ns)), .awake) catch return;
        if (self.stop.load(.acquire)) return;

        elapsed_ns += sleep_ns;
        if (elapsed_ns < interval_ns) continue;

        elapsed_ns = 0;
        self.reloadOnce() catch |err| {
            std.log.scoped(.gateway_host).warn("catalog reload failed: {s}", .{@errorName(err)});
        };
    }
}

/// 已装配数据面及其进程级计费状态。
pub const Assembled = struct {
    gateway: *assembly.Gateway,
    ledger: ?*assembly.MemoryLedger = null,
};

/// 目录价格行 → 结算端口。价格快照存内部单位/M；结算算术需要 $/M，因此必须
/// 除回 `internal_units_per_dollar`，否则同一价格会被换算两次。
const PriceTableAdapter = struct {
    pricing: assembly.PricingSnapshotHandle,

    pub fn lookup(self: *PriceTableAdapter, model: []const u8, group: []const u8) ?assembly.ModelPrice {
        const lease = self.pricing.acquire();
        defer lease.release();

        const row = lease.value.lookup(model, group) orelse return null;
        return .{
            .input = row.input_per_m / assembly.internal_units_per_dollar,
            .output = row.output_per_m / assembly.internal_units_per_dollar,
            .cache = row.cache_per_m / assembly.internal_units_per_dollar,
            .group_multiplier = 1.0,
        };
    }

    pub fn table(self: *PriceTableAdapter) assembly.PriceTable {
        return assembly.PriceTable.from(PriceTableAdapter, self);
    }
};

/// 从一份目录装配数据面及其计费状态。快照数据与网关内部状态都使用运行时
/// 分配器：派发器的 `setSnapshot` 要求新快照与自身使用同一分配器。
pub fn assemble(
    io: std.Io,
    cfg: Config,
    catalog: *control.Catalog,
    sink: *control.UsageSink,
    out: *std.Io.Writer,
) !Assembled {
    if (catalog.dispatch.channelCount() == 0) {
        try out.print(
            "warning: catalog has no enabled channel; every /v1 request will answer 404\n",
            .{},
        );
    }

    const proxies = try snapshot_allocator.create(assembly.ProxyPool);
    errdefer snapshot_allocator.destroy(proxies);
    proxies.* = try assembly.ProxyPool.init(snapshot_allocator, io);
    errdefer proxies.deinit();

    const direct = try snapshot_allocator.create(assembly.DirectEgress);
    errdefer snapshot_allocator.destroy(direct);
    direct.* = assembly.DirectEgress.init(snapshot_allocator, io);
    errdefer direct.deinit();

    // `SharedSnapshot.init` 装箱字段的副本；把对应所有权标记清零，目录的
    // `deinit` 就不会再释放同一份 map。
    const token_cell = try assembly.SharedSnapshot(assembly.TokenSnapshot).init(snapshot_allocator, catalog.tokens);
    catalog.tokens_owned = false;
    errdefer token_cell.deinit();

    const user_cell = try assembly.SharedSnapshot(assembly.UserSnapshot).init(snapshot_allocator, catalog.users);
    catalog.users_owned = false;
    errdefer user_cell.deinit();

    const group_cell = try assembly.SharedSnapshot(assembly.GroupSnapshot).init(snapshot_allocator, catalog.groups);
    catalog.groups_owned = false;
    errdefer group_cell.deinit();

    const pricing_cell = try assembly.SharedSnapshot(assembly.PricingSnapshot).init(snapshot_allocator, catalog.pricing);
    catalog.pricing_owned = false;
    errdefer pricing_cell.deinit();

    const quota_cell = try assembly.SharedSnapshot(assembly.QuotaSnapshot).init(snapshot_allocator, catalog.quotas);
    catalog.quotas_owned = false;
    errdefer quota_cell.deinit();

    const grant_cell = try assembly.SharedSnapshot(assembly.GrantSnapshot).init(snapshot_allocator, catalog.grants);
    catalog.grants_owned = false;
    errdefer grant_cell.deinit();

    const state = assembly.State{
        .dispatch = catalog.dispatch,
        .token_snapshot = token_cell,
        .user_snapshot = user_cell,
        .group_snapshot = group_cell,
        .pricing_snapshot = pricing_cell,
        .quota_snapshot = quota_cell,
        .grant_snapshot = grant_cell,
    };
    catalog.dispatch_owned = false;

    const ledger = try snapshot_allocator.create(assembly.MemoryLedger);
    ledger.* = assembly.MemoryLedger.init(snapshot_allocator);
    errdefer {
        ledger.deinit();
        snapshot_allocator.destroy(ledger);
    }
    {
        const quota_lease = quota_cell.acquire();
        defer quota_lease.release();
        ledger.reseed(quota_lease.value);
    }

    const price_adapter = try snapshot_allocator.create(PriceTableAdapter);
    price_adapter.* = .{ .pricing = pricing_cell };

    const ledger_port = assembly.Ledger.from(assembly.MemoryLedger, ledger);
    const quota_gate = try snapshot_allocator.create(assembly.QuotaGate);
    quota_gate.* = assembly.QuotaGate.init(quota_cell, pricing_cell, ledger_port);
    _ = quota_gate.withGroups(group_cell);

    const grant_gate = try snapshot_allocator.create(assembly.GrantGate);
    grant_gate.* = assembly.GrantGate.init(grant_cell);

    const gateway = try snapshot_allocator.create(assembly.Gateway);
    gateway.* = try assembly.GatewayBuilder.relay(snapshot_allocator, .{
        .config = assemblyConfig(cfg),
        .components = .{
            .io = io,
            .proxies = proxies,
            .proxy_snapshot = .{},
            .state = state,
            .quota_gate = quota_gate,
            .grant_gate = grant_gate,
            .settle = .{
                .price_table = price_adapter.table(),
                .sink = sink.sink(),
            },
            .ledger = ledger_port,
            .egress = direct.egress(),
        },
    }).build();

    return .{ .gateway = gateway, .ledger = ledger };
}

/// 把进程配置映射为装配层的启动值。
pub fn assemblyConfig(cfg: Config) assembly.Config {
    var out = assembly.Config{};
    out.retry_policy = .{
        .max_attempts = cfg.retry_max_attempts,
        .total_budget_ms = cfg.retry_total_budget_ms,
    };
    out.timeouts.first_byte_ms = cfg.first_byte_timeout_ms;
    out.selector = assembly.SelectorKind.fromWire(cfg.selector) orelse .p2c;
    out.sticky_enabled = cfg.sticky_enabled;
    out.digest_enabled = cfg.digest_enabled;
    out.token_tpm_default = cfg.token_tpm_default;
    out.ratelimit_max_requests = cfg.ratelimit_max_requests;
    out.ratelimit_window_seconds = cfg.ratelimit_window_seconds;
    out.global_max_concurrency = cfg.global_max_concurrency;
    out.trusted_proxies = cfg.trusted_proxies;
    if (cfg.response_cache_ttl_secs > 0) {
        out.response_cache = .{ .ttl_secs = cfg.response_cache_ttl_secs };
    }
    return out;
}

test {
    std.testing.refAllDecls(@This());
}
