//! 目录驱动的调度：支持回退单元、上下文容量适配、优先级分层、
//! 逐单元限流、健康上报与完整候选解析。

const std = @import("std");
const gateway_core = @import("gateway_core");
const gateway_gate = @import("gateway_gate");
const candidate_mod = @import("candidate.zig");
const health_mod = @import("health.zig");
const latency_digest = @import("latency_digest.zig");
const layer = @import("layer.zig");
const ratelimit = @import("ratelimit.zig");
const selector_mod = @import("selector.zig");
const token_budget = @import("token_budget.zig");
const Clock = @import("root.zig").Clock;

const Allocator = std.mem.Allocator;
const RouteUnit = gateway_core.RouteUnitRecord;
const Snapshot = gateway_core.Snapshot;

// 选择端口只暴露候选或领域拒绝，分配和目录策略错误继续走错误联合。
const SelectionError = Allocator.Error || layer.ParseError;

const RouteLookup = struct {
    group: []const u8,
    model: []const u8,
};

const RouteBackoff = struct {
    group: []const u8,
    model: []const u8,
    retry_after_ms: u64,
};

pub const DispatchError = union(enum) {
    model_unknown: RouteLookup,
    all_unavailable: RouteBackoff,
    rate_limited: RouteLookup,
    snapshot_not_ready,
    budget_exhausted: RouteBackoff,
};

pub const SelectionOutcome = union(enum) {
    candidate: candidate_mod.Candidate,
    failure: DispatchError,
};

/// 为 `T` 生成 `Dispatch` 的函数表适配器：`T` 须提供 select / report / reportTps /
/// channelName。公开端口保留可替换契约，因此按类型参数生成结构体。
fn DispatchAdapter(comptime T: type) type {
    return struct {
        fn select(
            context: *anyopaque,
            allocator: Allocator,
            group: []const u8,
            public_model: []const u8,
            exclude: []const []const u8,
            sticky_channel_key: ?[]const u8,
            min_context: ?u64,
        ) anyerror!SelectionOutcome {
            const self: *T = @ptrCast(@alignCast(context));

            return self.select(allocator, group, public_model, exclude, sticky_channel_key, min_context);
        }

        fn report(context: *anyopaque, unit_key: []const u8, attempt_report: health_mod.AttemptReport) void {
            const self: *T = @ptrCast(@alignCast(context));

            self.report(unit_key, attempt_report);
        }

        fn reportTps(context: *anyopaque, unit_key: []const u8, sample: health_mod.TpsSample) void {
            const self: *T = @ptrCast(@alignCast(context));

            self.reportTps(unit_key, sample);
        }

        fn channelName(context: *anyopaque, allocator: Allocator, channel_key: []const u8) Allocator.Error!?[]u8 {
            const self: *T = @ptrCast(@alignCast(context));

            return self.channelName(allocator, channel_key);
        }
    };
}

pub const Dispatch = struct {
    context: *anyopaque,
    vtable: *const Vtable,

    pub const Vtable = struct {
        select: *const fn (
            context: *anyopaque,
            allocator: Allocator,
            group: []const u8,
            public_model: []const u8,
            exclude: []const []const u8,
            sticky_channel_key: ?[]const u8,
            min_context: ?u64,
        ) anyerror!SelectionOutcome,
        report: *const fn (context: *anyopaque, unit_key: []const u8, attempt_report: health_mod.AttemptReport) void,
        report_tps: *const fn (context: *anyopaque, unit_key: []const u8, sample: health_mod.TpsSample) void,
        channel_name: *const fn (context: *anyopaque, allocator: Allocator, channel_key: []const u8) Allocator.Error!?[]u8,
    };

    pub fn select(
        self: Dispatch,
        allocator: Allocator,
        group: []const u8,
        public_model: []const u8,
        exclude: []const []const u8,
        sticky_channel_key: ?[]const u8,
        min_context: ?u64,
    ) anyerror!SelectionOutcome {
        return self.vtable.select(self.context, allocator, group, public_model, exclude, sticky_channel_key, min_context);
    }

    pub fn report(self: Dispatch, unit_key: []const u8, attempt_report: health_mod.AttemptReport) void {
        self.vtable.report(self.context, unit_key, attempt_report);
    }

    pub fn reportTps(self: Dispatch, unit_key: []const u8, sample: health_mod.TpsSample) void {
        self.vtable.report_tps(self.context, unit_key, sample);
    }

    pub fn channelName(self: Dispatch, allocator: Allocator, channel_key: []const u8) Allocator.Error!?[]u8 {
        return self.vtable.channel_name(self.context, allocator, channel_key);
    }

    pub fn from(comptime T: type, instance: *T) Dispatch {
        const Adapter = DispatchAdapter(T);
        return .{
            .context = instance,
            .vtable = &.{
                .select = Adapter.select,
                .report = Adapter.report,
                .report_tps = Adapter.reportTps,
                .channel_name = Adapter.channelName,
            },
        };
    }
};

const SelectorSlot = union(enum) {
    p2c: selector_mod.P2cSelector,
    custom: selector_mod.Selector,

    fn pick(
        self: *SelectorSlot,
        allocator: Allocator,
        units: []const *const RouteUnit,
        health: health_mod.HealthTable,
        exclude: []const []const u8,
        sticky: ?[]const u8,
        now: u64,
        rng: std.Random,
    ) Allocator.Error!?*const RouteUnit {
        return switch (self.*) {
            .p2c => |*selector| selector.pick(allocator, units, health, exclude, sticky, now, rng),
            .custom => |selector| selector.pick(allocator, units, health, exclude, sticky, now, rng),
        };
    }
};

pub const Dispatcher = struct {
    pub const SnapshotLease = gateway_core.gate.SharedSnapshot(Snapshot).Lease;

    // 快照与健康状态跨请求共享，选择器由装配阶段注入依赖。
    allocator: Allocator,
    /// 目录快照槽：`setSnapshot` 整体替换，旧代在最后一个读者释放租约时回收。
    snapshots: *gateway_core.gate.SharedSnapshot(Snapshot),
    health: *health_mod.MemoryHealthTable,
    selector_slot: SelectorSlot,
    alias_p2c: selector_mod.P2cSelector,
    alias_weighted_random: selector_mod.WeightedRandom,
    concurrency: *gateway_gate.concurrency.ConcurrencyState,
    clock: Clock,

    // 限流配置独立替换，计数窗口和 token 预算保留已有请求状态。
    limits: std.StringHashMapUnmanaged(ratelimit.RateLimitSpec) = .empty,
    limits_lock: gateway_core.gate.SpinLock = .{},
    rl: ratelimit.SlidingWindow,
    token: ?*token_budget.TokenBudgetState = null,
    next_seed: std.atomic.Value(u64),

    pub fn init(
        allocator: Allocator,
        initial_snapshot: ?*Snapshot,
        health: *health_mod.MemoryHealthTable,
        concurrency: *gateway_gate.concurrency.ConcurrencyState,
        io: std.Io,
    ) Dispatcher {
        const self = Dispatcher{
            .allocator = allocator,
            .snapshots = snapshotSlot(allocator, initial_snapshot),
            .health = health,
            .selector_slot = .{ .p2c = selector_mod.P2cSelector.init(concurrency, 2, selector_mod.initial_explore_rate) },
            .alias_p2c = selector_mod.P2cSelector.init(concurrency, 2, selector_mod.initial_explore_rate),
            .alias_weighted_random = selector_mod.WeightedRandom.init(selector_mod.initial_sticky_boost),
            .concurrency = concurrency,
            .clock = .{ .real = io },
            .rl = ratelimit.SlidingWindow.init(allocator, io),
            .next_seed = std.atomic.Value(u64).init(0x9e3779b97f4a7c15),
        };
        if (self.snapshots.tryAcquire()) |lease| {
            defer lease.release();
            registerChannelLimits(concurrency, lease.value) catch @panic("out of memory");
        }
        return self;
    }

    pub fn initWithClock(
        allocator: Allocator,
        initial_snapshot: ?*Snapshot,
        health: *health_mod.MemoryHealthTable,
        concurrency: *gateway_gate.concurrency.ConcurrencyState,
        clock: Clock,
    ) Dispatcher {
        var self = init(allocator, initial_snapshot, health, concurrency, switch (clock) {
            .real => |io| io,
            .custom => std.testing.io,
        });
        self.clock = clock;
        self.rl.deinit();
        self.rl = ratelimit.SlidingWindow.initWithClock(allocator, clock);
        return self;
    }

    pub fn deinit(self: *Dispatcher) void {
        self.snapshots.deinit();

        var iterator = self.limits.iterator();

        while (iterator.next()) |entry| self.allocator.free(entry.key_ptr.*);
        self.limits.deinit(self.allocator);
        self.rl.deinit();
    }

    pub fn dispatch(self: *Dispatcher) Dispatch {
        return Dispatch.from(Dispatcher, self);
    }

    pub fn withTokenBudget(self: *Dispatcher, token: *token_budget.TokenBudgetState) *Dispatcher {
        if (self.snapshots.tryAcquire()) |lease| {
            defer lease.release();
            registerTokenBudgets(token, lease.value) catch @panic("out of memory");
        }
        switch (self.selector_slot) {
            .p2c => |*selector| _ = selector.withToken(token),
            .custom => {},
        }
        _ = self.alias_p2c.withToken(token);
        self.token = token;
        return self;
    }

    pub fn withLatencyDigest(self: *Dispatcher, digest: *latency_digest.LatencyDigestTable) *Dispatcher {
        switch (self.selector_slot) {
            .p2c => |*selector| _ = selector.withLatencyDigest(digest),
            .custom => {},
        }
        _ = self.alias_p2c.withLatencyDigest(digest);
        return self;
    }

    pub fn withStickyBoost(self: *Dispatcher, boost: f64) *Dispatcher {
        switch (self.selector_slot) {
            .p2c => |*selector| _ = selector.withStickyBoost(boost),
            .custom => {},
        }
        _ = self.alias_p2c.withStickyBoost(boost);
        self.alias_weighted_random = selector_mod.WeightedRandom.init(boost);
        return self;
    }

    pub fn withSelector(self: *Dispatcher, selector: selector_mod.Selector) *Dispatcher {
        self.selector_slot = .{ .custom = selector };
        return self;
    }

    /// 当前目录快照的租约；目录尚未加载 → null。读者在使用期间必须持有租约。
    pub fn acquireSnapshot(self: *Dispatcher) ?SnapshotLease {
        return self.snapshots.tryAcquire();
    }

    /// 安装新目录快照（`new_snapshot` 由本派发器负责释放）。派生状态（每渠道并发槽、
    /// token 预算）注册失败时旧快照保持不变，新快照归还调用方；成功后旧快照在
    /// 最后一个读者释放租约时回收。
    ///
    /// `new_snapshot` 必须由与本派发器相同的分配器分配：目录加载器与派发器共享
    /// 进程级长寿命分配器。
    pub fn setSnapshot(self: *Dispatcher, new_snapshot: *Snapshot) SelectionError!void {
        // 策略校验先于实时表注册和快照发布，失败时仍由调用方持有新目录。
        try layer.validateUnits(new_snapshot.units.items);

        const boxed = try self.snapshots.reserve();
        errdefer self.snapshots.discard(boxed);

        try registerChannelLimits(self.concurrency, new_snapshot);
        if (self.token) |token| try registerTokenBudgets(token, new_snapshot);

        if (self.snapshots.tryAcquire()) |lease| {
            self.unregisterRemovedChannels(lease.value, new_snapshot);
            lease.release();
        }

        boxed.* = new_snapshot.*;
        self.snapshots.publish(boxed);
        self.allocator.destroy(new_snapshot);
    }

    /// 注销只存在于旧快照的渠道。必须在 `old` 释放前调用（键来自旧快照）。
    fn unregisterRemovedChannels(self: *Dispatcher, old: *const Snapshot, new_snapshot: *const Snapshot) void {
        var iterator = old.channels.iterator();
        while (iterator.next()) |entry| {
            const channel_key = entry.value_ptr.meta.key;
            if (new_snapshot.channels.contains(channel_key)) continue;
            self.concurrency.unregisterChannel(channel_key);
            if (self.token) |token| token.unregisterChannel(channel_key);
        }
    }

    pub fn setLimits(self: *Dispatcher, limits: *const std.StringHashMapUnmanaged(ratelimit.RateLimitSpec)) Allocator.Error!void {
        var replacement: std.StringHashMapUnmanaged(ratelimit.RateLimitSpec) = .empty;
        errdefer {
            var iterator = replacement.iterator();
            while (iterator.next()) |entry| self.allocator.free(entry.key_ptr.*);
            replacement.deinit(self.allocator);
        }

        var iterator = limits.iterator();
        while (iterator.next()) |entry| {
            const key = try self.allocator.dupe(u8, entry.key_ptr.*);
            errdefer self.allocator.free(key);
            try replacement.put(self.allocator, key, entry.value_ptr.*);
        }

        self.limits_lock.lock();
        var previous = self.limits;
        self.limits = replacement;
        self.limits_lock.unlock();

        var old_iterator = previous.iterator();
        while (old_iterator.next()) |entry| self.allocator.free(entry.key_ptr.*);
        previous.deinit(self.allocator);
    }

    pub fn select(
        self: *Dispatcher,
        allocator: Allocator,
        group: []const u8,
        public_model: []const u8,
        exclude: []const []const u8,
        sticky_channel_key: ?[]const u8,
        min_context: ?u64,
    ) anyerror!SelectionOutcome {
        // 租约覆盖整个选择过程：候选解析出的 `candidate` 拥有自己的副本，函数返回
        // 后不再引用快照存储。
        const snapshot_lease = self.snapshots.tryAcquire() orelse return .{ .failure = .snapshot_not_ready };
        defer snapshot_lease.release();

        const snap = snapshot_lease.value;

        // 候选切片分三步产生：快照直选 → 回退单元 → 过滤后的自有切片。
        // 每个中间产物都必须活到函数返回（前两者只引用快照/回退单元），因此分别
        // 用 `defer` 管理；`candidates` 只跟踪当前视图。
        const snapshot_candidates = try candidatesFromSnapshot(allocator, snap.units.items, group, public_model);
        defer allocator.free(snapshot_candidates);

        var fallbacks: []*const RouteUnit = &.{};
        var fallbacks_owned = false;
        defer if (fallbacks_owned) freeFallbackUnits(allocator, fallbacks);

        var candidates: []const *const RouteUnit = snapshot_candidates;
        if (snapshot_candidates.len == 0) {
            fallbacks = try fallbackUnits(allocator, snap, group, public_model);
            fallbacks_owned = true;
            if (fallbacks.len == 0) return .{ .failure = .{ .model_unknown = .{ .group = group, .model = public_model } } };
            candidates = fallbacks;
        }

        // 过滤与排序键同时生成，每个候选只在这一层解析一次策略标签。
        var filtered: std.ArrayListUnmanaged(*const RouteUnit) = .empty;
        defer filtered.deinit(allocator);
        var priorities: std.ArrayListUnmanaged(i64) = .empty;
        defer priorities.deinit(allocator);

        for (candidates) |unit| {
            const channel = snap.channels.getPtr(unit.channel_key) orelse continue;

            if (channel.status != gateway_core.status_enabled) continue;

            const policy = try layer.RoutePolicy.fromUnit(unit);

            if (min_context) |need| {
                const channel_window = channel.settings.context_window;
                const layer_window = policy.contextWindow(unit);

                if ((channel_window != 0 and channel_window < need) or (layer_window != 0 and layer_window < need)) continue;
            }

            try filtered.append(allocator, unit);
            try priorities.append(allocator, policy.priority(unit, channel));
        }

        candidates = filtered.items;

        // 请求各自持有 PRNG，只有种子递增需要原子操作。
        const now = self.clock.nowMs();
        const seed = self.next_seed.fetchAdd(0x9e3779b97f4a7c15, .monotonic) ^ now;
        var prng = std.Random.DefaultPrng.init(seed);
        const rng = prng.random();

        // 无限流配置只选择一轮，有配置时把拒绝的单元排除后重新选择层。
        const unit = blk: {
            self.limits_lock.lock();
            const has_limits = self.limits.count() != 0;
            self.limits_lock.unlock();

            if (!has_limits) {
                const tiered = try self.highestTier(allocator, candidates, priorities.items, exclude, now);
                defer allocator.free(tiered);

                break :blk (try self.pickByKind(allocator, tiered, health_mod.HealthTable.from(health_mod.MemoryHealthTable, self.health), exclude, sticky_channel_key, now, rng)) orelse
                    return .{ .failure = self.allUnavailable(candidates, group, public_model, now) };
            }

            const limited = try self.pickWithinLimits(allocator, candidates, priorities.items, exclude, sticky_channel_key, now, rng);

            switch (limited) {
                .unit => |picked| break :blk picked,
                .rate_limited => return .{ .failure = .{ .rate_limited = .{ .group = group, .model = public_model } } },
                .no_candidate => return .{ .failure = self.allUnavailable(candidates, group, public_model, now) },
            }
        };

        // 只在候选确定后复制转发字段，返回值不再借用快照。
        const channel = snap.channels.getPtr(unit.channel_key) orelse
            return .{ .failure = self.allUnavailable(candidates, group, public_model, now) };

        const resolved = try candidate_mod.resolveCandidate(allocator, unit, channel) orelse
            return .{ .failure = self.allUnavailable(candidates, group, public_model, now) };

        return .{ .candidate = resolved };
    }

    pub fn report(self: *Dispatcher, unit_key: []const u8, attempt_report: health_mod.AttemptReport) void {
        self.health.record(unit_key, attempt_report);
    }

    pub fn reportTps(self: *Dispatcher, unit_key: []const u8, sample: health_mod.TpsSample) void {
        self.health.recordTps(unit_key, sample);
    }

    pub fn channelName(self: *Dispatcher, allocator: Allocator, channel_key: []const u8) Allocator.Error!?[]u8 {
        const snapshot_lease = self.snapshots.tryAcquire() orelse return null;
        defer snapshot_lease.release();

        const snap = snapshot_lease.value;
        const channel = snap.channels.get(channel_key) orelse return null;

        return try allocator.dupe(u8, channel.name);
    }

    fn allUnavailable(self: *Dispatcher, candidates: []const *const RouteUnit, group: []const u8, model: []const u8, now: u64) DispatchError {
        return .{ .all_unavailable = .{
            .group = group,
            .model = model,
            .retry_after_ms = minCooldownRemaining(self.health, candidates, now),
        } };
    }

    // 必须先选层再读取 selector，限流或健康回退会切换到不同层的选择器。
    fn pickByKind(
        self: *Dispatcher,
        allocator: Allocator,
        units: []const *const RouteUnit,
        health: health_mod.HealthTable,
        exclude: []const []const u8,
        sticky: ?[]const u8,
        now: u64,
        rng: std.Random,
    ) SelectionError!?*const RouteUnit {
        const kind = if (units.len > 0) (try layer.RoutePolicy.fromUnit(units[0])).selector else null;

        if (kind) |selector_kind| return switch (selector_kind) {
            .p2c => self.alias_p2c.pick(allocator, units, health, exclude, sticky, now, rng),
            .weighted_random => self.alias_weighted_random.pick(allocator, units, health, exclude, sticky, now, rng),
        };

        return self.selector_slot.pick(allocator, units, health, exclude, sticky, now, rng);
    }

    fn highestTier(
        self: *Dispatcher,
        allocator: Allocator,
        candidates: []const *const RouteUnit,
        priorities: []const i64,
        exclude: []const []const u8,
        now: u64,
    ) Allocator.Error![]*const RouteUnit {
        var ceiling: ?i64 = null;

        for (candidates, priorities) |unit, priority| {
            if (!eligible(self.health, unit, exclude, now)) continue;

            ceiling = if (ceiling) |current| @max(current, priority) else priority;
        }
        const maximum = ceiling orelse return allocator.dupe(*const RouteUnit, candidates);
        var out: std.ArrayListUnmanaged(*const RouteUnit) = .empty;
        errdefer out.deinit(allocator);

        for (candidates, priorities) |unit, priority| {
            if (priority == maximum and eligible(self.health, unit, exclude, now)) try out.append(allocator, unit);
        }

        return out.toOwnedSlice(allocator);
    }

    const Limited = union(enum) { unit: *const RouteUnit, rate_limited, no_candidate };

    fn pickWithinLimits(
        self: *Dispatcher,
        allocator: Allocator,
        candidates: []const *const RouteUnit,
        priorities: []const i64,
        exclude: []const []const u8,
        sticky: ?[]const u8,
        now: u64,
        rng: std.Random,
    ) SelectionError!Limited {
        var refused: std.ArrayListUnmanaged([]const u8) = .empty;
        defer refused.deinit(allocator);
        try refused.appendSlice(allocator, exclude);

        var refused_by_limit = false;

        while (true) {
            const tiered = try self.highestTier(allocator, candidates, priorities, refused.items, now);
            defer allocator.free(tiered);

            const picked = (try self.pickByKind(allocator, tiered, health_mod.HealthTable.from(health_mod.MemoryHealthTable, self.health), refused.items, sticky, now, rng)) orelse {
                return if (refused_by_limit) .rate_limited else .no_candidate;
            };

            self.limits_lock.lock();
            const spec = self.limits.get(picked.meta.key);
            self.limits_lock.unlock();

            if (spec == null or try self.rl.admits(picked.meta.key, spec, now)) return .{ .unit = picked };

            // 被限流的单元只加入本轮排除集，不改写共享快照。
            refused_by_limit = true;
            try refused.append(allocator, picked.meta.key);
        }
    }
};

pub fn candidatesFromSnapshot(
    allocator: Allocator,
    units: []const RouteUnit,
    group: []const u8,
    model: []const u8,
) Allocator.Error![]*const RouteUnit {
    var out: std.ArrayListUnmanaged(*const RouteUnit) = .empty;
    errdefer out.deinit(allocator);
    for (units) |*unit| {
        if (unit.status == gateway_core.status_enabled and
            std.mem.eql(u8, unit.group, group) and
            std.mem.eql(u8, unit.public_model, model)) try out.append(allocator, unit);
    }
    return out.toOwnedSlice(allocator);
}

fn fallbackUnits(
    allocator: Allocator,
    snapshot: *const Snapshot,
    group: []const u8,
    model: []const u8,
) Allocator.Error![]*const RouteUnit {
    var out: std.ArrayListUnmanaged(*const RouteUnit) = .empty;
    errdefer {
        for (out.items) |unit| freeFallbackUnit(allocator, unit);
        out.deinit(allocator);
    }
    var iterator = snapshot.channels.iterator();
    while (iterator.next()) |entry| {
        const channel = entry.value_ptr;
        if (channel.status != gateway_core.status_enabled or channel.keys.len == 0 or !channel.settings.fallback) continue;
        const unit = try createFallbackUnit(allocator, channel, group, model);
        out.append(allocator, unit) catch |err| {
            // append 失败时单元尚未被列表接管，单独释放后再把错误抛给外层 errdefer。
            freeFallbackUnit(allocator, unit);
            return err;
        };
    }
    return out.toOwnedSlice(allocator);
}

/// 构造一个回退路由单元（字段全部复制，由调用方负责释放）。
fn createFallbackUnit(
    allocator: Allocator,
    channel: *const gateway_core.ChannelRecord,
    group: []const u8,
    model: []const u8,
) Allocator.Error!*RouteUnit {
    const unit = try allocator.create(RouteUnit);
    errdefer allocator.destroy(unit);
    const key = try std.fmt.allocPrint(allocator, "{s}#fallback", .{channel.meta.key});
    errdefer allocator.free(key);
    const origin = try allocator.dupe(u8, channel.meta.origin);
    errdefer allocator.free(origin);
    const owned_group = try allocator.dupe(u8, group);
    errdefer allocator.free(owned_group);
    const public_model = try allocator.dupe(u8, model);
    errdefer allocator.free(public_model);
    const channel_key = try allocator.dupe(u8, channel.meta.key);
    errdefer allocator.free(channel_key);
    const upstream_model = try allocator.dupe(u8, model);
    errdefer allocator.free(upstream_model);
    unit.* = .{
        .meta = .{
            .key = key,
            .schema_version = channel.meta.schema_version,
            .logical_version = channel.meta.logical_version,
            .origin = origin,
            .updated_at = channel.meta.updated_at,
        },
        .group = owned_group,
        .public_model = public_model,
        .channel_key = channel_key,
        .key_index = channel.settings.fallback_key_index orelse 0,
        .upstream_model = upstream_model,
        .weight = 1,
        .status = gateway_core.status_enabled,
    };
    return unit;
}

/// 释放 `fallbackUnits` 创建的整批回退单元（字段 + 单元本身 + 列表切片）。
fn freeFallbackUnits(allocator: Allocator, units: []*const RouteUnit) void {
    for (units) |unit| freeFallbackUnit(allocator, unit);
    allocator.free(units);
}

/// 释放单个回退单元：字段清单复用记录自己的 `deinit`，避免两处漂移。
fn freeFallbackUnit(allocator: Allocator, unit: *const RouteUnit) void {
    unit.deinit(allocator);
    allocator.destroy(@constCast(unit));
}

inline fn eligible(health: *health_mod.MemoryHealthTable, unit: *const RouteUnit, exclude: []const []const u8, now: u64) bool {
    if (unit.status != gateway_core.status_enabled) return false;
    for (exclude) |key| if (std.mem.eql(u8, key, unit.meta.key)) return false;
    return health.isSelectable(unit.meta.key, now);
}

fn minCooldownRemaining(health: *health_mod.MemoryHealthTable, candidates: []const *const RouteUnit, now: u64) u64 {
    var minimum: ?u64 = null;
    for (candidates) |unit| {
        const remaining = health.coolingRemainingMs(unit.meta.key, now) orelse continue;
        if (minimum == null or remaining < minimum.?) minimum = remaining;
    }
    return minimum orelse 0;
}

fn registerChannelLimits(concurrency: *gateway_gate.concurrency.ConcurrencyState, snapshot: *const Snapshot) Allocator.Error!void {
    var iterator = snapshot.channels.iterator();
    while (iterator.next()) |entry| {
        const limit = entry.value_ptr.max_concurrency;
        if (limit > 0) {
            try concurrency.registerChannel(entry.value_ptr.meta.key, limit);
        } else {
            concurrency.unregisterChannel(entry.value_ptr.meta.key);
        }
    }
}

fn registerTokenBudgets(token: *token_budget.TokenBudgetState, snapshot: *const Snapshot) Allocator.Error!void {
    var iterator = snapshot.channels.iterator();
    while (iterator.next()) |entry| {
        const limit = entry.value_ptr.settings.tpm_limit;
        // 0 = 无限；registerChannel 会清除旧上限。
        try token.registerChannel(entry.value_ptr.meta.key, limit);
    }
}

/// 把可选的初始目录快照移入共享槽：接管快照值并销毁调用方的外壳。
fn snapshotSlot(allocator: Allocator, initial: ?*Snapshot) *gateway_core.gate.SharedSnapshot(Snapshot) {
    const cell = gateway_core.gate.SharedSnapshot(Snapshot).initEmpty(allocator) catch @panic("out of memory");
    if (initial) |snapshot| {
        const boxed = cell.reserve() catch @panic("out of memory");
        boxed.* = snapshot.*;
        cell.publish(boxed);
        allocator.destroy(snapshot);
    }
    return cell;
}

const __colocated_test_namespace = @This();

// ---- 就近放置的测试，来源 dispatch/tests/concurrency.zig ----
pub const test_dispatch_tests_concurrency = struct {
    // 调度行为测试共用的真实目录测试夹具。

    const std_ct = @import("std");

    const dispatch = @import("root.zig");

    const gateway_core_ct = @import("gateway_core");

    pub fn emptySnapshot(a: std_ct.mem.Allocator) !*dispatch.Snapshot {
        const snapshot = try a.create(dispatch.Snapshot);
        snapshot.* = .init(a);
        return snapshot;
    }

    /// 为 `group/model` 创建一个启用的 OpenAI 渠道和一条启用的路由。
    pub fn snapshotOne(a: std_ct.mem.Allocator, group: []const u8, model: []const u8) !*dispatch.Snapshot {
        const snapshot = try emptySnapshot(a);
        const channel = try a.create(gateway_core_ct.ChannelRecord);
        channel.* = .{
            .meta = .{
                .key = try a.dupe(u8, "channel-1"),
                .schema_version = 1,
                .logical_version = 1,
                .origin = try a.dupe(u8, "test"),
                .updated_at = .epoch,
            },
            .name = try a.dupe(u8, "Channel One"),
            .provider_type = try a.dupe(u8, "openai"),
            .base_url = try a.dupe(u8, "https://upstream.example"),
            .keys = try a.alloc(gateway_core_ct.ChannelKey, 1),
            .max_concurrency = 0,
            .status = 1,
            .settings = .{},
        };
        channel.keys[0] = .{ .index = 0, .secret = try a.dupe(u8, "sk-upstream"), .rpm_limit = 0 };
        try snapshot.channels.put(channel.meta.key, channel.*);

        const unit = gateway_core_ct.RouteUnitRecord{
            .meta = .{
                .key = try a.dupe(u8, "unit-1"),
                .schema_version = 1,
                .logical_version = 1,
                .origin = try a.dupe(u8, "test"),
                .updated_at = .epoch,
            },
            .group = try a.dupe(u8, group),
            .public_model = try a.dupe(u8, model),
            .channel_key = try a.dupe(u8, channel.meta.key),
            .key_index = 0,
            .upstream_model = try a.dupe(u8, model),
            .weight = 1,
            .status = 1,
        };
        try snapshot.units.append(a, unit);
        return snapshot;
    }

    const gate = @import("gateway_gate");

    /// 并发 select 的工作线程：对同一 dispatcher 反复选择，
    /// 任何异常或非预期候选都记入共享失败计数。
    const DispatcherSelectWorker = struct {
        fn run(d: *dispatch.Dispatcher, failures: *std_ct.atomic.Value(u32)) void {
            var arena_local = std_ct.heap.ArenaAllocator.init(std_ct.heap.page_allocator);
            defer arena_local.deinit();
            for (0..30) |_| {
                const result = d.select(arena_local.allocator(), "default", "gpt", &.{}, null, null) catch {
                    _ = failures.fetchAdd(1, .monotonic);
                    continue;
                };
                switch (result) {
                    .candidate => |candidate| {
                        if (!std_ct.mem.eql(u8, candidate.unit.meta.key, "unit-1")) _ = failures.fetchAdd(1, .monotonic);
                        var owned = candidate;
                        owned.deinit(arena_local.allocator());
                    },
                    .failure => _ = failures.fetchAdd(1, .monotonic),
                }
            }
        }
    };

    test "Dispatcher 并发 select 返回有效候选" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const now: u64 = 1_000_000;
        var health = dispatch.MemoryHealthTable.initWithClock(a, .initial, dispatch.Clock.fixed(&now));
        defer health.deinit();
        var concurrency = gate.concurrency.ConcurrencyState.init(a);
        defer concurrency.deinit();
        var dispatcher = dispatch.Dispatcher.init(a, try snapshotOne(a, "default", "gpt"), &health, &concurrency, std_ct.testing.io);
        defer dispatcher.deinit();
        var failures = std_ct.atomic.Value(u32).init(0);
        var threads: [4]std_ct.Thread = undefined;
        for (&threads) |*thread| thread.* = try std_ct.Thread.spawn(.{}, DispatcherSelectWorker.run, .{ &dispatcher, &failures });
        for (threads) |thread| thread.join();
        try std_ct.testing.expectEqual(@as(u32, 0), failures.load(.monotonic));
    }
};

// ---- 就近放置的测试，来源 dispatch/tests/dispatch.zig ----
pub const test_dispatch_tests_dispatch = struct {
    // 针对调度健康表、全局 P2C 选择、故障转移预算、候选解析、调度器与
    // 调度阶段的行为测试。

    const std_ct = @import("std");

    const gateway_core_ct = @import("gateway_core");

    const gateway_gate_ct = @import("gateway_gate");

    const gateway_pipeline = @import("gateway_pipeline");

    const dispatch = @import("root.zig");

    const RouteUnitRecord = gateway_core_ct.RouteUnitRecord;

    const ChannelRecord = gateway_core_ct.ChannelRecord;

    const ChannelKey = gateway_core_ct.ChannelKey;

    const ChannelSettings = gateway_core_ct.ChannelSettings;

    const HealthTable = dispatch.HealthTable;

    const MemoryHealthTable = dispatch.MemoryHealthTable;

    const AttemptReport = dispatch.AttemptReport;

    const FailureClass = dispatch.FailureClass;

    const P2cSelector = dispatch.P2cSelector;

    const initial_explore_rate = dispatch.initial_explore_rate;

    const RetryPolicy = dispatch.RetryPolicy;

    const AttemptOutcome = dispatch.AttemptOutcome;

    // ---------------------------------------------------------------------------
    // 测试夹具
    // ---------------------------------------------------------------------------

    fn meta(a: Allocator, key: []const u8) !gateway_core_ct.SyncMeta {
        return .{
            .key = try a.dupe(u8, key),
            .schema_version = 1,
            .logical_version = 1,
            .origin = try a.dupe(u8, "test"),
            .updated_at = .epoch,
        };
    }

    fn unit(a: Allocator, group: []const u8, model: []const u8, key: []const u8, weight: u32, status: u8) !RouteUnitRecord {
        return .{
            .meta = try meta(a, key),
            .group = try a.dupe(u8, group),
            .public_model = try a.dupe(u8, model),
            .channel_key = try a.dupe(u8, key),
            .key_index = 0,
            .upstream_model = try a.dupe(u8, model),
            .weight = weight,
            .status = status,
        };
    }

    fn channelFrom(
        a: Allocator,
        key: []const u8,
        base_url: []const u8,
        keys: []ChannelKey,
        settings: ChannelSettings,
    ) !ChannelRecord {
        return .{
            .meta = try meta(a, key),
            .name = try a.dupe(u8, key),
            .provider_type = try a.dupe(u8, "openai"),
            .base_url = try a.dupe(u8, base_url),
            .keys = keys,
            .max_concurrency = 10,
            .status = gateway_core_ct.status_enabled,
            .settings = settings,
        };
    }

    fn channel(a: Allocator, key: []const u8, secret: []const u8, base_url: []const u8) !ChannelRecord {
        const keys = try a.alloc(ChannelKey, 1);
        keys[0] = .{ .index = 0, .secret = try a.dupe(u8, secret), .rpm_limit = 0 };
        return channelFrom(a, key, base_url, keys, .{});
    }

    fn cand(a: Allocator, key: []const u8) !dispatch.Candidate {
        return .{
            .unit = try unit(a, "g", "m", key, 10, gateway_core_ct.status_enabled),
            .secret = try a.dupe(u8, "s"),
            .base_url = try a.dupe(u8, "https://u"),
            .upstream_model = try a.dupe(u8, "m"),
            .provider_type = try a.dupe(u8, "openai"),
            .settings = .{},
        };
    }

    fn snapshotWith(a: Allocator, units: []const RouteUnitRecord, channels: []const ChannelRecord) !*dispatch.Snapshot {
        const snapshot = try a.create(dispatch.Snapshot);
        snapshot.* = dispatch.Snapshot.init(a);
        for (units) |record| try snapshot.addUnit(record);
        for (channels) |record| try snapshot.setChannel(record);
        return snapshot;
    }

    const Fixture = struct {
        health: MemoryHealthTable,
        concurrency: gateway_gate_ct.concurrency.ConcurrencyState,
        dispatcher: dispatch.Dispatcher,

        fn init(a: Allocator, snapshot: ?*dispatch.Snapshot, clock: dispatch.Clock) !*Fixture {
            const self = try a.create(Fixture);
            self.health = MemoryHealthTable.initWithClock(a, .initial, clock);
            self.concurrency = gateway_gate_ct.concurrency.ConcurrencyState.init(a);
            self.dispatcher = dispatch.Dispatcher.initWithClock(a, snapshot, &self.health, &self.concurrency, clock);
            return self;
        }

        fn deinit(self: *Fixture) void {
            self.dispatcher.deinit();
            self.concurrency.deinit();
            self.health.deinit();
        }
    };

    fn clockTable(a: Allocator, now: *const u64) MemoryHealthTable {
        return MemoryHealthTable.initWithClock(a, .initial, dispatch.Clock.fixed(now));
    }

    fn assertPick(
        a: Allocator,
        units: []const RouteUnitRecord,
        health: *MemoryHealthTable,
        exclude: []const []const u8,
    ) !?*const RouteUnitRecord {
        const refs = try a.alloc(*const RouteUnitRecord, units.len);
        for (units, 0..) |_, index| refs[index] = &units[index];
        var concurrency = gateway_gate_ct.concurrency.ConcurrencyState.init(a);
        defer concurrency.deinit();
        var selector = P2cSelector.init(&concurrency, 2, initial_explore_rate);
        var prng = std_ct.Random.DefaultPrng.init(42);
        return selector.pick(
            a,
            refs,
            HealthTable.from(MemoryHealthTable, health),
            exclude,
            null,
            0,
            prng.random(),
        );
    }

    // ---------------------------------------------------------------------------
    // 调度器
    // ---------------------------------------------------------------------------

    test "Dispatcher.select 解析完整候选" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const units = [_]RouteUnitRecord{try unit(a, "g", "m", "ch1", 10, 1)};
        const channels = [_]ChannelRecord{try channel(a, "ch1", "sk-secret", "https://upstream.example")};

        var fixture = try Fixture.init(a, try snapshotWith(a, &units, &channels), .{ .real = std_ct.testing.io });
        defer fixture.deinit();

        const picked = try fixture.dispatcher.select(a, "g", "m", &.{}, null, null);
        try std_ct.testing.expect(picked == .candidate);
        try std_ct.testing.expectEqualStrings("sk-secret", picked.candidate.secret);
        try std_ct.testing.expectEqualStrings("https://upstream.example", picked.candidate.base_url);
    }

    test "唯一候选会被选中" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const units = [_]RouteUnitRecord{try unit(a, "g", "m", "only", 0, 1)};
        const channels = [_]ChannelRecord{try channel(a, "only", "s1", "https://u1")};

        var fixture = try Fixture.init(a, try snapshotWith(a, &units, &channels), .{ .real = std_ct.testing.io });
        defer fixture.deinit();

        const picked = try fixture.dispatcher.select(a, "g", "m", &.{}, null, null);
        try std_ct.testing.expect(picked == .candidate);
        try std_ct.testing.expectEqualStrings("only", picked.candidate.unit.meta.key);
    }

    test "key_index 无对应密钥时返回 all_unavailable" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var record = try unit(a, "g", "m", "ch1", 10, 1);
        record.key_index = 5; // 渠道只有 index=0 的密钥
        const units = [_]RouteUnitRecord{record};
        const channels = [_]ChannelRecord{try channel(a, "ch1", "sk-secret", "https://upstream.example")};

        var fixture = try Fixture.init(a, try snapshotWith(a, &units, &channels), .{ .real = std_ct.testing.io });
        defer fixture.deinit();

        const picked = try fixture.dispatcher.select(a, "g", "m", &.{}, null, null);
        try std_ct.testing.expect(picked == .failure);
        switch (picked.failure) {
            .all_unavailable => {},
            else => return error.TestUnexpectedOutcome,
        }
    }

    // ---------------------------------------------------------------------------
    // 回退密钥选择
    // ---------------------------------------------------------------------------

    test "fallback_key_index 非空时使用该密钥索引" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const keys = try a.alloc(ChannelKey, 2);
        keys[0] = .{ .index = 0, .secret = try a.dupe(u8, "sk-zero"), .rpm_limit = 0 };
        keys[1] = .{ .index = 1, .secret = try a.dupe(u8, "sk-one"), .rpm_limit = 0 };

        const channels = [_]ChannelRecord{try channelFrom(
            a,
            "fb",
            "https://upstream.example",
            keys,
            .{ .fallback = true, .fallback_key_index = 1 },
        )};

        var fixture = try Fixture.init(a, try snapshotWith(a, &.{}, &channels), .{ .real = std_ct.testing.io });
        defer fixture.deinit();

        const picked = try fixture.dispatcher.select(a, "default", "m", &.{}, null, null);
        try std_ct.testing.expect(picked == .candidate);
        try std_ct.testing.expectEqualStrings("sk-one", picked.candidate.secret);
        try std_ct.testing.expectEqual(@as(u32, 1), picked.candidate.unit.key_index);
    }

    test "fallback_key_index 为 null 时默认使用索引 0" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const keys = try a.alloc(ChannelKey, 1);
        keys[0] = .{ .index = 0, .secret = try a.dupe(u8, "sk-zero"), .rpm_limit = 0 };

        const channels = [_]ChannelRecord{try channelFrom(
            a,
            "fb",
            "https://upstream.example",
            keys,
            .{ .fallback = true, .fallback_key_index = null },
        )};

        var fixture = try Fixture.init(a, try snapshotWith(a, &.{}, &channels), .{ .real = std_ct.testing.io });
        defer fixture.deinit();

        const picked = try fixture.dispatcher.select(a, "default", "m", &.{}, null, null);
        try std_ct.testing.expect(picked == .candidate);
        try std_ct.testing.expectEqualStrings("sk-zero", picked.candidate.secret);
        try std_ct.testing.expectEqual(@as(u32, 0), picked.candidate.unit.key_index);
    }

    test "fallback_key_index 越界时不产生候选" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const keys = try a.alloc(ChannelKey, 1);
        keys[0] = .{ .index = 0, .secret = try a.dupe(u8, "sk-zero"), .rpm_limit = 0 };

        const channels = [_]ChannelRecord{try channelFrom(
            a,
            "fb",
            "https://upstream.example",
            keys,
            .{ .fallback = true, .fallback_key_index = 5 },
        )};

        var fixture = try Fixture.init(a, try snapshotWith(a, &.{}, &channels), .{ .real = std_ct.testing.io });
        defer fixture.deinit();

        const picked = try fixture.dispatcher.select(a, "default", "m", &.{}, null, null);
        try std_ct.testing.expect(picked == .failure);
        switch (picked.failure) {
            .all_unavailable => {},
            else => return error.TestUnexpectedOutcome,
        }
    }

    test "Dispatcher 跳过禁用渠道" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var disabled = try channel(a, "ch1", "sk-secret", "https://upstream.example");
        disabled.status = 2; // 手动禁用
        const units = [_]RouteUnitRecord{try unit(a, "g", "m", "ch1", 10, 1)};
        const channels = [_]ChannelRecord{disabled};

        var fixture = try Fixture.init(a, try snapshotWith(a, &units, &channels), .{ .real = std_ct.testing.io });
        defer fixture.deinit();

        const picked = try fixture.dispatcher.select(a, "g", "m", &.{}, null, null);
        try std_ct.testing.expect(picked == .failure);
        switch (picked.failure) {
            .all_unavailable => {},
            else => return error.TestUnexpectedOutcome,
        }
    }

    test "快照未就绪时 Dispatcher 返回 snapshot_not_ready" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var fixture = try Fixture.init(a, null, .{ .real = std_ct.testing.io });
        defer fixture.deinit();

        const picked = try fixture.dispatcher.select(a, "g", "m", &.{}, null, null);
        try std_ct.testing.expect(picked == .failure);
        switch (picked.failure) {
            .snapshot_not_ready => {},
            else => return error.TestUnexpectedOutcome,
        }
    }

    test "channelName 对已知键返回名称，未知键返回 null" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var empty = try Fixture.init(a, null, .{ .real = std_ct.testing.io });
        defer empty.deinit();
        try std_ct.testing.expect((try empty.dispatcher.channelName(a, "nope")) == null);

        const units = [_]RouteUnitRecord{try unit(a, "g", "m", "ch1", 10, 1)};
        const channels = [_]ChannelRecord{try channel(a, "ch1", "s1", "https://u1")};
        var fixture = try Fixture.init(a, try snapshotWith(a, &units, &channels), .{ .real = std_ct.testing.io });
        defer fixture.deinit();
        const known = try fixture.dispatcher.channelName(a, "ch1");
        try std_ct.testing.expect(known != null);
        try std_ct.testing.expectEqualStrings("ch1", known.?);
        try std_ct.testing.expect((try fixture.dispatcher.channelName(a, "nope")) == null);
    }

    // ---------------------------------------------------------------------------
    // 候选切片 / 回退单元释放责任（非 arena：泄漏即失败）
    // ---------------------------------------------------------------------------

    test "select 释放中间切片且无泄漏" {
        const a = std_ct.testing.allocator;
        const units = [_]RouteUnitRecord{try unit(a, "g", "m", "ch1", 10, 1)};
        const channels = [_]ChannelRecord{try channel(a, "ch1", "sk-secret", "https://upstream.example")};

        const fixture = try Fixture.init(a, try snapshotWith(a, &units, &channels), .{ .real = std_ct.testing.io });
        defer {
            // dispatcher.deinit 接管并销毁快照；Fixture 自身由测试释放。
            fixture.deinit();
            a.destroy(fixture);
        }

        const picked = try fixture.dispatcher.select(a, "g", "m", &.{}, null, null);
        try std_ct.testing.expect(picked == .candidate);
        var resolved = picked.candidate;
        try std_ct.testing.expectEqualStrings("ch1", resolved.unit.meta.key);
        resolved.deinit(a);
    }

    test "select 释放回退单元且无泄漏" {
        const a = std_ct.testing.allocator;
        const keys = try a.alloc(ChannelKey, 1);
        keys[0] = .{ .index = 0, .secret = try a.dupe(u8, "sk-zero"), .rpm_limit = 0 };
        const channels = [_]ChannelRecord{try channelFrom(
            a,
            "fb",
            "https://upstream.example",
            keys,
            .{ .fallback = true },
        )};

        const fixture = try Fixture.init(a, try snapshotWith(a, &.{}, &channels), .{ .real = std_ct.testing.io });
        defer {
            fixture.deinit();
            a.destroy(fixture);
        }

        // 没有匹配的路由单元 → 走 fallbackUnits；回退单元的键/字段必须随 select 返回释放。
        const picked = try fixture.dispatcher.select(a, "default", "m", &.{}, null, null);
        try std_ct.testing.expect(picked == .candidate);
        var resolved = picked.candidate;
        try std_ct.testing.expectEqualStrings("fb", resolved.unit.channel_key);
        resolved.deinit(a);
    }

    // 回退选路语义：渠道级 groups 退役后，回退候选与请求组无关，
    // 只受 fallback 标志、启用状态与 key 存在性约束。
    test "回退渠道可服务快照中没有路由单元的组" {
        const a = std_ct.testing.allocator;
        const keys = try a.alloc(ChannelKey, 1);
        keys[0] = .{ .index = 0, .secret = try a.dupe(u8, "sk-zero"), .rpm_limit = 0 };
        const channels = [_]ChannelRecord{try channelFrom(
            a,
            "fb",
            "https://upstream.example",
            keys,
            .{ .fallback = true },
        )};

        const fixture = try Fixture.init(a, try snapshotWith(a, &.{}, &channels), .{ .real = std_ct.testing.io });
        defer {
            fixture.deinit();
            a.destroy(fixture);
        }

        // 没有任何路由单元，且请求组与渠道历史组成员无关 → 仍产出回退候选。
        const picked = try fixture.dispatcher.select(a, "premium", "m", &.{}, null, null);
        try std_ct.testing.expect(picked == .candidate);
        var resolved = picked.candidate;
        try std_ct.testing.expectEqualStrings("premium", resolved.unit.group);
        resolved.deinit(a);
    }

    test "禁用或没有 key 的回退渠道不产出候选" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const disabled_keys = try a.alloc(ChannelKey, 1);
        disabled_keys[0] = .{ .index = 0, .secret = try a.dupe(u8, "sk-off"), .rpm_limit = 0 };
        var disabled = try channelFrom(a, "fb-off", "https://upstream.example", disabled_keys, .{ .fallback = true });
        disabled.status = 2; // 手动禁用，取值见 ChannelRecord.status 的注释
        const keyless = try channelFrom(a, "fb-empty", "https://upstream.example", &.{}, .{ .fallback = true });
        const channels = [_]ChannelRecord{ disabled, keyless };

        const fixture = try Fixture.init(a, try snapshotWith(a, &.{}, &channels), .{ .real = std_ct.testing.io });
        defer fixture.deinit();

        const picked = try fixture.dispatcher.select(a, "default", "m", &.{}, null, null);
        try std_ct.testing.expect(picked == .failure);
        switch (picked.failure) {
            .model_unknown => {},
            else => return error.TestUnexpectedOutcome,
        }
    }

    test "多个回退渠道并存时每次 select 的候选都可释放" {
        const a = std_ct.testing.allocator;
        const keys_one = try a.alloc(ChannelKey, 1);
        keys_one[0] = .{ .index = 0, .secret = try a.dupe(u8, "sk-one"), .rpm_limit = 0 };
        const keys_two = try a.alloc(ChannelKey, 1);
        keys_two[0] = .{ .index = 0, .secret = try a.dupe(u8, "sk-two"), .rpm_limit = 0 };
        const channels = [_]ChannelRecord{
            try channelFrom(a, "fb-1", "https://upstream.example", keys_one, .{ .fallback = true }),
            try channelFrom(a, "fb-2", "https://upstream.example", keys_two, .{ .fallback = true }),
        };

        const fixture = try Fixture.init(a, try snapshotWith(a, &.{}, &channels), .{ .real = std_ct.testing.io });
        defer {
            fixture.deinit();
            a.destroy(fixture);
        }

        // 无单元 → 两个渠道都产出回退候选；重复调用验证分配/释放成对（泄漏检查分配器）。
        for (0..3) |_| {
            const picked = try fixture.dispatcher.select(a, "default", "m", &.{}, null, null);
            try std_ct.testing.expect(picked == .candidate);
            const from_fallback = std_ct.mem.eql(u8, picked.candidate.unit.channel_key, "fb-1") or
                std_ct.mem.eql(u8, picked.candidate.unit.channel_key, "fb-2");
            try std_ct.testing.expect(from_fallback);
            var resolved = picked.candidate;
            resolved.deinit(a);
        }
    }
};

// ---- 就近放置的测试，来源 dispatch/tests/dispatch_filters.zig ----
pub const test_dispatch_tests_dispatch_filters = struct {
    // 数据驱动调度过滤器的行为测试：在可插拔 `Selector` 插槽之上，
    // 覆盖优先级分层（`settings.priority`）与上下文容量适配
    // （`settings.context_window`）。
    //
    // 固定语义：
    // - 优先级分层：只有存在**可用**候选的最高优先级层参与竞争；当更高层
    //   的候选全部被排除或处于冷却时，会自动降到更低层 —— 层级下降是过滤器
    //   重新运行，而不是专用代码路径。
    // - 粘性不跨层：较低层中已绑定的渠道会像其他低层候选一样被丢弃
    //   （优先级高于粘性）。
    // - 上下文容量是可行性条件，先于偏好执行：无法容纳提示词 + 输出预算的
    //   窗口会被丢弃；未配置窗口的渠道视为不限容量（中性）。溢出升级会抬高
    //   下限，因此下一次选择只能落到严格更大的窗口。

    const std_ct = @import("std");

    const gateway_core_ct = @import("gateway_core");

    const gateway_gate_ct = @import("gateway_gate");

    const dispatch = @import("root.zig");

    const RouteUnitRecord = gateway_core_ct.RouteUnitRecord;

    const ChannelRecord = gateway_core_ct.ChannelRecord;

    const ChannelKey = gateway_core_ct.ChannelKey;

    const ChannelSettings = gateway_core_ct.ChannelSettings;

    fn meta(a: Allocator, key: []const u8) !gateway_core_ct.SyncMeta {
        return .{
            .key = try a.dupe(u8, key),
            .schema_version = 1,
            .logical_version = 1,
            .origin = try a.dupe(u8, "test"),
            .updated_at = .epoch,
        };
    }

    fn unit(a: Allocator, group: []const u8, model: []const u8, key: []const u8, weight: u32) !RouteUnitRecord {
        return .{
            .meta = try meta(a, key),
            .group = try a.dupe(u8, group),
            .public_model = try a.dupe(u8, model),
            .channel_key = try a.dupe(u8, key),
            .key_index = 0,
            .upstream_model = try a.dupe(u8, model),
            .weight = weight,
            .status = 1,
        };
    }

    fn channel(a: Allocator, key: []const u8, settings: ChannelSettings) !ChannelRecord {
        const keys = try a.alloc(ChannelKey, 1);
        keys[0] = .{ .index = 0, .secret = try a.dupe(u8, "sk-test"), .rpm_limit = 0 };
        return .{
            .meta = try meta(a, key),
            .name = try a.dupe(u8, key),
            .provider_type = try a.dupe(u8, "openai"),
            .base_url = try std_ct.fmt.allocPrint(a, "https://{s}.invalid", .{key}),
            .keys = keys,
            .max_concurrency = 10,
            .status = 1,
            .settings = settings,
        };
    }

    fn snapshotWith(a: Allocator, units: []const RouteUnitRecord, channels: []const ChannelRecord) !*dispatch.Snapshot {
        const snapshot = try a.create(dispatch.Snapshot);
        snapshot.* = dispatch.Snapshot.init(a);
        for (units) |record| try snapshot.addUnit(record);
        for (channels) |record| try snapshot.setChannel(record);
        return snapshot;
    }

    const Harness = struct {
        health: dispatch.MemoryHealthTable,
        concurrency: gateway_gate_ct.concurrency.ConcurrencyState,
        dispatcher: dispatch.Dispatcher,

        fn init(
            a: Allocator,
            snapshot: *dispatch.Snapshot,
            kind: dispatch.SelectorKind,
            clock: dispatch.Clock,
        ) !*Harness {
            const self = try a.create(Harness);
            self.health = dispatch.MemoryHealthTable.initWithClock(a, .initial, clock);
            self.concurrency = gateway_gate_ct.concurrency.ConcurrencyState.init(a);
            self.dispatcher = dispatch.Dispatcher.initWithClock(a, snapshot, &self.health, &self.concurrency, clock);
            switch (kind) {
                .p2c => {
                    const p2c = try a.create(dispatch.P2cSelector);
                    p2c.* = dispatch.P2cSelector.init(&self.concurrency, 2, dispatch.initial_explore_rate);
                    _ = self.dispatcher.withSelector(p2c.selector());
                },
                .weighted_random => {
                    const weighted = try a.create(dispatch.WeightedRandom);
                    weighted.* = dispatch.WeightedRandom.init(1.0);
                    _ = self.dispatcher.withSelector(weighted.selector());
                },
            }
            return self;
        }

        fn deinit(self: *Harness) void {
            self.dispatcher.deinit();
            self.concurrency.deinit();
            self.health.deinit();
        }
    };

    fn pickedKey(
        harness: *Harness,
        a: Allocator,
        exclude: []const []const u8,
        min_context: ?u64,
    ) !?[]const u8 {
        const result = try harness.dispatcher.select(a, "g", "m", exclude, null, min_context);
        return switch (result) {
            .candidate => |picked| picked.unit.channel_key,
            .failure => null,
        };
    }

    fn countPicks(
        harness: *Harness,
        a: Allocator,
        key: []const u8,
        rounds: usize,
        min_context: ?u64,
    ) !f64 {
        var hits: usize = 0;
        for (0..rounds) |_| {
            const picked = (try pickedKey(harness, a, &.{}, min_context)) orelse
                return error.NoCandidate;
            if (std_ct.mem.eql(u8, picked, key)) hits += 1;
        }
        return @as(f64, @floatFromInt(hits)) / @as(f64, @floatFromInt(rounds));
    }

    // ---------------------------------------------------------------------------
    // 优先级分层
    // ---------------------------------------------------------------------------

    test "优先级分层优先最高可用层" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        // ch-hi：优先级 10，权重 1；ch-lo：优先级 0，权重 100 —— 权重
        // 不能跨层。
        for ([_]dispatch.SelectorKind{ .p2c, .weighted_random }) |kind| {
            const units_copy = [_]RouteUnitRecord{
                try unit(a, "g", "m", "ch-hi", 1),
                try unit(a, "g", "m", "ch-lo", 100),
            };
            const channels = [_]ChannelRecord{
                try channel(a, "ch-hi", .{ .priority = 10 }),
                try channel(a, "ch-lo", .{}),
            };
            var harness = try Harness.init(a, try snapshotWith(a, &units_copy, &channels), kind, .{ .real = std_ct.testing.io });
            defer harness.deinit();
            const share = try countPicks(harness, a, "ch-hi", 50, null);
            try std_ct.testing.expectEqual(@as(f64, 1.0), share);
        }
    }

    test "最高层被排除时降级到较低层" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const units = [_]RouteUnitRecord{
            try unit(a, "g", "m", "ch-hi", 1),
            try unit(a, "g", "m", "ch-lo", 1),
        };
        const channels = [_]ChannelRecord{
            try channel(a, "ch-hi", .{ .priority = 10 }),
            try channel(a, "ch-lo", .{}),
        };

        var harness = try Harness.init(a, try snapshotWith(a, &units, &channels), .weighted_random, .{ .real = std_ct.testing.io });
        defer harness.deinit();

        const excluded = try pickedKey(harness, a, &.{"ch-hi"}, null);
        try std_ct.testing.expectEqualStrings("ch-lo", excluded.?);
        // 没有排除项 → 回到更高层。
        const normal = try pickedKey(harness, a, &.{}, null);
        try std_ct.testing.expectEqualStrings("ch-hi", normal.?);
    }

    test "最高层冷却时降级，恢复后回升" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var now: u64 = 1_000_000;
        const units = [_]RouteUnitRecord{
            try unit(a, "g", "m", "ch-hi", 1),
            try unit(a, "g", "m", "ch-lo", 1),
        };
        const channels = [_]ChannelRecord{
            try channel(a, "ch-hi", .{ .priority = 10 }),
            try channel(a, "ch-lo", .{}),
        };

        var harness = try Harness.init(
            a,
            try snapshotWith(a, &units, &channels),
            .weighted_random,
            dispatch.Clock.fixed(&now),
        );
        defer harness.deinit();

        // 高层 Fatal → 冷却 300ms。
        harness.dispatcher.report("ch-hi", .init(.{ .failure = .retryable }, null, null));
        const cooling = try pickedKey(harness, a, &.{}, null);
        try std_ct.testing.expectEqualStrings("ch-lo", cooling.?);

        // 冷却结束（now 前进 300ms）→ 回到更高层。
        now = 1_000_301;
        const recovered = try pickedKey(harness, a, &.{}, null);
        try std_ct.testing.expectEqualStrings("ch-hi", recovered.?);
    }

    // ---------------------------------------------------------------------------
    // 上下文容量适配
    // ---------------------------------------------------------------------------

    test "上下文容量过滤掉无法容纳请求的渠道" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        // ch-tiny：窗口 1000；ch-big：窗口 100_000。请求需要 50_000。
        const required: ?u64 = 50_000;

        for ([_]dispatch.SelectorKind{ .p2c, .weighted_random }) |kind| {
            const units_copy = [_]RouteUnitRecord{
                try unit(a, "g", "m", "ch-tiny", 100),
                try unit(a, "g", "m", "ch-big", 1),
            };
            const channels = [_]ChannelRecord{
                try channel(a, "ch-tiny", .{ .context_window = 1_000 }),
                try channel(a, "ch-big", .{ .context_window = 100_000 }),
            };
            var harness = try Harness.init(a, try snapshotWith(a, &units_copy, &channels), kind, .{ .real = std_ct.testing.io });
            defer harness.deinit();
            const share = try countPicks(harness, a, "ch-big", 30, required);
            try std_ct.testing.expectEqual(@as(f64, 1.0), share);
        }
    }

    test "未配置 context_window 的渠道保持中性" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const units = [_]RouteUnitRecord{try unit(a, "g", "m", "ch-unlimited", 1)};
        const channels = [_]ChannelRecord{try channel(a, "ch-unlimited", .{})};

        var harness = try Harness.init(a, try snapshotWith(a, &units, &channels), .weighted_random, .{ .real = std_ct.testing.io });
        defer harness.deinit();

        const picked = try pickedKey(harness, a, &.{}, 999_999);
        try std_ct.testing.expectEqualStrings("ch-unlimited", picked.?);
    }

    // ---------------------------------------------------------------------------
    // 优先级分层 × 限流循环
    // ---------------------------------------------------------------------------

    test "高层限流拒绝时降级选择较低层" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var now: u64 = 1_000_000;
        const units = [_]RouteUnitRecord{
            try unit(a, "g", "m", "ch-hi", 1),
            try unit(a, "g", "m", "ch-lo", 1),
        };
        const channels = [_]ChannelRecord{
            try channel(a, "ch-hi", .{ .priority = 10 }),
            try channel(a, "ch-lo", .{}),
        };

        var harness = try Harness.init(
            a,
            try snapshotWith(a, &units, &channels),
            .weighted_random,
            dispatch.Clock.fixed(&now),
        );
        defer harness.deinit();

        var limits: std_ct.StringHashMapUnmanaged(dispatch.RateLimitSpec) = .empty;
        defer limits.deinit(a);
        try limits.put(a, "ch-hi", .{ .requests = 1, .window_ms = 60_000 });
        try harness.dispatcher.setLimits(&limits);

        // 第一次选择：抽中最高层 ch-hi，并消耗其唯一的限流名额。
        const first = try pickedKey(harness, a, &.{}, null);
        try std_ct.testing.expectEqualStrings("ch-hi", first.?);

        // 第二次选择：ch-hi 被限流器拒绝 → pickWithinLimits 在同一次选择中
        // 重新计算层级 → 落到较低层的 ch-lo。
        const second = try pickedKey(harness, a, &.{}, null);
        try std_ct.testing.expectEqualStrings("ch-lo", second.?);
    }

    test "提高上下文下限后只选择严格更大的窗口" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        // 三层窗口：1k / 10k / 100k。请求需要 50k：1k 在调度时被过滤；
        // 10k 可以容纳（预过滤只看估算值），但真实溢出后下限提高到
        // 10_001 → 只剩 100k。
        const units = [_]RouteUnitRecord{
            try unit(a, "g", "m", "ch-1k", 100),
            try unit(a, "g", "m", "ch-10k", 50),
            try unit(a, "g", "m", "ch-100k", 1),
        };
        const channels = [_]ChannelRecord{
            try channel(a, "ch-1k", .{ .context_window = 1_000 }),
            try channel(a, "ch-10k", .{ .context_window = 10_000 }),
            try channel(a, "ch-100k", .{ .context_window = 100_000 }),
        };

        var harness = try Harness.init(a, try snapshotWith(a, &units, &channels), .weighted_random, .{ .real = std_ct.testing.io });
        defer harness.deinit();

        for (0..10) |_| {
            const picked = (try pickedKey(harness, a, &.{}, 5_000)) orelse return error.NoCandidate;
            try std_ct.testing.expect(!std_ct.mem.eql(u8, picked, "ch-1k"));
        }

        const escalated = (try pickedKey(harness, a, &.{}, 10_001)) orelse return error.NoCandidate;
        try std_ct.testing.expectEqualStrings("ch-100k", escalated);
        try std_ct.testing.expect((try pickedKey(harness, a, &.{}, 100_001)) == null);
    }
    test "别名优先级层按路由优先级选择" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var high = try unit(a, "g", "m", "ch-high", 1);
        high.layer_strategy = try a.dupe(u8, "priority");
        high.selector = try a.dupe(u8, "weighted_random");
        high.priority = 9;
        var low = try unit(a, "g", "m", "ch-low", 100);
        low.layer_strategy = try a.dupe(u8, "priority");
        low.selector = try a.dupe(u8, "weighted_random");
        low.priority = 1;
        const units = [_]RouteUnitRecord{ high, low };
        const channels = [_]ChannelRecord{
            try channel(a, "ch-high", .{}),
            try channel(a, "ch-low", .{}),
        };
        var harness = try Harness.init(a, try snapshotWith(a, &units, &channels), .weighted_random, .{ .real = std_ct.testing.io });
        defer harness.deinit();

        const picked = try pickedKey(harness, a, &.{}, null);
        try std_ct.testing.expectEqualStrings("ch-high", picked.?);
    }

    test "回退到其他别名分层后使用该层的选择器" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var now: u64 = 1_000_000;
        var high = try unit(a, "g", "m", "ch-high", 1);
        high.layer_strategy = try a.dupe(u8, "priority");
        high.selector = try a.dupe(u8, "weighted_random");
        high.priority = 9;
        var low_degraded = try unit(a, "g", "m", "ch-low-degraded", 1);
        low_degraded.layer_strategy = try a.dupe(u8, "priority");
        low_degraded.selector = try a.dupe(u8, "p2c");
        low_degraded.priority = 1;
        var low_healthy = try unit(a, "g", "m", "ch-low-healthy", 1);
        low_healthy.layer_strategy = try a.dupe(u8, "priority");
        low_healthy.selector = try a.dupe(u8, "p2c");
        low_healthy.priority = 1;

        const units = [_]RouteUnitRecord{ high, low_degraded, low_healthy };
        const channels = [_]ChannelRecord{
            try channel(a, "ch-high", .{}),
            try channel(a, "ch-low-degraded", .{}),
            try channel(a, "ch-low-healthy", .{}),
        };
        var harness = try Harness.init(a, try snapshotWith(a, &units, &channels), .weighted_random, dispatch.Clock.fixed(&now));
        defer harness.deinit();

        for (0..12) |_| {
            harness.health.record("ch-low-degraded", .init(.{ .failure = .retryable }, null, null));
            now += 10_000;
        }

        var healthy_picks: usize = 0;
        for (0..40) |_| {
            const picked = try pickedKey(harness, a, &.{"ch-high"}, null) orelse return error.NoCandidate;
            if (std_ct.mem.eql(u8, picked, "ch-low-healthy")) healthy_picks += 1;
        }

        try std_ct.testing.expect(healthy_picks >= 38);
    }

    test "限流拒绝后重新选择分层并使用回退层选择器" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var now: u64 = 1_000_000;
        var high = try unit(a, "g", "m", "ch-high-limited", 1);
        high.layer_strategy = try a.dupe(u8, "priority");
        high.selector = try a.dupe(u8, "weighted_random");
        high.priority = 9;
        var low_degraded = try unit(a, "g", "m", "ch-low-limited-degraded", 1);
        low_degraded.layer_strategy = try a.dupe(u8, "priority");
        low_degraded.selector = try a.dupe(u8, "p2c");
        low_degraded.priority = 1;
        var low_healthy = try unit(a, "g", "m", "ch-low-limited-healthy", 1);
        low_healthy.layer_strategy = try a.dupe(u8, "priority");
        low_healthy.selector = try a.dupe(u8, "p2c");
        low_healthy.priority = 1;

        const units = [_]RouteUnitRecord{ high, low_degraded, low_healthy };
        const channels = [_]ChannelRecord{
            try channel(a, "ch-high-limited", .{}),
            try channel(a, "ch-low-limited-degraded", .{}),
            try channel(a, "ch-low-limited-healthy", .{}),
        };
        var harness = try Harness.init(a, try snapshotWith(a, &units, &channels), .weighted_random, dispatch.Clock.fixed(&now));
        defer harness.deinit();

        var limits: std_ct.StringHashMapUnmanaged(dispatch.RateLimitSpec) = .empty;
        defer limits.deinit(a);
        try limits.put(a, "ch-high-limited", .{ .requests = 1, .window_ms = 60_000 });
        try harness.dispatcher.setLimits(&limits);

        for (0..12) |_| {
            harness.health.record("ch-low-limited-degraded", .init(.{ .failure = .retryable }, null, null));
            now += 10_000;
        }

        const first = try pickedKey(harness, a, &.{}, null);
        try std_ct.testing.expectEqualStrings("ch-high-limited", first.?);

        var healthy_picks: usize = 0;
        for (0..200) |_| {
            const picked = try pickedKey(harness, a, &.{}, null) orelse return error.NoCandidate;
            if (std_ct.mem.eql(u8, picked, "ch-low-limited-healthy")) healthy_picks += 1;
        }

        try std_ct.testing.expect(healthy_picks >= 130);
    }

    test "别名上下文层选择最小可容纳层" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var small = try unit(a, "g", "m", "ch-16k", 100);
        small.layer_strategy = try a.dupe(u8, "context");
        small.selector = try a.dupe(u8, "p2c");
        small.context_window = 16_000;
        var sufficient = try unit(a, "g", "m", "ch-64k", 1);
        sufficient.layer_strategy = try a.dupe(u8, "context");
        sufficient.selector = try a.dupe(u8, "p2c");
        sufficient.context_window = 64_000;
        const units = [_]RouteUnitRecord{ small, sufficient };
        const channels = [_]ChannelRecord{
            try channel(a, "ch-16k", .{ .context_window = 128_000 }),
            try channel(a, "ch-64k", .{ .context_window = 128_000 }),
        };
        var harness = try Harness.init(a, try snapshotWith(a, &units, &channels), .weighted_random, .{ .real = std_ct.testing.io });
        defer harness.deinit();

        const picked = try pickedKey(harness, a, &.{}, 32_000);
        try std_ct.testing.expectEqualStrings("ch-64k", picked.?);
    }
};

// ---- 就近放置的测试，来源 dispatch/tests/ratelimit.zig ----
pub const test_dispatch_tests_ratelimit = struct {
    // 调度行为测试共用的真实目录测试夹具。

    const std_ct = @import("std");

    const dispatch = @import("root.zig");

    const gateway_core_ct = @import("gateway_core");

    pub fn emptySnapshot(a: std_ct.mem.Allocator) !*dispatch.Snapshot {
        const snapshot = try a.create(dispatch.Snapshot);
        snapshot.* = .init(a);
        return snapshot;
    }

    /// 为 `group/model` 创建一个启用的 OpenAI 渠道和一条启用的路由。
    pub fn snapshotOne(a: std_ct.mem.Allocator, group: []const u8, model: []const u8) !*dispatch.Snapshot {
        const snapshot = try emptySnapshot(a);
        const channel = try a.create(gateway_core_ct.ChannelRecord);
        channel.* = .{
            .meta = .{
                .key = try a.dupe(u8, "channel-1"),
                .schema_version = 1,
                .logical_version = 1,
                .origin = try a.dupe(u8, "test"),
                .updated_at = .epoch,
            },
            .name = try a.dupe(u8, "Channel One"),
            .provider_type = try a.dupe(u8, "openai"),
            .base_url = try a.dupe(u8, "https://upstream.example"),
            .keys = try a.alloc(gateway_core_ct.ChannelKey, 1),
            .max_concurrency = 0,
            .status = 1,
            .settings = .{},
        };
        channel.keys[0] = .{ .index = 0, .secret = try a.dupe(u8, "sk-upstream"), .rpm_limit = 0 };
        try snapshot.channels.put(channel.meta.key, channel.*);

        const unit = gateway_core_ct.RouteUnitRecord{
            .meta = .{
                .key = try a.dupe(u8, "unit-1"),
                .schema_version = 1,
                .logical_version = 1,
                .origin = try a.dupe(u8, "test"),
                .updated_at = .epoch,
            },
            .group = try a.dupe(u8, group),
            .public_model = try a.dupe(u8, model),
            .channel_key = try a.dupe(u8, channel.meta.key),
            .key_index = 0,
            .upstream_model = try a.dupe(u8, model),
            .weight = 1,
            .status = 1,
        };
        try snapshot.units.append(a, unit);
        return snapshot;
    }

    const gate = @import("gateway_gate");

    test "未配置限流时 Dispatcher 保持原有行为" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const now: u64 = 1_000_000;
        var health = dispatch.MemoryHealthTable.initWithClock(a, .initial, dispatch.Clock.fixed(&now));
        defer health.deinit();
        var concurrency = gate.concurrency.ConcurrencyState.init(a);
        defer concurrency.deinit();
        var dispatcher = dispatch.Dispatcher.init(a, try snapshotOne(a, "default", "gpt"), &health, &concurrency, std_ct.testing.io);
        defer dispatcher.deinit();
        const result = try dispatcher.select(a, "default", "gpt", &.{}, null, null);
        try std_ct.testing.expect(result == .candidate);
    }

    test "按单元限流时 Dispatcher 返回 rate_limited" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const now: u64 = 1_000_000;
        var health = dispatch.MemoryHealthTable.initWithClock(a, .initial, dispatch.Clock.fixed(&now));
        defer health.deinit();
        var concurrency = gate.concurrency.ConcurrencyState.init(a);
        defer concurrency.deinit();
        var dispatcher = dispatch.Dispatcher.init(a, try snapshotOne(a, "default", "gpt"), &health, &concurrency, std_ct.testing.io);
        defer dispatcher.deinit();
        var limits: std_ct.StringHashMapUnmanaged(dispatch.RateLimitSpec) = .empty;
        defer limits.deinit(a);
        try limits.put(a, "unit-1", .{ .requests = 1, .window_ms = 1_000 });
        try dispatcher.setLimits(&limits);
        const first = try dispatcher.select(a, "default", "gpt", &.{}, null, null);
        try std_ct.testing.expect(first == .candidate);
        const result = try dispatcher.select(a, "default", "gpt", &.{}, null, null);
        try std_ct.testing.expect(result == .failure);
        try std_ct.testing.expect(result.failure == .rate_limited);
    }

    test "Dispatcher 只消耗选中单元的配额" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const now: u64 = 1_000_000;
        var health = dispatch.MemoryHealthTable.initWithClock(a, .initial, dispatch.Clock.fixed(&now));
        defer health.deinit();
        var concurrency = gate.concurrency.ConcurrencyState.init(a);
        defer concurrency.deinit();
        var dispatcher = dispatch.Dispatcher.init(a, try snapshotOne(a, "default", "gpt"), &health, &concurrency, std_ct.testing.io);
        defer dispatcher.deinit();
        var limits: std_ct.StringHashMapUnmanaged(dispatch.RateLimitSpec) = .empty;
        defer limits.deinit(a);
        try limits.put(a, "unit-1", .{ .requests = 1, .window_ms = 1_000 });
        try limits.put(a, "other-unit", .{ .requests = 1, .window_ms = 1_000 });
        try dispatcher.setLimits(&limits);
        _ = try dispatcher.select(a, "default", "gpt", &.{}, null, null);
        try std_ct.testing.expectEqual(@as(usize, 1), dispatcher.rl.bucketCount("unit-1"));
        try std_ct.testing.expectEqual(@as(usize, 0), dispatcher.rl.bucketCount("other-unit"));
    }

    test "空快照下 Dispatcher 返回 model_unknown" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const now: u64 = 1_000_000;
        var health = dispatch.MemoryHealthTable.initWithClock(a, .initial, dispatch.Clock.fixed(&now));
        defer health.deinit();
        var concurrency = gate.concurrency.ConcurrencyState.init(a);
        defer concurrency.deinit();
        var dispatcher = dispatch.Dispatcher.init(a, try emptySnapshot(a), &health, &concurrency, std_ct.testing.io);
        defer dispatcher.deinit();
        const result = try dispatcher.select(a, "default", "gpt", &.{}, null, null);
        try std_ct.testing.expect(result == .failure);
        try std_ct.testing.expect(result.failure == .model_unknown);
    }

    test "目录快照发布后新租约读取新代" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const now: u64 = 1_000_000;
        var health = dispatch.MemoryHealthTable.initWithClock(a, .initial, dispatch.Clock.fixed(&now));
        defer health.deinit();
        var concurrency = gate.concurrency.ConcurrencyState.init(a);
        defer concurrency.deinit();
        var dispatcher = dispatch.Dispatcher.init(a, try snapshotOne(a, "default", "gpt"), &health, &concurrency, std_ct.testing.io);
        defer dispatcher.deinit();

        {
            const old_lease = dispatcher.acquireSnapshot() orelse return error.ExpectedSnapshot;
            try std_ct.testing.expectEqual(@as(usize, 1), old_lease.value.channels.count());
            old_lease.release();
        }
        try dispatcher.setSnapshot(try emptySnapshot(a));

        const current_lease = dispatcher.acquireSnapshot() orelse return error.ExpectedSnapshot;
        defer current_lease.release();
        try std_ct.testing.expectEqual(@as(usize, 0), current_lease.value.channels.count());
    }
};
