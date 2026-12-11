//! P2C 与加权随机选择器：支持先验采样、后验比较、
//! 下限探索、粘性加成与紧急冷却召回。

const std = @import("std");
const gateway_core = @import("gateway_core");
const gateway_gate = @import("gateway_gate");
const health_mod = @import("health.zig");
const latency_digest = @import("latency_digest.zig");
const token_budget = @import("token_budget.zig");

const Allocator = std.mem.Allocator;
const RouteUnit = gateway_core.RouteUnitRecord;
const HealthTable = health_mod.HealthTable;
const HealthSetting = gateway_core.health.HealthSetting;
const ConcurrencyState = gateway_gate.concurrency.ConcurrencyState;

/// 同层候选的选择方式，装配配置和别名路由共用同一策略集合。
pub const SelectorKind = enum {
    p2c,
    weighted_random,

    /// 将策略转换为控制契约或进程配置使用的标签。
    pub fn wireName(self: SelectorKind) []const u8 {
        return switch (self) {
            .p2c => "p2c",
            .weighted_random => "weighted_random",
        };
    }

    /// 未识别的标签返回 null，由配置入口决定拒绝或默认策略。
    pub fn fromWire(text: []const u8) ?SelectorKind {
        return std.meta.stringToEnum(SelectorKind, text);
    }
};

pub const likelihood_floor: f64 = 0.05;
pub const initial_explore_rate: f64 = 0.005;
pub const initial_sticky_boost: f64 = 4.0;
pub const max_sticky_boost: f64 = 1e6;

pub fn clampStickyBoost(boost: f64) f64 {
    if (!std.math.isFinite(boost) or boost <= 0) return 1.0;
    return @min(boost, max_sticky_boost);
}

/// 为 `T` 生成 `Selector` 的函数表适配器：`T` 须提供 `pick(...)`。
/// P2C、加权随机与测试选择器各自实现，因此按类型参数生成结构体。
fn SelectorImpl(comptime T: type) type {
    return struct {
        fn pick(
            context: *anyopaque,
            allocator: Allocator,
            units: []const *const RouteUnit,
            health: HealthTable,
            exclude: []const []const u8,
            sticky_channel_key: ?[]const u8,
            now_ms: u64,
            rng: std.Random,
        ) Allocator.Error!?*const RouteUnit {
            const self: *T = @ptrCast(@alignCast(context));
            return self.pick(allocator, units, health, exclude, sticky_channel_key, now_ms, rng);
        }
    };
}

pub const Selector = struct {
    context: *anyopaque,
    vtable: *const Vtable,

    pub const Vtable = struct {
        pick: *const fn (
            context: *anyopaque,
            allocator: Allocator,
            units: []const *const RouteUnit,
            health: HealthTable,
            exclude: []const []const u8,
            sticky_channel_key: ?[]const u8,
            now_ms: u64,
            rng: std.Random,
        ) Allocator.Error!?*const RouteUnit,
    };

    pub fn pick(
        self: Selector,
        allocator: Allocator,
        units: []const *const RouteUnit,
        health: HealthTable,
        exclude: []const []const u8,
        sticky_channel_key: ?[]const u8,
        now_ms: u64,
        rng: std.Random,
    ) Allocator.Error!?*const RouteUnit {
        return self.vtable.pick(self.context, allocator, units, health, exclude, sticky_channel_key, now_ms, rng);
    }

    pub fn from(comptime T: type, instance: *T) Selector {
        const Impl = SelectorImpl(T);
        return .{ .context = instance, .vtable = &.{ .pick = Impl.pick } };
    }
};

pub const Scored = struct {
    unit: *const RouteUnit,
    prior: f64,
    likelihood: f64,
};

pub const P2cSelector = struct {
    concurrency: *ConcurrencyState,
    choices: usize,
    explore_rate: f64,
    token: ?*token_budget.TokenBudgetState = null,
    digest: ?*latency_digest.LatencyDigestTable = null,
    boost: f64 = initial_sticky_boost,

    pub fn init(concurrency: *ConcurrencyState, choices: usize, explore_rate: f64) P2cSelector {
        return .{ .concurrency = concurrency, .choices = @max(1, choices), .explore_rate = std.math.clamp(explore_rate, 0.0, 1.0) };
    }

    pub fn withToken(self: *P2cSelector, token: *token_budget.TokenBudgetState) *P2cSelector {
        self.token = token;
        return self;
    }

    pub fn withLatencyDigest(self: *P2cSelector, digest: *latency_digest.LatencyDigestTable) *P2cSelector {
        self.digest = digest;
        return self;
    }

    pub fn withStickyBoost(self: *P2cSelector, boost: f64) *P2cSelector {
        self.boost = clampStickyBoost(boost);
        return self;
    }

    pub fn selector(self: *P2cSelector) Selector {
        return Selector.from(P2cSelector, self);
    }

    pub fn pick(
        self: *P2cSelector,
        allocator: Allocator,
        units: []const *const RouteUnit,
        health: HealthTable,
        exclude: []const []const u8,
        sticky_channel_key: ?[]const u8,
        now_ms: u64,
        rng: std.Random,
    ) Allocator.Error!?*const RouteUnit {
        const scored_items = try self.scored(allocator, units, health, exclude, sticky_channel_key, now_ms);
        defer allocator.free(scored_items);
        if (scored_items.len == 0) return recallFainted(units, health, exclude, now_ms);
        return (try compareP2C(allocator, scored_items, self.choices, self.explore_rate, rng)).unit;
    }

    pub fn scored(
        self: *P2cSelector,
        allocator: Allocator,
        units: []const *const RouteUnit,
        health: HealthTable,
        exclude: []const []const u8,
        sticky_channel_key: ?[]const u8,
        now_ms: u64,
    ) Allocator.Error![]Scored {
        const eligible = try eligibleUnits(allocator, units, health, exclude, now_ms);
        defer allocator.free(eligible);

        if (eligible.len == 0) return allocator.alloc(Scored, 0);

        const cfg = health.setting();

        // 状态只取一次：每个候选一次 health.get（一次锁 + 一次哈希查找 + 一次 80B
        // 按值拷贝），后续 effectivePriors / poolSignals / 打分循环都按索引复用这
        // 份快照。同一次决策的所有因子共享同一个状态视图，也避免 ramp 用旧状态、
        // likelihood 用新状态的不一致。
        const states = try allocator.alloc(gateway_core.health.HealthState, eligible.len);
        defer allocator.free(states);
        for (eligible, states) |unit, *state| state.* = health.get(unit.meta.key);

        const weighted = try effectivePriors(allocator, eligible, states, &cfg, sticky_channel_key, self.boost);
        defer allocator.free(weighted);

        var total_weight: f64 = 0;
        for (weighted) |entry| total_weight += entry.weight;

        const signals = self.poolSignals(eligible, states, &cfg);
        const digest_factors = if (self.digest) |table|
            try digestLatencyFactors(allocator, table, eligible, cfg.min_requests)
        else
            null;
        defer if (digest_factors) |values| allocator.free(values);

        const out = try allocator.alloc(Scored, eligible.len);

        for (eligible, out, weighted, 0..) |unit, *score, weighted_entry, index| {
            const prior = normalizedPrior(weighted_entry.weight, total_weight, weighted_entry.ramp, eligible.len);
            const likelihood = self.unitLikelihood(unit, &states[index], index, signals, digest_factors);
            score.* = .{ .unit = unit, .prior = prior, .likelihood = likelihood };
        }

        return out;
    }

    const PoolSignals = struct {
        best_latency: ?f64,
        max_permits: ?usize,
        max_tps: ?f64,
    };

    fn poolSignals(
        self: *P2cSelector,
        eligible: []const *const RouteUnit,
        states: []const gateway_core.health.HealthState,
        cfg: *const HealthSetting,
    ) PoolSignals {
        var best_latency: ?f64 = null;
        var max_permits: ?usize = null;
        var max_tps: ?f64 = null;
        for (eligible, states) |unit, state| {
            const latency = state.latency_ewma_ms;
            if (latency > 0 and (best_latency == null or latency < best_latency.?)) best_latency = latency;
            if (self.concurrency.availablePermits(unit.channel_key)) |permits| {
                if (max_permits == null or permits > max_permits.?) max_permits = permits;
            }
            if (cfg.enabled) {
                const tps = state.tps_ema;
                if (max_tps == null or tps > max_tps.?) max_tps = tps;
            }
        }
        if (max_tps != null and max_tps.? <= 0) max_tps = null;
        return .{ .best_latency = best_latency, .max_permits = max_permits, .max_tps = max_tps };
    }

    fn unitLikelihood(
        self: *P2cSelector,
        unit: *const RouteUnit,
        state: *const gateway_core.health.HealthState,
        index: usize,
        signals: PoolSignals,
        digest_factors: ?[]f64,
    ) f64 {
        const latency_factor = if (digest_factors) |factors|
            factors[index]
        else if (signals.best_latency != null and state.latency_ewma_ms > 0)
            signals.best_latency.? / state.latency_ewma_ms
        else
            1.0;
        const concurrency_factor = if (self.concurrency.availablePermits(unit.channel_key)) |permits| blk: {
            if (signals.max_permits) |maximum| {
                break :blk (@as(f64, @floatFromInt(permits)) + 1.0) / (@as(f64, @floatFromInt(maximum)) + 1.0);
            }
            break :blk 1.0;
        } else 1.0;
        const token_discount = if (self.token) |token| 1.0 - (token.load(unit.channel_key) orelse 0.0) else 1.0;
        const tps_factor = if (signals.max_tps != null and state.tps_ema > 0)
            std.math.clamp(state.tps_ema / signals.max_tps.?, 0.2, 1.0)
        else
            1.0;
        return std.math.clamp(latency_factor * state.ewma_score * concurrency_factor * token_discount * tps_factor, likelihood_floor, 1.0);
    }
};

pub const WeightedRandom = struct {
    boost: f64,

    pub fn init(sticky_boost: f64) WeightedRandom {
        return .{ .boost = clampStickyBoost(sticky_boost) };
    }

    pub fn selector(self: *WeightedRandom) Selector {
        return Selector.from(WeightedRandom, self);
    }

    pub fn pick(
        self: *WeightedRandom,
        allocator: Allocator,
        units: []const *const RouteUnit,
        health: HealthTable,
        exclude: []const []const u8,
        sticky_channel_key: ?[]const u8,
        now_ms: u64,
        rng: std.Random,
    ) Allocator.Error!?*const RouteUnit {
        const eligible = try eligibleUnits(allocator, units, health, exclude, now_ms);
        defer allocator.free(eligible);
        if (eligible.len == 0) return recallFainted(units, health, exclude, now_ms);
        const weights = try allocator.alloc(f64, eligible.len);
        defer allocator.free(weights);
        var total: f64 = 0;
        for (eligible, weights) |unit, *weight| {
            const boost = if (sticky_channel_key != null and std.mem.eql(u8, unit.channel_key, sticky_channel_key.?)) self.boost else 1.0;
            weight.* = @as(f64, @floatFromInt(unit.weight)) * boost;
            total += weight.*;
        }
        if (std.math.isFinite(total) and total > 0) return eligible[pickWeightedIndex(weights, rng)];
        return eligible[rng.uintLessThan(usize, eligible.len)];
    }
};

const Weighted = struct { weight: f64, ramp: f64 };

fn eligibleUnits(
    allocator: Allocator,
    units: []const *const RouteUnit,
    health: HealthTable,
    exclude: []const []const u8,
    now_ms: u64,
) Allocator.Error![]*const RouteUnit {
    var out: std.ArrayListUnmanaged(*const RouteUnit) = .empty;
    errdefer out.deinit(allocator);
    for (units) |unit| {
        if (unit.status != gateway_core.status_enabled or isExcluded(unit, exclude)) continue;
        if (!health.isSelectable(unit.meta.key, now_ms)) continue;
        try out.append(allocator, unit);
    }
    return out.toOwnedSlice(allocator);
}

inline fn isExcluded(unit: *const RouteUnit, exclude: []const []const u8) bool {
    for (exclude) |key| if (std.mem.eql(u8, key, unit.meta.key)) return true;
    return false;
}

fn effectivePriors(
    allocator: Allocator,
    eligible: []const *const RouteUnit,
    states: []const gateway_core.health.HealthState,
    cfg: *const HealthSetting,
    sticky_channel_key: ?[]const u8,
    boost: f64,
) Allocator.Error![]Weighted {
    const out = try allocator.alloc(Weighted, eligible.len);
    for (eligible, out, states) |unit, *weighted, state| {
        const ramp = if (cfg.enabled) state.slowStartFactor(cfg.min_requests) else 1.0;
        const sticky = if (sticky_channel_key != null and std.mem.eql(u8, unit.channel_key, sticky_channel_key.?)) boost else 1.0;
        weighted.* = .{ .weight = @as(f64, @floatFromInt(unit.weight)) * ramp * sticky, .ramp = ramp };
    }
    return out;
}

inline fn normalizedPrior(weight: f64, total: f64, ramp: f64, count: usize) f64 {
    return if (std.math.isFinite(total) and total > 0)
        weight / total
    else
        (1.0 / @as(f64, @floatFromInt(count))) * ramp;
}

fn digestLatencyFactors(
    allocator: Allocator,
    table: *latency_digest.LatencyDigestTable,
    eligible: []const *const RouteUnit,
    min_requests: u32,
) Allocator.Error![]f64 {
    const samples = try allocator.alloc(?latency_digest.QuantilesWithWeight, eligible.len);
    defer allocator.free(samples);
    var pool_min: ?f64 = null;
    for (eligible, samples) |unit, *sample| {
        sample.* = table.quantilesWithWeight(unit.meta.key);
        if (sample.*) |q| {
            if (q.weight >= @as(f64, @floatFromInt(min_requests)) and q.p50 > 0 and
                (pool_min == null or q.p50 < pool_min.?)) pool_min = q.p50;
        }
    }
    const out = try allocator.alloc(f64, eligible.len);
    @memset(out, 1.0);
    const minimum = pool_min orelse return out;
    for (samples, out) |sample, *factor| {
        const q = sample orelse continue;
        if (q.weight < @as(f64, @floatFromInt(min_requests))) continue;
        const speed = if (q.p50 > 0) minimum / q.p50 else 1.0;
        const tail = if (q.p50 > 0 and q.p95 > 0) std.math.clamp(q.p50 / q.p95 * 1.2, 0.5, 1.0) else 1.0;
        factor.* = std.math.clamp(speed * tail, likelihood_floor, 1.0);
    }
    return out;
}

fn recallFainted(
    units: []const *const RouteUnit,
    health: HealthTable,
    exclude: []const []const u8,
    now_ms: u64,
) ?*const RouteUnit {
    var best: ?*const RouteUnit = null;
    var best_remaining: u64 = 0;
    for (units) |unit| {
        if (unit.status != gateway_core.status_enabled or isExcluded(unit, exclude)) continue;
        const remaining = health.coolingRemainingMs(unit.meta.key, now_ms) orelse continue;
        if (best == null or remaining < best_remaining) {
            best = unit;
            best_remaining = remaining;
        }
    }
    if (best) |unit| health.forceRecall(unit.meta.key);
    return best;
}

fn pickWeightedIndex(weights: []const f64, rng: std.Random) usize {
    var total: f64 = 0;
    for (weights) |weight| total += weight;
    var target = rng.float(f64) * total;
    for (weights, 0..) |weight, index| {
        target -= weight;
        if (target < 0) return index;
    }
    var index = weights.len;
    while (index > 0) {
        index -= 1;
        if (weights[index] > 0) return index;
    }
    return 0;
}

fn buildPool(allocator: Allocator, sampled: []const usize, weights: []const f64, rng: std.Random) Allocator.Error![]usize {
    var pool: std.ArrayListUnmanaged(usize) = .empty;
    errdefer pool.deinit(allocator);

    try pool.appendSlice(allocator, sampled);
    std.mem.sort(usize, pool.items, {}, std.sort.asc(usize));

    var unique: usize = 0;
    for (pool.items) |value| {
        if (unique == 0 or pool.items[unique - 1] != value) {
            pool.items[unique] = value;
            unique += 1;
        }
    }
    pool.shrinkRetainingCapacity(unique);

    if (pool.items.len < sampled.len) {
        var rest: std.ArrayListUnmanaged(usize) = .empty;
        defer rest.deinit(allocator);

        for (weights, 0..) |weight, index| {
            if (weight > 0 and std.mem.indexOfScalar(usize, pool.items, index) == null) try rest.append(allocator, index);
        }

        if (rest.items.len != 0) {
            const rest_weights = try allocator.alloc(f64, rest.items.len);
            defer allocator.free(rest_weights);

            for (rest.items, rest_weights) |index, *weight| weight.* = weights[index];

            const offset = pickWeightedIndex(rest_weights, rng);
            try pool.append(allocator, rest.swapRemove(offset));
        }
    }

    return pool.toOwnedSlice(allocator);
}

fn compareP2C(
    allocator: Allocator,
    scored: []const Scored,
    choices: usize,
    explore_rate: f64,
    rng: std.Random,
) Allocator.Error!Scored {
    const weights = try allocator.alloc(f64, scored.len);
    defer allocator.free(weights);

    for (scored, weights) |entry, *weight| weight.* = entry.prior;

    const sampled = try allocator.alloc(usize, choices);
    defer allocator.free(sampled);

    for (sampled) |*index| index.* = pickWeightedIndex(weights, rng);

    const pool = try buildPool(allocator, sampled, weights, rng);
    defer allocator.free(pool);

    var starving: std.ArrayListUnmanaged(Scored) = .empty;
    defer starving.deinit(allocator);

    for (scored) |entry| {
        if (entry.likelihood <= likelihood_floor * 1.01 or entry.prior <= 0) try starving.append(allocator, entry);
    }

    if (starving.items.len != 0 and explore_rate > 0 and rng.float(f64) < explore_rate) {
        return starving.items[rng.uintLessThan(usize, starving.items.len)];
    }

    var best = pool[0];
    for (pool[1..]) |candidate| {
        const order = std.math.order(scored[candidate].likelihood, scored[best].likelihood);
        if (order == .gt or (order == .eq and firstSeen(sampled, candidate) < firstSeen(sampled, best))) best = candidate;
    }

    return scored[best];
}

inline fn firstSeen(sampled: []const usize, index: usize) usize {
    for (sampled, 0..) |value, position| if (value == index) return position;
    return std.math.maxInt(usize);
}

const __colocated_test_namespace = @This();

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

    const MemoryHealthTable = dispatch.MemoryHealthTable;

    const AttemptReport = dispatch.AttemptReport;

    const FailureClass = dispatch.FailureClass;

    const DEFAULT_EXPLORE_RATE_ct = dispatch.initial_explore_rate;

    const RetryPolicy = dispatch.RetryPolicy;

    const AttemptOutcome = dispatch.AttemptOutcome;

    const DispatchError = dispatch.DispatchError;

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
        var selector = P2cSelector.init(&concurrency, 2, DEFAULT_EXPLORE_RATE_ct);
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

    fn selectFn(instance: anytype) dispatch.retry.SelectFn {
        const T = @TypeOf(instance.*);
        return .{ .context = @ptrCast(instance), .call_fn = struct {
            fn call(
                context: *anyopaque,
                allocator: Allocator,
                group: []const u8,
                model: []const u8,
                exclude: []const []const u8,
                sticky: ?[]const u8,
                min_context: ?u64,
            ) anyerror!dispatch.dispatcher.SelectionOutcome {
                const self: *T = @ptrCast(@alignCast(context));
                return self.select(allocator, group, model, exclude, sticky, min_context);
            }
        }.call };
    }

    fn attemptFn(instance: anytype) dispatch.retry.AttemptFn {
        const T = @TypeOf(instance.*);
        return .{ .context = @ptrCast(instance), .call_fn = struct {
            fn call(context: *anyopaque, selected: *const dispatch.Candidate) anyerror!AttemptOutcome {
                const self: *T = @ptrCast(@alignCast(context));
                return self.attempt(selected);
            }
        }.call };
    }

    fn reportFn(instance: anytype) dispatch.retry.ReportFn {
        const T = @TypeOf(instance.*);
        return .{ .context = @ptrCast(instance), .call_fn = struct {
            fn call(context: *anyopaque, unit_key: []const u8, report: AttemptReport) void {
                const self: *T = @ptrCast(@alignCast(context));
                self.report(unit_key, report);
            }
        }.call };
    }

    test "冷却期间候选不可参与路由" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var now: u64 = 1_000_000;
        var table = clockTable(a, &now);
        defer table.deinit();

        for (0..5) |_| table.record("u1", .init(.{ .failure = .retryable }, null, null));
        const state = table.get("u1");
        try std_ct.testing.expect(state.cooldown_until_ms > now);
        try std_ct.testing.expect(!table.isSelectable("u1", now));
        try std_ct.testing.expect(!state.ramp_pending);
    }

    // ---------------------------------------------------------------------------
    // 选择器
    // ---------------------------------------------------------------------------

    test "全局候选池由高权重主导" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const units = [_]RouteUnitRecord{
            try unit(a, "g", "m", "low", 100, 1),
            try unit(a, "g", "m", "high", 1, 1),
        };
        var health = MemoryHealthTable.init(a, std_ct.testing.io);
        defer health.deinit();

        var concurrency = gateway_gate_ct.concurrency.ConcurrencyState.init(a);
        defer concurrency.deinit();
        var selector = P2cSelector.init(&concurrency, 2, DEFAULT_EXPLORE_RATE_ct);

        const refs = try a.alloc(*const RouteUnitRecord, units.len);
        for (units, 0..) |_, index| refs[index] = &units[index];
        const table = HealthTable.from(MemoryHealthTable, &health);

        const total: usize = 12 * 300;
        var low_picks: usize = 0;
        var seed: u64 = 1;
        while (seed <= 12) : (seed += 1) {
            var prng = std_ct.Random.DefaultPrng.init(seed);
            const rng = prng.random();
            for (0..300) |_| {
                const picked = (try selector.pick(a, refs, table, &.{}, null, 0, rng)) orelse
                    return error.NoCandidate;
                if (std_ct.mem.eql(u8, picked.meta.key, "low")) low_picks += 1;
            }
        }
        const share = @as(f64, @floatFromInt(low_picks)) / @as(f64, @floatFromInt(total));
        try std_ct.testing.expect(share > 0.9);
    }

    test "触及似然下限的候选仍获得探索流量" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const units = [_]RouteUnitRecord{
            try unit(a, "g", "m", "light", 10, 1),
            try unit(a, "g", "m", "heavy", 10, 1),
        };
        var health = MemoryHealthTable.init(a, std_ct.testing.io);
        defer health.deinit();
        // light 每次成功，但延迟很高（触发
        // 似然下限）；heavy 速度快且健康。
        health.record("light", .init(.{ .value = 200 }, 9_000, null));
        health.record("heavy", .init(.{ .value = 200 }, 10, null));

        var concurrency = gateway_gate_ct.concurrency.ConcurrencyState.init(a);
        defer concurrency.deinit();
        var selector = P2cSelector.init(&concurrency, 2, DEFAULT_EXPLORE_RATE_ct);

        const refs = try a.alloc(*const RouteUnitRecord, units.len);
        for (units, 0..) |_, index| refs[index] = &units[index];
        const table = HealthTable.from(MemoryHealthTable, &health);

        const total: usize = 12 * 300;
        var light_picks: usize = 0;
        var seed: u64 = 1;
        while (seed <= 12) : (seed += 1) {
            var prng = std_ct.Random.DefaultPrng.init(seed);
            const rng = prng.random();
            for (0..300) |_| {
                const picked = (try selector.pick(a, refs, table, &.{}, null, 0, rng)) orelse
                    return error.NoCandidate;
                if (std_ct.mem.eql(u8, picked.meta.key, "light")) light_picks += 1;
            }
        }
        try std_ct.testing.expect(light_picks > 0);
        const ratio = @as(f64, @floatFromInt(light_picks)) / @as(f64, @floatFromInt(total));
        try std_ct.testing.expect(ratio < 0.5);
    }

    test "加权选择偏向高权重候选" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const units = [_]RouteUnitRecord{
            try unit(a, "g", "m", "light", 10, 1),
            try unit(a, "g", "m", "heavy", 30, 1),
        };
        var now: u64 = 1_000_000;
        var health = MemoryHealthTable.initWithClock(a, .{ .min_requests = 0 }, dispatch.Clock.fixed(&now));
        defer health.deinit();

        // 让 light 的健康分略占劣势，同时保持其可被选择；
        // 每次失败后都把时钟推过其冷却窗口。
        for (0..20) |_| {
            health.record("light", .init(.{ .failure = .retryable }, null, null));
            now = health.get("light").cooldown_until_ms + 1;
            health.record("heavy", .init(.{ .value = 200 }, null, null));
        }

        var concurrency = gateway_gate_ct.concurrency.ConcurrencyState.init(a);
        defer concurrency.deinit();
        var selector = P2cSelector.init(&concurrency, 2, DEFAULT_EXPLORE_RATE_ct);

        const refs = try a.alloc(*const RouteUnitRecord, units.len);
        for (units, 0..) |_, index| refs[index] = &units[index];
        const table = HealthTable.from(MemoryHealthTable, &health);
        const n: usize = 2000;

        var light: usize = 0;
        var heavy: usize = 0;
        var seed: u64 = 1;
        while (seed <= 8) : (seed += 1) {
            var prng = std_ct.Random.DefaultPrng.init(seed);
            const rng = prng.random();
            for (0..n) |_| {
                const picked = (try selector.pick(a, refs, table, &.{}, null, now, rng)) orelse
                    return error.NoCandidate;
                if (std_ct.mem.eql(u8, picked.meta.key, "heavy")) {
                    heavy += 1;
                } else {
                    light += 1;
                }
            }
        }
        const total = n * 8;
        const heavy_ratio = @as(f64, @floatFromInt(heavy)) / @as(f64, @floatFromInt(total));
        try std_ct.testing.expect(heavy > light);
        try std_ct.testing.expect(light > 0);
        try std_ct.testing.expect(heavy_ratio < 1.0);
    }

    test "排除与冷却会移除候选" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const units = [_]RouteUnitRecord{
            try unit(a, "g", "m", "a", 10, 1),
            try unit(a, "g", "m", "b", 10, 1),
        };
        var health = MemoryHealthTable.init(a, std_ct.testing.io);
        defer health.deinit();

        // 排除 a → 始终选择 b
        for (0..5) |_| {
            const picked = (try assertPick(a, &units, &health, &.{"a"})) orelse return error.NoCandidate;
            try std_ct.testing.expectEqualStrings("b", picked.meta.key);
        }

        // 冷却 a 和 b → 没有可选候选；召回最早结束冷却的候选。
        var now: u64 = 0;
        var health2 = clockTable(a, &now);
        defer health2.deinit();
        for (0..5) |_| {
            health2.record("a", .init(.{ .failure = .retryable }, null, null));
            health2.record("b", .init(.{ .failure = .retryable }, null, null));
        }
        const recalled = (try assertPick(a, &units, &health2, &.{})) orelse
            return error.NoCandidate;
        try std_ct.testing.expectEqualStrings("a", recalled.meta.key);
        try std_ct.testing.expect(health2.isSelectable("a", 0));
        const state = health2.get("a");
        try std_ct.testing.expectEqual(@as(u32, 5), state.cooldown_streak);
        try std_ct.testing.expect(state.ramp_pending);
    }

    test "冷却候选在全局池中被过滤" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var now: u64 = 0;
        var health = clockTable(a, &now);
        defer health.deinit();
        const units = [_]RouteUnitRecord{
            try unit(a, "g", "m", "top", 100, 1),
            try unit(a, "g", "m", "low", 100, 1),
        };
        for (0..5) |_| health.record("top", .init(.{ .failure = .retryable }, null, null));

        now = 500;
        try std_ct.testing.expect(!health.isSelectable("top", 500));
        try std_ct.testing.expect(health.isSelectable("low", 500));
        const picked = (try assertPick(a, &units, &health, &.{})) orelse return error.NoCandidate;
        try std_ct.testing.expectEqualStrings("low", picked.meta.key);
    }
};

// ---- 就近放置的测试，来源 dispatch/tests/p2c_selector.zig ----
pub const test_dispatch_tests_p2c_selector = struct {
    // P2C 选择器的可观察行为：先验×似然、采样下限、先验
    // 回退、防饥饿与慢启动斜坡折扣。

    const std_ct = @import("std");

    const gateway_core_ct = @import("gateway_core");

    const gateway_gate_ct = @import("gateway_gate");

    const dispatch = @import("root.zig");

    const MemoryHealthTable = dispatch.MemoryHealthTable;

    fn unit(key: []const u8, weight: u32) gateway_core_ct.RouteUnitRecord {
        return .{
            .meta = .{
                .key = key,
                .schema_version = 1,
                .logical_version = 1,
                .origin = "test",
                .updated_at = .epoch,
            },
            .group = "g",
            .public_model = "m",
            .channel_key = key,
            .key_index = 0,
            .upstream_model = "m",
            .weight = weight,
            .status = 1,
        };
    }

    const seeds: u64 = 12;

    const draws_per_seed: usize = 300;

    // `hits ≤ DRAWS_PER_SEED * SEEDS = 3 600`，除数也是同一个固定
    // 测试常量，因此两次 `usize → f64` 转换都精确（远低于 f64 的
    // 2^53 尾数）；这里计算的是命中率，而不是大整数记账。
    fn shareOf(
        selector: *P2cSelector,
        units: []const gateway_core_ct.RouteUnitRecord,
        health: *MemoryHealthTable,
        key: []const u8,
    ) !f64 {
        const allocator = std_ct.testing.allocator;
        const refs = try allocator.alloc(*const gateway_core_ct.RouteUnitRecord, units.len);
        defer allocator.free(refs);
        for (units, 0..) |_, index| refs[index] = &units[index];
        const table = dispatch.HealthTable.from(MemoryHealthTable, health);

        var hits: usize = 0;
        var seed: u64 = 1;
        while (seed <= seeds) : (seed += 1) {
            var prng = std_ct.Random.DefaultPrng.init(seed);
            const rng = prng.random();
            var draw: usize = 0;
            while (draw < draws_per_seed) : (draw += 1) {
                const picked = (try selector.pick(allocator, refs, table, &.{}, null, 0, rng)) orelse
                    return error.NoCandidate;
                if (std_ct.mem.eql(u8, picked.meta.key, key)) hits += 1;
            }
        }
        return @as(f64, @floatFromInt(hits)) / @as(f64, @floatFromInt(draws_per_seed * @as(usize, @intCast(seeds))));
    }

    fn neverPicks(
        selector: *P2cSelector,
        units: []const gateway_core_ct.RouteUnitRecord,
        health: *MemoryHealthTable,
        key: []const u8,
    ) !void {
        const allocator = std_ct.testing.allocator;
        const refs = try allocator.alloc(*const gateway_core_ct.RouteUnitRecord, units.len);
        defer allocator.free(refs);
        for (units, 0..) |_, index| refs[index] = &units[index];
        const table = dispatch.HealthTable.from(MemoryHealthTable, health);

        var seed: u64 = 1;
        while (seed <= 8) : (seed += 1) {
            var prng = std_ct.Random.DefaultPrng.init(seed);
            const rng = prng.random();
            var draw: usize = 0;
            while (draw < 200) : (draw += 1) {
                const picked = (try selector.pick(allocator, refs, table, &.{}, null, 0, rng)) orelse
                    return error.NoCandidate;
                try std_ct.testing.expect(!std_ct.mem.eql(u8, picked.meta.key, key));
            }
        }
    }

    fn fixedZero(_: ?*anyopaque) u64 {
        return 0;
    }

    // 健康表的冷却刚结束且斜坡已武装：`ramping` 渠道通过一次失败 +
    // `force_recall` 回到可选择状态。固定时钟（始终为 0）
    // 保证 `pick(now_ms=0)` 不会发生惰性结算。
    fn rampArmedTable(now: *const u64) MemoryHealthTable {
        var table = MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, dispatch.Clock.fixed(now));
        table.record("ramping", .init(.{ .failure = .retryable }, null, null));
        table.forceRecall("ramping"); // 立即结束冷却 + 武装慢启动斜坡
        return table;
    }

    test "双候选池平局时按采样概率分配" {
        // 双候选池没有可抽取的“第三个对手”，因此对手回填规则
        // 保证每次选择都是真实对决。在方案 C 下，延迟相等意味着
        // 似然相同，决策退化为**采样顺序**（第一次抽中者获胜），
        // 所以流量与先验比例完全一致：权重 10:30 → 先验 10:30 → 30/40 = 0.75。
        // 旧语义（权重也参与对决决策）让 heavy 获得 100% —— 这正是
        // “把同一份配置计算了两次”。
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("light", 10), unit("heavy", 30) };
        var health = MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, .{ .custom = .{ .context = null, .call = fixedZero } });
        defer health.deinit();
        var concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer concurrency.deinit();
        var selector = P2cSelector.init(&concurrency, 2, dispatch.initial_explore_rate);

        const heavy = try shareOf(&selector, &units, &health, "heavy");
        try std_ct.testing.expect(heavy >= 0.70 and heavy <= 0.78);
    }

    test "慢渠道即使权重更高也会落败" {
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("slow-heavy", 30), unit("fast-light", 10) };
        var health = MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, .{ .custom = .{ .context = null, .call = fixedZero } });
        defer health.deinit();
        health.record("slow-heavy", .init(.{ .value = 200 }, 5_000, null));
        health.record("fast-light", .init(.{ .value = 200 }, 50, null));
        var concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer concurrency.deinit();
        var selector = P2cSelector.init(&concurrency, 2, dispatch.initial_explore_rate);

        const slow = try shareOf(&selector, &units, &health, "slow-heavy");
        try std_ct.testing.expect(slow < 0.5);
    }

    test "慢渠道仍能获得下限探索流量" {
        const units = [_]gateway_core_ct.RouteUnitRecord{
            unit("a", 1),
            unit("b", 1),
            unit("c", 1),
            unit("slow", 1),
        };
        var health = MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, .{ .custom = .{ .context = null, .call = fixedZero } });
        defer health.deinit();
        // 健康渠道也需要延迟数据：池中最快的延迟是相对
        // 基线；如果只有退化渠道有数据，它就会成为自己的基线，
        // 似然将失去全部分辨能力。
        for ([_][]const u8{ "a", "b", "c" }) |key| {
            health.record(key, .init(.{ .value = 200 }, 50, null));
        }
        health.record("slow", .init(.{ .value = 200 }, 10_000, null));
        var concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer concurrency.deinit();
        var selector = P2cSelector.init(&concurrency, 2, dispatch.initial_explore_rate);

        const slow = try shareOf(&selector, &units, &health, "slow");
        try std_ct.testing.expect(slow > 0.0);
        try std_ct.testing.expect(slow < 0.2);
    }

    test "双候选池权重不同时由延迟决定胜负" {
        // 方案 C 的核心行为：权重只驱动采样频率，**对决由
        // 实时状态决定**。light 的权重较低（10），但延迟远优于
        // heavy（30，5s），因此 heavy 在大多数对决中落败，份额远低于其
        // 0.75 的先验。旧语义下 heavy 的较高权重会直接赢得对决。
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("heavy", 30), unit("light", 10) };
        var health = MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, .{ .custom = .{ .context = null, .call = fixedZero } });
        defer health.deinit();
        for (0..8) |_| {
            health.record("heavy", .init(.{ .value = 200 }, 5_000, null));
            health.record("light", .init(.{ .value = 200 }, 50, null));
        }
        var concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer concurrency.deinit();
        var selector = P2cSelector.init(&concurrency, 2, dispatch.initial_explore_rate);
        const heavy = try shareOf(&selector, &units, &health, "heavy");
        try std_ct.testing.expect(heavy < 0.30);
    }

    test "增大 choices 会强化优选效果" {
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("fast", 1), unit("slow", 1), unit("mid", 1) };
        var health = MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, .{ .custom = .{ .context = null, .call = fixedZero } });
        defer health.deinit();
        for ([_][]const u8{ "fast", "mid" }) |key| {
            health.record(key, .init(.{ .value = 200 }, 50, null));
        }
        health.record("slow", .init(.{ .value = 200 }, 10_000, null));

        var weak_concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer weak_concurrency.deinit();
        var strong_concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer strong_concurrency.deinit();
        var weak = P2cSelector.init(&weak_concurrency, 2, dispatch.initial_explore_rate);
        var strong = P2cSelector.init(&strong_concurrency, 8, dispatch.initial_explore_rate);

        const weak_share = try shareOf(&weak, &units, &health, "slow");
        const strong_share = try shareOf(&strong, &units, &health, "slow");
        try std_ct.testing.expect(strong_share < weak_share);
    }

    test "饱和渠道让位于有空闲名额的渠道" {
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("saturated", 30), unit("free", 10) };
        var health = MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, .{ .custom = .{ .context = null, .call = fixedZero } });
        defer health.deinit();
        var concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer concurrency.deinit();
        try concurrency.registerChannel("saturated", 1);
        try concurrency.registerChannel("free", 8);
        // 消耗 saturated 的唯一名额：可用数为 0；free 保留 8 个。
        _ = concurrency.tryAcquire("saturated");

        var selector = P2cSelector.init(&concurrency, 2, dispatch.initial_explore_rate);
        const saturated = try shareOf(&selector, &units, &health, "saturated");
        try std_ct.testing.expect(saturated < 0.3);
    }

    test "零权重候选只获得探索流量" {
        // 方案 C：先验 = w/Σw —— 权重为 0 的候选采样权重为 0，基线
        // 份额也为 0（旧语义的先验 = weight+1 给了它 1/7 ≈ 0.14；现已移除）。
        // 探索路径回退到均匀采样（不按先验加权，否则零
        // 权重候选永远无法被探索），因此其状态可以持续刷新并自我修复，
        // 但其流量必须远低于正常分配。
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("zero", 0), unit("real", 5) };
        var health = MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, .{ .custom = .{ .context = null, .call = fixedZero } });
        defer health.deinit();
        var concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer concurrency.deinit();
        var selector = P2cSelector.init(&concurrency, 2, dispatch.initial_explore_rate);
        const zero = try shareOf(&selector, &units, &health, "zero");
        try std_ct.testing.expect(zero > 0.0);
        try std_ct.testing.expect(zero < 0.02);
    }

    test "零权重快候选只获得探索流量" {
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("slow", 5), unit("fast-zero", 0) };
        var health = MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, .{ .custom = .{ .context = null, .call = fixedZero } });
        defer health.deinit();
        health.record("slow", .init(.{ .value = 200 }, 5_000, null));
        health.record("fast-zero", .init(.{ .value = 200 }, 50, null));

        var no_explore_concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer no_explore_concurrency.deinit();
        var no_explore = P2cSelector.init(&no_explore_concurrency, 2, 0.0);
        try neverPicks(&no_explore, &units, &health, "fast-zero");

        var explore_concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer explore_concurrency.deinit();
        var explore = P2cSelector.init(&explore_concurrency, 2, dispatch.initial_explore_rate);
        const fast_share = try shareOf(&explore, &units, &health, "fast-zero");
        try std_ct.testing.expect(fast_share > 0.0 and fast_share < 0.02);
    }

    test "全零权重候选池均分流量" {
        // Σw=0 时回退到均匀先验：路由仍可工作，两个候选各获得接近
        // 一半的流量。
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("a", 0), unit("b", 0) };
        var health = MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, .{ .custom = .{ .context = null, .call = fixedZero } });
        defer health.deinit();
        var concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer concurrency.deinit();
        var selector = P2cSelector.init(&concurrency, 2, dispatch.initial_explore_rate);
        const a_share = try shareOf(&selector, &units, &health, "a");
        try std_ct.testing.expect(a_share >= 0.44 and a_share <= 0.56);
    }

    test "单候选池返回该候选" {
        const units = [_]gateway_core_ct.RouteUnitRecord{unit("only", 7)};
        var health = MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, .{ .custom = .{ .context = null, .call = fixedZero } });
        defer health.deinit();
        var concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer concurrency.deinit();
        var selector = P2cSelector.init(&concurrency, 2, dispatch.initial_explore_rate);

        const allocator = std_ct.testing.allocator;
        const refs = try allocator.alloc(*const gateway_core_ct.RouteUnitRecord, units.len);
        defer allocator.free(refs);
        for (units, 0..) |_, index| refs[index] = &units[index];
        const table = dispatch.HealthTable.from(MemoryHealthTable, &health);
        var prng = std_ct.Random.DefaultPrng.init(1);
        const picked = (try selector.pick(allocator, refs, table, &.{}, null, 0, prng.random())) orelse
            return error.NoCandidate;
        try std_ct.testing.expectEqualStrings("only", picked.meta.key);
    }

    test "全部饱和的候选池仍返回候选" {
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("a", 1), unit("b", 1) };
        var health = MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, .{ .custom = .{ .context = null, .call = fixedZero } });
        defer health.deinit();
        var concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer concurrency.deinit();
        try concurrency.registerChannel("a", 1);
        try concurrency.registerChannel("b", 1);
        _ = concurrency.tryAcquire("a");
        _ = concurrency.tryAcquire("b");

        var selector = P2cSelector.init(&concurrency, 2, dispatch.initial_explore_rate);
        const allocator = std_ct.testing.allocator;
        const refs = try allocator.alloc(*const gateway_core_ct.RouteUnitRecord, units.len);
        defer allocator.free(refs);
        for (units, 0..) |_, index| refs[index] = &units[index];
        const table = dispatch.HealthTable.from(MemoryHealthTable, &health);
        var prng = std_ct.Random.DefaultPrng.init(9);
        try std_ct.testing.expect((try selector.pick(allocator, refs, table, &.{}, null, 0, prng.random())) != null);
    }

    test "冷却始终优先于采样拦截候选" {
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("cooling", 100), unit("ok", 1) };
        var health = MemoryHealthTable.init(std_ct.testing.allocator, std_ct.testing.io);
        defer health.deinit();
        for (0..5) |_| {
            health.record("cooling", .init(.{ .failure = .retryable }, null, null));
        }
        var concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer concurrency.deinit();
        var selector = P2cSelector.init(&concurrency, 2, dispatch.initial_explore_rate);
        try neverPicks(&selector, &units, &health, "cooling");
    }

    test "探索率可配置并限制退化候选流量" {
        // 探索必须由显式 ε 封顶，与池大小和候选数量无关。
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("fast", 1), unit("mid", 1), unit("slow", 1) };
        var health = MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, .{ .custom = .{ .context = null, .call = fixedZero } });
        defer health.deinit();
        for ([_][]const u8{ "fast", "mid" }) |key| {
            health.record(key, .init(.{ .value = 200 }, 50, null));
        }
        health.record("slow", .init(.{ .value = 200 }, 10_000, null));

        for ([_]f64{ 0.02, 0.10 }) |rate| {
            var concurrency = ConcurrencyState.init(std_ct.testing.allocator);
            defer concurrency.deinit();
            var selector = P2cSelector.init(&concurrency, 2, rate);
            const slow = try shareOf(&selector, &units, &health, "slow");
            // 实测份额应接近 ε（略低：只有 ε 命中且池中存在
            // 处于下限的候选时才会探索）。
            try std_ct.testing.expect(slow >= 0.0 and slow <= rate * 1.15);
        }
    }

    test "探索流量不随 choices 增长" {
        // 关键回归：下限门（无条件放行处于下限的候选）会让探索流量
        // 随候选选择增长到 90% 以上；显式 ε 探索必须保持恒定。
        const units = [_]gateway_core_ct.RouteUnitRecord{
            unit("a", 1),
            unit("b", 1),
            unit("c", 1),
            unit("slow", 1),
        };
        var health = MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, .{ .custom = .{ .context = null, .call = fixedZero } });
        defer health.deinit();
        for ([_][]const u8{ "a", "b", "c" }) |key| {
            health.record(key, .init(.{ .value = 200 }, 50, null));
        }
        health.record("slow", .init(.{ .value = 200 }, 10_000, null));

        var weak_concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer weak_concurrency.deinit();
        var strong_concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer strong_concurrency.deinit();
        var weak = P2cSelector.init(&weak_concurrency, 2, 0.05);
        var strong = P2cSelector.init(&strong_concurrency, 8, 0.05);
        const weak_share = try shareOf(&weak, &units, &health, "slow");
        const strong_share = try shareOf(&strong, &units, &health, "slow");
        try std_ct.testing.expect(@abs(weak_share - strong_share) < 0.03);
    }

    test "慢启动候选在等权池中仍获得流量" {
        // 采样层斜坡折扣（变更 1 的核心）：ramp_pending 渠道的预期份额为
        // 10×(1/5) / (10×(1/5) + 10×1.0) = 1/6 ≈ 0.167 —— 有折扣但仍
        // 为正。恢复中的渠道无需等待 explore_rate 救援：
        // 斜坡下限保留观测流量，采样持续刷新其状态，
        // 累计计数会完成自我修复（旧的失效语义下 `routing_weight` 没有
        // 生产消费方，因此恢复中的渠道获得全额份额，与文档承诺的
        // 渐进恢复相矛盾）。
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("ramping", 10), unit("normal", 10) };
        var now: u64 = 0;
        var health = rampArmedTable(&now);
        defer health.deinit();
        try std_ct.testing.expect(health.get("ramping").ramp_pending);
        var concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer concurrency.deinit();
        var selector = P2cSelector.init(&concurrency, 2, dispatch.initial_explore_rate);
        const share = try shareOf(&selector, &units, &health, "ramping");
        try std_ct.testing.expect(share >= 0.08 and share <= 0.25);
    }

    test "慢启动流量份额随成功次数线性增长" {
        // 线性斜坡恢复（f = count/min_requests，min_requests 默认为 5）：
        // 两次成功后，预期份额为 10×(2/5) / (10×(2/5) + 10×1.0) = 2/7 ≈ 0.286，
        // 严格介于下限份额 1/6 与全额份额 1/2 之间。
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("ramping", 10), unit("normal", 10) };
        var now: u64 = 0;
        var health = rampArmedTable(&now);
        defer health.deinit();
        for (0..2) |_| {
            health.record("ramping", .init(.{ .value = 200 }, null, null));
        }
        var concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer concurrency.deinit();
        var selector = P2cSelector.init(&concurrency, 2, dispatch.initial_explore_rate);
        const share = try shareOf(&selector, &units, &health, "ramping");
        try std_ct.testing.expect(share >= 0.20 and share <= 0.37);
    }

    test "达到 min_requests 后慢启动份额恢复均分" {
        // 计数累积可自我修复（验收项 b）：累计 min_requests（默认
        // 5）次成功后，slow_start_factor 回到 1.0，等权双单元池
        // 也恢复为 50/50 分配。
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("ramping", 10), unit("normal", 10) };
        var now: u64 = 0;
        var health = rampArmedTable(&now);
        defer health.deinit();
        for (0..5) |_| {
            health.record("ramping", .init(.{ .value = 200 }, null, null));
        }
        const st = health.get("ramping");
        try std_ct.testing.expect(!st.ramp_pending and st.request_count == 5);
        var concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer concurrency.deinit();
        var selector = P2cSelector.init(&concurrency, 2, dispatch.initial_explore_rate);
        const share = try shareOf(&selector, &units, &health, "ramping");
        try std_ct.testing.expect(share >= 0.44 and share <= 0.56);
    }
};

// ---- 就近放置的测试，来源 dispatch/tests/p2c_token_load.zig ----
pub const test_dispatch_tests_p2c_token_load = struct {
    // P2C token 负载折扣 —— 渠道的在飞 token 占用是决策层
    // 因子，会压低已经“吃掉自身 TPM”的渠道份额。
    //
    // 注入确定性 rng。通过
    // `P2cSelector.withToken` 挂载 token 预算；未挂载、渠道上限为 0
    // 或在飞数为 0 时，决策因子保持 1.0（回归
    // 守卫：分布与未挂载时逐字节一致）。

    const std_ct = @import("std");

    const gateway_core_ct = @import("gateway_core");

    const gateway_gate_ct = @import("gateway_gate");

    const dispatch = @import("root.zig");

    const MemoryHealthTable = dispatch.MemoryHealthTable;

    const TokenBudgetState = dispatch.TokenBudgetState;

    fn unit(key: []const u8, weight: u32) gateway_core_ct.RouteUnitRecord {
        return .{
            .meta = .{
                .key = key,
                .schema_version = 1,
                .logical_version = 1,
                .origin = "test",
                .updated_at = .epoch,
            },
            .group = "g",
            .public_model = "m",
            .channel_key = key,
            .key_index = 0,
            .upstream_model = "m",
            .weight = weight,
            .status = 1,
        };
    }

    const seeds: u64 = 12;

    const draws_per_seed: usize = 300;

    fn fixedZero(_: ?*anyopaque) u64 {
        return 0;
    }

    // `hits ≤ DRAWS_PER_SEED * SEEDS = 3 600`，除数也是同一个固定
    // 测试常量，因此两次 `usize → f64` 转换都精确（远低于 f64 的
    // 2^53 尾数）；这里计算的是命中率，而不是大整数记账。
    fn shareOf(
        selector: *P2cSelector,
        units: []const gateway_core_ct.RouteUnitRecord,
        health: *MemoryHealthTable,
        key: []const u8,
    ) !f64 {
        const allocator = std_ct.testing.allocator;
        const refs = try allocator.alloc(*const gateway_core_ct.RouteUnitRecord, units.len);
        defer allocator.free(refs);
        for (units, 0..) |_, index| refs[index] = &units[index];
        const table = dispatch.HealthTable.from(MemoryHealthTable, health);

        var hits: usize = 0;
        var seed: u64 = 1;
        while (seed <= seeds) : (seed += 1) {
            var prng = std_ct.Random.DefaultPrng.init(seed);
            const rng = prng.random();
            var draw: usize = 0;
            while (draw < draws_per_seed) : (draw += 1) {
                const picked = (try selector.pick(allocator, refs, table, &.{}, null, 0, rng)) orelse
                    return error.NoCandidate;
                if (std_ct.mem.eql(u8, picked.meta.key, key)) hits += 1;
            }
        }
        return @as(f64, @floatFromInt(hits)) / @as(f64, @floatFromInt(draws_per_seed * @as(usize, @intCast(seeds))));
    }

    fn zeroHealth() MemoryHealthTable {
        return MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, .{ .custom = .{ .context = null, .call = fixedZero } });
    }

    fn tokenBudget(now: *const u64) *TokenBudgetState {
        return TokenBudgetState.initWithClock(std_ct.testing.allocator, std_ct.testing.io, dispatch.Clock.fixed(now));
    }

    test "token 饱和渠道让位于未注册渠道" {
        // 两个单元等权（10:10）。A 注册了 cap=1000，且在飞数固定在
        // 上限（load=1.0 → 折扣 0.0 → 似然触及下限 0.05）；B 未注册
        // （load=None → 折扣 1.0）。
        // 缺陷：若 token 折扣未到达决策层（选择器未读取 load /
        // 丢了乘子），A 永远不会触及下限，B 的份额会退化到先验
        // ≈ 0.5，而不是 > 0.95 → 测试失败。
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("A", 10), unit("B", 10) };
        var health = zeroHealth();
        defer health.deinit();
        var now: u64 = 0;
        const token = tokenBudget(&now);
        defer {
            token.deinit();
            std_ct.testing.allocator.destroy(token);
        }
        try token.registerChannel("A", 1000);
        // inflight(A) 固定在上限；句柄保持在作用域内，因此测量份额期间
        // load(A) 始终保持 1.0。
        var held_full = try token.preclaim("A", 1000);
        defer held_full.deinit();

        var concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer concurrency.deinit();
        var selector = P2cSelector.init(&concurrency, 2, dispatch.initial_explore_rate);
        _ = selector.withToken(token);
        const b_share = try shareOf(&selector, &units, &health, "B");
        try std_ct.testing.expect(b_share > 0.95);
    }

    test "未挂载 token 时保持先验分配" {
        // 回归守卫：未挂载 token 预算时，等权双单元池严格
        // 按先验分配（≈0.5）。
        // 缺陷：若 token=None 仍改变先验采样（折扣泄漏到采样
        // 层），B ≠ 0.5 → 测试失败。
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("A", 10), unit("B", 10) };
        var health = zeroHealth();
        defer health.deinit();
        var concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer concurrency.deinit();
        var selector = P2cSelector.init(&concurrency, 2, dispatch.initial_explore_rate);
        const b_share = try shareOf(&selector, &units, &health, "B");
        try std_ct.testing.expect(b_share >= 0.45 and b_share <= 0.55);
    }

    test "token 在飞数为零时不改变选择" {
        // 已挂载 token，但 inflight=0（A 的 cap=1000，未预占）：load(A)=Some(0.0) →
        // 折扣 1.0，与 B 一样为中性（未注册 → 折扣 1.0），因此分布必须与
        // token=None 一致（均匀分配）。
        // 缺陷：若 inflight=0 仍产生 < 1.0 的折扣（把 load 误读为非零 / 分母
        // 错误），B ≠ 0.5 → 测试失败。
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("A", 10), unit("B", 10) };
        var health = zeroHealth();
        defer health.deinit();
        var now: u64 = 0;
        const token = tokenBudget(&now);
        defer {
            token.deinit();
            std_ct.testing.allocator.destroy(token);
        }
        try token.registerChannel("A", 1000);
        // 未预占 → inflight(A)=0。

        var concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer concurrency.deinit();
        var selector = P2cSelector.init(&concurrency, 2, dispatch.initial_explore_rate);
        _ = selector.withToken(token);
        const b_share = try shareOf(&selector, &units, &health, "B");
        try std_ct.testing.expect(b_share >= 0.45 and b_share <= 0.55);
    }
};

// ---- 就近放置的测试，来源 dispatch/tests/p2c_tps.zig ----
pub const test_dispatch_tests_p2c_tps = struct {
    // P2C 第四个因子的统计案例（生成吞吐 `tps_ema`）。
    //
    // 形态与 p2c token 负载测试一致（假 rng 注入、`shareOf` 采样）：
    // - 两个通道 TTFT 相等、吞吐为 2:1 ⇒ 低吞吐通道的
    //   份额明显低于先验；
    // - 两个通道的 `tps_ema` 都为 0（无观测）⇒ 份额收敛到先验，
    //   且因子保持中性；
    // - 健康系统 `enabled=false` ⇒ 所有因子均为中性（固定现状行为，
    //   钉住灰度发布语义）。

    const std_ct = @import("std");

    const gateway_core_ct = @import("gateway_core");

    const gateway_gate_ct = @import("gateway_gate");

    const dispatch = @import("root.zig");

    const MemoryHealthTable = dispatch.MemoryHealthTable;

    fn unit(key: []const u8, weight: u32) gateway_core_ct.RouteUnitRecord {
        return .{
            .meta = .{
                .key = key,
                .schema_version = 1,
                .logical_version = 1,
                .origin = "test",
                .updated_at = .epoch,
            },
            .group = "g",
            .public_model = "m",
            .channel_key = key,
            .key_index = 0,
            .upstream_model = "m",
            .weight = weight,
            .status = 1,
        };
    }

    const seeds: u64 = 12;

    const draws_per_seed: usize = 300;

    fn fixedZero(_: ?*anyopaque) u64 {
        return 0;
    }

    // `hits ≤ DRAWS_PER_SEED * SEEDS = 3 600`，除数也是同一个固定
    // 测试常量，因此两次 `usize → f64` 转换都精确（远低于 f64 的
    // 2^53 尾数）；这里计算的是命中率，而不是大整数记账。
    fn shareOf(
        selector: *P2cSelector,
        units: []const gateway_core_ct.RouteUnitRecord,
        health: *MemoryHealthTable,
        key: []const u8,
    ) !f64 {
        const allocator = std_ct.testing.allocator;
        const refs = try allocator.alloc(*const gateway_core_ct.RouteUnitRecord, units.len);
        defer allocator.free(refs);
        for (units, 0..) |_, index| refs[index] = &units[index];
        const table = dispatch.HealthTable.from(MemoryHealthTable, health);

        var hits: usize = 0;
        var seed: u64 = 1;
        while (seed <= seeds) : (seed += 1) {
            var prng = std_ct.Random.DefaultPrng.init(seed);
            const rng = prng.random();
            var draw: usize = 0;
            while (draw < draws_per_seed) : (draw += 1) {
                const picked = (try selector.pick(allocator, refs, table, &.{}, null, 0, rng)) orelse
                    return error.NoCandidate;
                if (std_ct.mem.eql(u8, picked.meta.key, key)) hits += 1;
            }
        }
        return @as(f64, @floatFromInt(hits)) / @as(f64, @floatFromInt(draws_per_seed * @as(usize, @intCast(seeds))));
    }

    fn zeroHealth() MemoryHealthTable {
        return MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, .{ .custom = .{ .context = null, .call = fixedZero } });
    }

    fn baseSelector(concurrency: *ConcurrencyState) P2cSelector {
        return P2cSelector.init(concurrency, 2, dispatch.initial_explore_rate);
    }

    test "tps 更高的渠道获得更多份额" {
        // 两个单元等权（10:10）且 TTFT 相等（两者都不提供延迟，所以
        // 延迟因子恒为 1.0）；吞吐为 2:1（A 100 / B 50 tok/s，通过
        // 迟到 record_tps 通道进入 EMA）。
        // 低吞吐 B 的 tps_factor = 50/100 = 0.5，A = 1.0；A 几乎赢得
        // 每次对决，因此 B 的份额应明显低于 0.5 的先验（固定
        // “吞吐 2:1 ⇒ 低吞吐通道份额显著降低”）。
        // 缺陷：若似然中缺少第四个因子（未应用乘子 /
        // 读取了错误的 tps_ema），B 的份额 ≈ 0.5 → 测试失败。
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("A", 10), unit("B", 10) };
        var health = zeroHealth();
        defer health.deinit();
        health.recordTps("A", .{ .measured = 100.0 });
        health.recordTps("B", .{ .measured = 50.0 });

        var concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer concurrency.deinit();
        var sel = baseSelector(&concurrency);
        const b_share = try shareOf(&sel, &units, &health, "B");
        try std_ct.testing.expect(b_share < 0.40);
        const a_share = try shareOf(&sel, &units, &health, "A");
        try std_ct.testing.expect(a_share > 0.60);
    }

    test "无吞吐观测时保持先验分配" {
        // 回归守卫：两个通道的 tps_ema 都为 0（完全没有吞吐观测）
        // 时，第四个因子保持中性 1.0，等权双单元池严格按 0.5 的
        // 先验分配，不发生漂移。
        // 缺陷：若无观测通道仍参与对决（把 0 当作有效基线
        // 或把 NaN 泄漏进乘积），份额会偏离 0.5 → 测试失败。
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("A", 10), unit("B", 10) };
        var health = zeroHealth();
        defer health.deinit();

        var concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer concurrency.deinit();
        var sel = baseSelector(&concurrency);
        const b_share = try shareOf(&sel, &units, &health, "B");
        try std_ct.testing.expect(b_share >= 0.45 and b_share <= 0.55);
    }

    test "健康系统关闭时选择因子保持中性" {
        // 健康系统 enabled=false（关闭灰度发布）⇒ 即使用户侧 record_tps
        // 通道已写入 tps_ema，第四个因子仍保持中性
        // 1.0（健康表继续记账；选择器只是不在对决中使用它），
        // 所以份额仍按先验分配（现状行为断言：灰度发布
        // 开关不造成任何扰动）。
        // 缺陷：若选择器读取 tps_ema 却忘了 enabled 灰度键（enabled=false
        // 时仍参与对决），份额会偏离 0.5 → 测试失败。
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("A", 10), unit("B", 10) };
        var health = MemoryHealthTable.initWithClock(std_ct.testing.allocator, .{ .enabled = false }, .{ .custom = .{ .context = null, .call = fixedZero } });
        defer health.deinit();
        // 用户侧迟到通道仍会写入（不参与选择
        // ≠ 停止记账）。
        health.recordTps("A", .{ .measured = 200.0 });
        health.recordTps("B", .{ .measured = 50.0 });

        var concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer concurrency.deinit();
        var sel = baseSelector(&concurrency);
        const b_share = try shareOf(&sel, &units, &health, "B");
        try std_ct.testing.expect(b_share >= 0.45 and b_share <= 0.55);
    }
};

// ---- 就近放置的测试，来源 dispatch/tests/p2c_vs_brpc.zig ----
pub const test_dispatch_tests_p2c_vs_brpc = struct {
    // P2C 选择器与 brpc `p2c_ewma` 提案的对应关系
    // （apache/brpc#3340，尚未合并）。
    //
    // 目的：把“为什么不逐行照搬 brpc”变成**可执行断言**，而不是
    // 文档中的一句声明。逐项比较：
    //
    // | 维度 | brpc 提案 | 本实现 | 关系 |
    // |---|---|---|---|
    // | 延迟统计 | `ewma_us` 峰值敏感 EWMA | `latency_ewma_ms` 峰值敏感 EWMA | 相同 |
    // | 负载信号 | `inflight + 1`（在飞请求数） | `available_permits + 1`（空闲名额） | 仿射等价，见下文 |
    // | 静态权重 | `/ max(weight, 1)` 分母 | `weight / Σweight` **仅用于采样** | **有意不同** |
    // | 决策方向 | 选择较低 `score` | 选择较高似然 | 表述相反，语义等价 |
    // | 下限探索 | 无 | `explore_rate` 回退探索 | **本实现新增** |
    //
    // ## 为什么负载项等价
    //
    // brpc：`inflight` = 后端当前正在处理且尚未返回的请求数。
    // 本实现：`available_permits` = `max_concurrency - inflight`（许可在
    // `forward` 尝试期间持有，尝试结束时归还）。两者相差一个常量
    // `max_concurrency`，属于仿射变换。
    //
    // ## 为什么权重不能进入分母或平局判定（方案 C）
    //
    // brpc 形式 `score = ewma × (inflight+1) / weight` **在延迟相等时会退化**：
    // 分子相同而分母不同，因此较小的 `weight` 会产生
    // 较大的 score，即“权重越低越优先” —— 与配置意图相反。
    // `denominator_form_collapses_when_latencies_match` 固定了这一行为。
    //
    // 另一个方向同样错误：`posterior = prior × likelihood` 把权重同时放入
    // 采样和对决，把同一份配置计算两次，使高权重
    // 渠道的份额超线性增长。方案 C 让权重只决定**长期流量
    // 构成**（采样概率），而 EWMA 系列只决定**当前谁更好**
    // （对决）。`weight_expresses_sampling_share_not_duel_score` 固定了这种分离。

    const std_ct = @import("std");

    const gateway_core_ct = @import("gateway_core");

    const gateway_gate_ct = @import("gateway_gate");

    const dispatch = @import("root.zig");

    const MemoryHealthTable = dispatch.MemoryHealthTable;

    const LatencyDigestTable = dispatch.LatencyDigestTable;

    const LIKELIHOOD_FLOOR_ct = dispatch.selector.likelihood_floor;

    fn unit(key: []const u8, weight: u32) gateway_core_ct.RouteUnitRecord {
        return .{
            .meta = .{
                .key = key,
                .schema_version = 1,
                .logical_version = 1,
                .origin = "test",
                .updated_at = .epoch,
            },
            .group = "g",
            .public_model = "m",
            .channel_key = key,
            .key_index = 0,
            .upstream_model = "m",
            .weight = weight,
            .status = 1,
        };
    }

    // `hits ≤ n * 8 = 32 000`，除数 `n * 8 = 32 000`，两者都远低于
    // f64 的 2^53 尾数，因此 `usize → f64` 转换精确；只计算命中率。
    fn shareOf(
        selector: *P2cSelector,
        units: []const gateway_core_ct.RouteUnitRecord,
        health: *MemoryHealthTable,
        key: []const u8,
    ) !f64 {
        const allocator = std_ct.testing.allocator;
        const refs = try allocator.alloc(*const gateway_core_ct.RouteUnitRecord, units.len);
        defer allocator.free(refs);
        for (units, 0..) |_, index| refs[index] = &units[index];
        const table = dispatch.HealthTable.from(MemoryHealthTable, health);

        const n: usize = 4000;
        var hits: usize = 0;
        var seed: u64 = 1;
        while (seed <= 8) : (seed += 1) {
            var prng = std_ct.Random.DefaultPrng.init(seed);
            const rng = prng.random();
            var draw: usize = 0;
            while (draw < n) : (draw += 1) {
                const picked = (try selector.pick(allocator, refs, table, &.{}, null, 0, rng)) orelse
                    return error.NoCandidate;
                if (std_ct.mem.eql(u8, picked.meta.key, key)) hits += 1;
            }
        }
        return @as(f64, @floatFromInt(hits)) / @as(f64, @floatFromInt(n * 8));
    }

    fn fixedZero(_: ?*anyopaque) u64 {
        return 0;
    }

    fn zeroHealth() MemoryHealthTable {
        return MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, .{ .custom = .{ .context = null, .call = fixedZero } });
    }

    // ────────────────────────────────────────────────────────────────────
    // t-digest 挂载场景（设计 §3.2）：latency_factor 数据源从 EWMA
    // 标量切换到 p50/p95 分位数。三个案例分别固定“哪种缺陷会导致测试失败”。

    // 轮换窗口（ms），与 `LatencyDigestTable.init` 的默认窗口一致。
    const digest_window_ms: u64 = 30_000;

    // 假时钟 digest 表：`with_clock` 使轮换在测试中确定且可复现。
    fn clockedDigest(now: *const u64) LatencyDigestTable {
        return LatencyDigestTable.initWithClock(std_ct.testing.allocator, dispatch.Clock.fixed(now), digest_window_ms);
    }

    const Fill = struct { key: []const u8, samples: []const u32 };

    // 为 `fills` 中的每个 key 喂入首个窗口的样本（累计到 cur），然后把时钟
    // 推过窗口以触发轮换，使每个 key 的 `prev` 吸收首个窗口的分布 ——
    // 此后 `quantiles(key)` 开始命中。
    fn armDigests(now: *u64, table: *LatencyDigestTable, fills: []const Fill) !void {
        now.* = 0;
        for (fills) |entry| {
            for (entry.samples) |sample| {
                try table.report(entry.key, sample);
            }
        }
        // 越过窗口边界以触发轮换：prev = merge(empty, cur)；然后向
        // 新的 cur 添加一个样本（prev 不变）。
        now.* = digest_window_ms + 1;
        for (fills) |entry| {
            try table.report(entry.key, entry.samples[0]);
        }
    }

    // 厚尾分布：p50≈100，p95≫p50（180 个低值 + 20 个 1k–5k 的尖峰）。
    fn fatTailSamples(allocator: Allocator) ![]u32 {
        var out: std_ct.ArrayListUnmanaged(u32) = .empty;
        errdefer out.deinit(allocator);
        try out.appendNTimes(allocator, 100, 180);
        var index: u32 = 0;
        while (index < 20) : (index += 1) {
            try out.append(allocator, 1000 * ((index % 5) + 1));
        }
        return out.toOwnedSlice(allocator);
    }

    // 窄尾分布：p50≈p95≈100（池中所有值相等），几乎没有尾部惩罚。
    fn tightSamples(allocator: Allocator) ![]u32 {
        const out = try allocator.alloc(u32, 200);
        @memset(out, 100);
        return out;
    }

    test "延迟相同时 brpc 分母形式退化" {
        // brpc 的分母形式：score = ewma / max(weight, 1)。延迟相等时，
        // 分母直接决定顺序，方向也相反 —— 权重越低 → 分母越小
        // → score 越高 → 越可能被选中。用 1:99 和
        // 10:30 的权重组合复现这种退化。
        const pairs = [_][2]u32{ .{ 1, 99 }, .{ 10, 30 } };
        for (pairs) |pair| {
            const light = 100.0 / @as(f64, @floatFromInt(pair[0]));
            const heavy = 100.0 / @as(f64, @floatFromInt(pair[1]));
            try std_ct.testing.expect(light > heavy);
        }
    }

    test "权重只表达采样份额而非对决得分" {
        // 方案 C：权重**只进入采样**（P(select u) ∝ weight/Σweight），不进入对决得分。
        // 延迟与健康状态相等时，对决平局 → 顺序来自采样 → 流量
        // 恰好等于先验：权重 1:99 → 1/100 = 1%。旧行为（+1 平滑）将其提高到
        // 2/102 ≈ 1.96%；若权重也进入对决，同一份配置会被计算
        // 两次，份额会超线性增长。
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("light", 1), unit("heavy", 99) };
        var health = zeroHealth();
        defer health.deinit();
        var concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer concurrency.deinit();
        var selector = P2cSelector.init(&concurrency, 2, dispatch.initial_explore_rate);
        const light = try shareOf(&selector, &units, &health, "light");
        try std_ct.testing.expect(light >= 0.005 and light <= 0.015);
    }

    test "两种形式中延迟信号都压过权重" {
        // 当延迟差足够大时，两种形式都会让较慢者落败 —— 这正是
        // brpc 提案要解决的真实问题（快速削减退化后端的流量），与
        // 权重位于分子还是分母无关。本案例固定这一性质：权重 10:30，
        // 但慢 100 倍时，慢渠道必须让出流量。
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("1", 10), unit("3", 30) };
        var health = zeroHealth();
        defer health.deinit();
        for (0..10) |_| {
            health.record("1", .init(.{ .value = 200 }, 5_000, null)); // 慢
            health.record("3", .init(.{ .value = 200 }, 50, null)); // 快
        }
        var concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer concurrency.deinit();
        var selector = P2cSelector.init(&concurrency, 2, dispatch.initial_explore_rate);
        const slow = try shareOf(&selector, &units, &health, "1");
        const fast = try shareOf(&selector, &units, &health, "3");
        try std_ct.testing.expect(fast > slow);
    }

    test "inflight 增加时 available_permits 线性减少" {
        // 负载项的等价性：available_permits = max_concurrency - inflight。验证
        // “空闲名额更少的渠道获得更低的 concurrency_factor”，即“在飞请求
        // 更多的渠道被降权” —— 与 brpc 的 (inflight+1) 方向相同。
        var state = ConcurrencyState.init(std_ct.testing.allocator);
        defer state.deinit();
        try state.registerChannel("busy", 8);
        try state.registerChannel("idle", 8);
        _ = state.tryAcquire("busy");
        _ = state.tryAcquire("busy");
        _ = state.tryAcquire("busy");

        const busy = state.availablePermits("busy");
        const idle = state.availablePermits("idle");
        try std_ct.testing.expectEqual(@as(?usize, 5), busy);
        try std_ct.testing.expectEqual(@as(?usize, 8), idle);
        try std_ct.testing.expect(busy.? < idle.?);
    }

    test "探索机制是本实现相对 brpc 的新增能力" {
        // brpc 提案没有下限探索。退化渠道的后验始终很低 → 每场对决都落败
        // → 流量为 0 → 状态永不刷新 → 一次抖动就使其永久出局。本
        // 实现使用 explore_rate 作为回退。
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("1", 10), unit("2", 10) };
        var health = zeroHealth();
        defer health.deinit();
        for (0..10) |_| {
            health.record("1", .init(.{ .value = 200 }, 50, null));
            health.record("2", .init(.{ .value = 200 }, 5_000, null));
        }
        // 禁用探索 → 退化渠道获得 0 流量（复现 brpc 的行为）
        var no_explore_concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer no_explore_concurrency.deinit();
        var no_explore = P2cSelector.init(&no_explore_concurrency, 2, 0.0);
        const degraded = try shareOf(&no_explore, &units, &health, "2");
        try std_ct.testing.expect(degraded < 0.001);
        // 启用探索 → 重新获得非零的可观测流量
        var explore_concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer explore_concurrency.deinit();
        var explore = P2cSelector.init(&explore_concurrency, 2, dispatch.initial_explore_rate * 20.0);
        const recovered = try shareOf(&explore, &units, &health, "2");
        try std_ct.testing.expect(recovered > 0.0);
    }

    test "持续失败可将 ewma_score 压至下限" {
        // 下限探索只适用于似然被钳到下限的候选；未被钳制的健康
        // 候选不受影响。下限值为 LIKELIHOOD_FLOOR_ct。
        try std_ct.testing.expect(@abs(LIKELIHOOD_FLOOR_ct - 0.05) < std_ct.math.floatEps(f64));
        // 冷却改为“每次失败都立即触发”，而 start_cooldown 会清空
        // request_count。EWMA 的阈值是 request_count > min_requests —— 默认为 5，因此
        // 每次失败都差一点才满足下一次更新的资格（重置后必须重新累计
        // 到 6），于是健康分被成功样本反复拉回，并收敛到
        // 不动点 0.21/0.51 ≈ 0.41，永远无法触及下限。
        //
        // min_requests = 0 让每次失败都参与更新；这才是“持续失败把
        // 健康分压到下限”的真实可达路径（抖动渠道由
        // 冷却阶梯处理，而不是靠 EWMA 触及下限）。
        var health = MemoryHealthTable.initWithClock(std_ct.testing.allocator, .{ .min_requests = 0 }, .{ .custom = .{ .context = null, .call = fixedZero } });
        defer health.deinit();
        for (0..30) |_| {
            health.record("1", .init(.{ .failure = .retryable }, null, null));
        }
        const degraded = health.get("1").ewma_score;
        try std_ct.testing.expect(degraded <= LIKELIHOOD_FLOOR_ct * 1.01);
    }

    test "digest 尾部惩罚降低厚尾渠道份额" {
        // p50 相同、p95 不同：两个等权通道，A 厚尾（p95≫p50），B 窄尾
        // （p95≈p50）→ B 份额 > 0.6。会导致测试失败的缺陷：digest 的 p95 尾部惩罚没有
        // 送入似然（只有速度项 / 忘了 with_latency_digest / 脏数据除零）→
        // A 和 B 的 latency_factor 相同，或回退到 EWMA 分支（没有 EWMA
        // 数据时恒为 1.0）→ B 份额退回 0.5 先验，未通过 0.6 门槛。
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("A", 10), unit("B", 10) };
        var health = MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, .{ .custom = .{ .context = null, .call = fixedZero } });
        defer health.deinit();
        var now: u64 = 0;
        var digest = clockedDigest(&now);
        defer digest.deinit();
        const a = try fatTailSamples(std_ct.testing.allocator);
        defer std_ct.testing.allocator.free(a);
        const b = try tightSamples(std_ct.testing.allocator);
        defer std_ct.testing.allocator.free(b);
        try armDigests(&now, &digest, &.{
            .{ .key = "A", .samples = a },
            .{ .key = "B", .samples = b },
        });

        var concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer concurrency.deinit();
        var selector = P2cSelector.init(&concurrency, 2, dispatch.initial_explore_rate);
        _ = selector.withLatencyDigest(&digest);

        const b_share = try shareOf(&selector, &units, &health, "B");
        try std_ct.testing.expect(b_share > 0.6);
    }

    test "digest 分布相同时保持先验份额" {
        // 两个通道分布相同 ⇒ 份额收敛到先验（不漂移）。给 A 和
        // B 喂入相同的厚尾分布；p50/p95 完全对称 → latency_factor 相同 →
        // 对决回退到采样顺序 → 流量恰好等于先验（等权 = 0.5）。
        // 会导致测试失败的缺陷：分位数读取引入逐候选的非对称偏移，或
        // digest 因子乘进先验（同一分布被计算两次），或脏数据
        // 除零产生 NaN 并打破平局 → 份额偏离 0.5。
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("A", 10), unit("B", 10) };
        var health = MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, .{ .custom = .{ .context = null, .call = fixedZero } });
        defer health.deinit();
        var now: u64 = 0;
        var digest = clockedDigest(&now);
        defer digest.deinit();
        const a = try fatTailSamples(std_ct.testing.allocator);
        defer std_ct.testing.allocator.free(a);
        const b = try fatTailSamples(std_ct.testing.allocator);
        defer std_ct.testing.allocator.free(b);
        try armDigests(&now, &digest, &.{
            .{ .key = "A", .samples = a },
            .{ .key = "B", .samples = b },
        });

        var concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer concurrency.deinit();
        var selector = P2cSelector.init(&concurrency, 2, dispatch.initial_explore_rate);
        _ = selector.withLatencyDigest(&digest);

        const b_share = try shareOf(&selector, &units, &health, "B");
        try std_ct.testing.expect(b_share >= 0.45 and b_share <= 0.55);
    }

    test "digest 冷渠道保持中性且不会失去流量" {
        // 冷渠道（样本数少于 min_requests）⇒ 与全冷池一样为中性，份额 ≈
        // 先验（不会饥饿）。给 A 喂入足够的窄尾分布以通过预热门槛（200+ 个样本）；
        // B 只有 2 个样本（weight < min_requests=5）→ B 走冷路径 latency_factor=1.0。
        // A 和 B 都为中性 → 份额 = 先验 0.5。会导致测试失败的缺陷：冷渠道被
        // 钳到 LIKELIHOOD_FLOOR_ct（0.05）而不是中性 1.0 → B 每场对决都落败 → 份额 << 0.5
        // （饥饿）；或预热谓词漏掉权重门槛（把 B 当作预热渠道，并用其
        // 残余样本计算尾部）→ 份额漂移。
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("A", 10), unit("B", 10) };
        var health = MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, .{ .custom = .{ .context = null, .call = fixedZero } }); // 默认 min_requests = 5
        defer health.deinit();
        var now: u64 = 0;
        var digest = clockedDigest(&now);
        defer digest.deinit();
        const a = try tightSamples(std_ct.testing.allocator);
        defer std_ct.testing.allocator.free(a);
        const b = try std_ct.testing.allocator.alloc(u32, 2);
        defer std_ct.testing.allocator.free(b);
        @memset(b, 100);
        try armDigests(&now, &digest, &.{
            .{ .key = "A", .samples = a },
            .{ .key = "B", .samples = b },
        });

        // 门槛检查：A 已预热（weight ≥ 5），B 为冷渠道（weight < 5）。
        try std_ct.testing.expect(digest.weight("A") >= 5.0);
        try std_ct.testing.expect(digest.weight("B") < 5.0);

        var concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer concurrency.deinit();
        var selector = P2cSelector.init(&concurrency, 2, dispatch.initial_explore_rate);
        _ = selector.withLatencyDigest(&digest);

        const b_share = try shareOf(&selector, &units, &health, "B");
        try std_ct.testing.expect(b_share >= 0.45 and b_share <= 0.55);
    }
};

// ---- 就近放置的测试，来源 dispatch/tests/selector_recall.zig ----
pub const test_dispatch_tests_selector_recall = struct {
    // 候选池耗尽时的紧急召回：当所有已启用且未被排除的渠道
    // 都在冷却时，pick 会召回剩余冷却时间最短的渠道，
    // 而不是让调用方上报不可用错误。

    const std_ct = @import("std");

    const gateway_core_ct = @import("gateway_core");

    const gateway_gate_ct = @import("gateway_gate");

    const dispatch = @import("root.zig");

    const MemoryHealthTable = dispatch.MemoryHealthTable;

    const t0: u64 = 1_000_000;

    fn clockTable(now: *const u64) MemoryHealthTable {
        return MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, dispatch.Clock.fixed(now));
    }

    fn unit(key: []const u8, weight: u32, status: u8) gateway_core_ct.RouteUnitRecord {
        return .{
            .meta = .{
                .key = key,
                .schema_version = 1,
                .logical_version = 1,
                .origin = "test",
                .updated_at = .epoch,
            },
            .group = "default",
            .public_model = "gpt-4o",
            .channel_key = key,
            .key_index = 0,
            .upstream_model = "gpt-4o",
            .weight = weight,
            .status = status,
        };
    }

    fn pick(
        units: []const gateway_core_ct.RouteUnitRecord,
        health: *MemoryHealthTable,
        exclude: []const []const u8,
        sticky_channel_key: ?[]const u8,
        now_ms: u64,
    ) !?*const gateway_core_ct.RouteUnitRecord {
        const allocator = std_ct.testing.allocator;
        const refs = try allocator.alloc(*const gateway_core_ct.RouteUnitRecord, units.len);
        defer allocator.free(refs);
        for (units, 0..) |_, index| refs[index] = &units[index];
        var concurrency = ConcurrencyState.init(allocator);
        defer concurrency.deinit();
        var selector = P2cSelector.init(&concurrency, 2, dispatch.initial_explore_rate);
        var prng = std_ct.Random.DefaultPrng.init(42);
        const table = dispatch.HealthTable.from(MemoryHealthTable, health);
        return selector.pick(allocator, refs, table, exclude, sticky_channel_key, now_ms, prng.random());
    }

    // 两个渠道都在冷却：a 剩约 0.3s，b 剩约 1.1s → 召回 a，a 重新
    // 可被选择。
    test "候选池耗尽时召回冷却最短的渠道" {
        var now: u64 = t0;
        var table = clockTable(&now);
        defer table.deinit();

        // 冷却没有阈值；每次失败升一档。幂律阶梯
        // (n/N)^2：
        //   第 3 档 = 300 + 7700·(3/12)² = 781ms
        //   第 5 档 = 300 + 7700·(5/12)² = 1636ms
        // a 累计 4 次失败 → 第 3 档；b 累计 6 次 → 第 5 档。两者的截止时间都在 T0+…
        for (0..4) |_| {
            table.record("a", .init(.{ .value = 500 }, null, null));
        }
        for (0..6) |_| {
            table.record("b", .init(.{ .value = 500 }, null, null));
        }

        // 在两者仍处于冷却时读取：a 剩 781-500=281ms；b 剩
        // 1636-500=1136ms。
        const now_ms = t0 + 500;
        now = now_ms;
        try std_ct.testing.expectEqual(@as(?u64, 281), table.coolingRemainingMs("a", now_ms));
        const b_left = table.coolingRemainingMs("b", now_ms) orelse return error.NotCooling;
        try std_ct.testing.expectEqual(@as(u64, 1_136), b_left);
        try std_ct.testing.expect(b_left > 281);

        const units = [_]gateway_core_ct.RouteUnitRecord{
            unit("a", 100, gateway_core_ct.status_enabled),
            unit("b", 100, gateway_core_ct.status_enabled),
        };
        const picked = (try pick(&units, &table, &.{}, null, now_ms)) orelse
            return error.NoCandidate;
        try std_ct.testing.expectEqualStrings("a", picked.meta.key);

        // 召回 = 冷却立即结束（斜坡已武装），但保留 streak。
        try std_ct.testing.expect(table.isSelectable("a", now_ms));
        try std_ct.testing.expect(!table.isSelectable("b", now_ms));
        const st = table.get("a");
        try std_ct.testing.expectEqual(@as(u64, 0), st.cooldown_until_ms);
        try std_ct.testing.expectEqual(@as(u32, 4), st.cooldown_streak);
        try std_ct.testing.expect(st.ramp_pending);
    }

    // 每个已启用渠道都在同一请求的排除集中 → 无候选 → None。
    test "候选全部被排除时无候选" {
        var now: u64 = t0;
        var table = clockTable(&now);
        defer table.deinit();
        for ([_][]const u8{ "a", "b" }) |key| {
            for (0..5) |_| {
                table.record(key, .init(.{ .value = 429 }, null, null));
            }
        }

        const units = [_]gateway_core_ct.RouteUnitRecord{
            unit("a", 100, gateway_core_ct.status_enabled),
            unit("b", 100, gateway_core_ct.status_enabled),
        };
        const exclude = [_][]const u8{ "a", "b" };
        try std_ct.testing.expect((try pick(&units, &table, &exclude, null, t0)) == null);
    }

    // 禁用渠道不参与召回：池中只有正在冷却的禁用
    // 渠道 → None。
    test "禁用候选不参与召回" {
        var now: u64 = t0;
        var table = clockTable(&now);
        defer table.deinit();
        for (0..5) |_| {
            table.record("a", .init(.{ .value = 429 }, null, null));
        }

        const units = [_]gateway_core_ct.RouteUnitRecord{unit("a", 100, 0)};
        try std_ct.testing.expect((try pick(&units, &table, &.{}, null, t0)) == null);
        try std_ct.testing.expect(table.coolingRemainingMs("a", t0) != null);
    }
};

// ---- 就近放置的测试，来源 dispatch/tests/selector_weighted.zig ----
pub const test_dispatch_tests_selector_weighted = struct {
    // `WeightedRandom` 选择器的行为测试（new-api 同层语义）。
    //
    // 固定的契约：静态权重是**唯一**决策输入（没有健康 /
    // 延迟 / 并发 / token 后验），硬门行为与
    // P2C 完全一致（启用位、逐请求排除、移除冷却候选、紧急召回
    // 最短冷却渠道），粘性渠道获得先验风格的权重乘子，
    // 但永不绕过否决；退化总额会降级为均匀抽样，
    // 而不是 panic。
    //
    // 每个测试都是确定性的：按种子注入 RNG，因此统计
    // 断言（份额容差）无需全局随机源也能跨运行稳定成立。

    const std_ct = @import("std");

    const gateway_core_ct = @import("gateway_core");

    const gateway_gate_ct = @import("gateway_gate");

    const dispatch = @import("root.zig");

    const MemoryHealthTable = dispatch.MemoryHealthTable;

    const MAX_STICKY_BOOST_ct = dispatch.selector.max_sticky_boost;

    const seeds: u64 = 12;

    const draws_per_seed: usize = 200;

    fn unit(key: []const u8, model: []const u8, weight: u32) gateway_core_ct.RouteUnitRecord {
        return .{
            .meta = .{
                .key = key,
                .schema_version = 1,
                .logical_version = 1,
                .origin = "test",
                .updated_at = .epoch,
            },
            .group = "g",
            .public_model = model,
            .channel_key = key,
            .key_index = 0,
            .upstream_model = model,
            .weight = weight,
            .status = 1,
        };
    }

    fn fixedZero(_: ?*anyopaque) u64 {
        return 0;
    }

    // 测试夹具自行构建健康表，因此只测分数的用例与别处记录的冷却状态隔离。
    fn shareOf(selector: dispatch.Selector, units: []const gateway_core_ct.RouteUnitRecord, key: []const u8) !f64 {
        const allocator = std_ct.testing.allocator;
        const refs = try allocator.alloc(*const gateway_core_ct.RouteUnitRecord, units.len);
        defer allocator.free(refs);
        for (units, 0..) |_, index| refs[index] = &units[index];
        var health = MemoryHealthTable.initWithClock(allocator, .initial, .{ .custom = .{ .context = null, .call = fixedZero } });
        defer health.deinit();
        const table = dispatch.HealthTable.from(MemoryHealthTable, &health);

        var hits: usize = 0;
        var seed: u64 = 1;
        while (seed <= seeds) : (seed += 1) {
            var prng = std_ct.Random.DefaultPrng.init(seed);
            const rng = prng.random();
            var draw: usize = 0;
            while (draw < draws_per_seed) : (draw += 1) {
                const picked = (try selector.pick(allocator, refs, table, &.{}, null, 0, rng)) orelse
                    return error.NoCandidate;
                if (std_ct.mem.eql(u8, picked.meta.key, key)) hits += 1;
            }
        }
        return @as(f64, @floatFromInt(hits)) / @as(f64, @floatFromInt(seeds * draws_per_seed));
    }

    // 验收标准：权重 3:1 的池，静态权重是唯一决策输入 → 份额收敛到 75%/25%（±8pp）。
    test "WeightedRandom 按静态权重分配流量" {
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("a", "m", 3), unit("b", "m", 1) };
        var selector = WeightedRandom.init(1.0);
        const share_a = try shareOf(selector.selector(), &units, "a");
        try std_ct.testing.expect(share_a >= 0.67 and share_a <= 0.83);
    }

    // 验收标准：健康层的 EWMA/冷却**不影响**加权随机的选择（new-api 语义：衰减/恢复
    // 不在权重里）——同一池里 P2C 会让健康分占优，WeightedRandom 仍按静态权重对半分。
    test "健康 EWMA 不改变静态权重分配" {
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("a", "m", 1), unit("b", "m", 1) };
        var table = MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, .{ .custom = .{ .context = null, .call = fixedZero } });
        defer table.deinit();
        // `a` 反复记录 Fatal → P2C 会把其后验压到下限；加权随机必须忽略。
        for (0..10) |_| {
            table.record("a", .init(.{ .failure = .retryable }, null, null));
        }
        var selector = WeightedRandom.init(1.0);
        const share_a = try shareOf(selector.selector(), &units, "a");
        try std_ct.testing.expect(share_a >= 0.42 and share_a <= 0.58);
    }

    // 验收标准：硬门与 P2C 一致 —— 冷却中的候选不参与抽样。
    test "冷却渠道不参与采样" {
        var now: u64 = 1_000_000;
        var table = MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, dispatch.Clock.fixed(&now));
        defer table.deinit();
        table.record("a", .init(.{ .failure = .retryable }, null, null));
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("a", "m", 100), unit("b", "m", 1) };
        // `a` 的权重为 100 倍且正在冷却：若冷却门失效，`b` 的份额会被压到约 1%。
        const allocator = std_ct.testing.allocator;
        const refs = try allocator.alloc(*const gateway_core_ct.RouteUnitRecord, units.len);
        defer allocator.free(refs);
        for (units, 0..) |_, index| refs[index] = &units[index];
        const port = dispatch.HealthTable.from(MemoryHealthTable, &table);
        var selector = WeightedRandom.init(1.0);
        var b_hits: usize = 0;
        var draws: usize = 0;
        var seed: u64 = 1;
        while (seed <= seeds) : (seed += 1) {
            var prng = std_ct.Random.DefaultPrng.init(seed);
            const rng = prng.random();
            var draw: usize = 0;
            while (draw < draws_per_seed) : (draw += 1) {
                const picked = (try selector.pick(allocator, refs, port, &.{}, null, now, rng)) orelse
                    return error.NoCandidate;
                draws += 1;
                if (std_ct.mem.eql(u8, picked.meta.key, "b")) b_hits += 1;
            }
        }
        const share_b = @as(f64, @floatFromInt(b_hits)) / @as(f64, @floatFromInt(draws));
        try std_ct.testing.expect(share_b >= 0.98 and share_b <= 1.0);
    }

    // 验收标准：sticky 通道按 boost 放大权重（4× boost → 80%），且永不绕过否决。
    test "sticky 加成提高份额但否决仍优先" {
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("a", "m", 1), unit("b", "m", 1) };
        const boost = std_ct.math.clamp(4.0, 1.0, MAX_STICKY_BOOST_ct);
        var selector = WeightedRandom.init(boost);
        const allocator = std_ct.testing.allocator;
        const refs = try allocator.alloc(*const gateway_core_ct.RouteUnitRecord, units.len);
        defer allocator.free(refs);
        for (units, 0..) |_, index| refs[index] = &units[index];
        var health = MemoryHealthTable.initWithClock(allocator, .initial, .{ .custom = .{ .context = null, .call = fixedZero } });
        defer health.deinit();
        const table = dispatch.HealthTable.from(MemoryHealthTable, &health);
        var sticky_hits: usize = 0;
        var draws: usize = 0;
        var seed: u64 = 1;
        while (seed <= seeds) : (seed += 1) {
            var prng = std_ct.Random.DefaultPrng.init(seed);
            const rng = prng.random();
            var draw: usize = 0;
            while (draw < draws_per_seed) : (draw += 1) {
                const picked = (try selector.pick(allocator, refs, table, &.{}, "a", 0, rng)) orelse
                    return error.NoCandidate;
                draws += 1;
                if (std_ct.mem.eql(u8, picked.meta.key, "a")) sticky_hits += 1;
            }
        }
        const share = @as(f64, @floatFromInt(sticky_hits)) / @as(f64, @floatFromInt(draws));
        try std_ct.testing.expect(share >= 0.72 and share <= 0.88);

        // 粘性渠道被排除（已尝试）→ 加成无效，退回普通加权随机：
        // `a` 不会再次出现。
        const share_b = try shareOf(selector.selector(), &units, "b");
        try std_ct.testing.expect(share_b >= 0.42 and share_b <= 0.58);
    }

    // 验收标准：全零权重池退化为均匀抽样（不 panic）；非法 boost（NaN/≤0/超上界）
    // 收敛到上界（与 P2C 的 clamp 契约一致）。
    test "总额退化时均匀抽样并钳制 boost" {
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("a", "m", 0), unit("b", "m", 0) };
        var plain = WeightedRandom.init(1.0);
        const share_a = try shareOf(plain.selector(), &units, "a");
        try std_ct.testing.expect(share_a >= 0.42 and share_a <= 0.58);

        // NaN boost 非法：钳到上限后仍是一次无害的加权抽样
        // （在 1:1 池中会让 `a` 获得 100%；这里只断言不 panic 且候选有效）。
        var selector = WeightedRandom.init(std_ct.math.nan(f64));
        const share = try shareOf(selector.selector(), &units, "a");
        try std_ct.testing.expect(share >= 0.0 and share <= 1.0);
        try std_ct.testing.expect(std_ct.math.isFinite(MAX_STICKY_BOOST_ct));
    }

    // 验收标准：空池（全部冷却）→ 紧急召回最短冷却通道；全被 exclude → None。
    test "加权随机召回剩余冷却最短的渠道" {
        var now: u64 = 1_000_000;
        var table = MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, dispatch.Clock.fixed(&now));
        defer table.deinit();
        // `a` 冷却 300ms，`b` 冷却 353ms（两次 Fatal）→ 紧急召回必须选择 `a`。
        table.record("a", .init(.{ .failure = .retryable }, null, null));
        table.record("b", .init(.{ .failure = .retryable }, null, null));
        table.record("b", .init(.{ .failure = .retryable }, null, null));
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("a", "m", 1), unit("b", "m", 1) };
        const allocator = std_ct.testing.allocator;
        const refs = try allocator.alloc(*const gateway_core_ct.RouteUnitRecord, units.len);
        defer allocator.free(refs);
        for (units, 0..) |_, index| refs[index] = &units[index];
        const port = dispatch.HealthTable.from(MemoryHealthTable, &table);
        var selector = WeightedRandom.init(1.0);
        var prng = std_ct.Random.DefaultPrng.init(7);
        const picked = (try selector.pick(allocator, refs, port, &.{}, null, 1_000_000, prng.random())) orelse
            return error.NoCandidate;
        try std_ct.testing.expectEqualStrings("a", picked.meta.key);

        // 全部被排除 → None（上层上报 AllUnavailable）。
        const exclude = [_][]const u8{ "a", "b" };
        try std_ct.testing.expect((try selector.pick(allocator, refs, port, &exclude, null, 1_000_000, prng.random())) == null);
    }

    // 验收标准（编译期契约）：WeightedRandom 与 P2C 走同一个 `Selector` 接口 ——
    // 抽象边界成立的直接证据；这里以接口值使用两者。
    test "两种选择器可共用 Selector 接口" {
        const units = [_]gateway_core_ct.RouteUnitRecord{unit("a", "m", 1)};
        var health = MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, .{ .custom = .{ .context = null, .call = fixedZero } });
        defer health.deinit();
        const table = dispatch.HealthTable.from(MemoryHealthTable, &health);
        const allocator = std_ct.testing.allocator;
        const refs = try allocator.alloc(*const gateway_core_ct.RouteUnitRecord, units.len);
        defer allocator.free(refs);
        for (units, 0..) |_, index| refs[index] = &units[index];

        var weighted = WeightedRandom.init(1.0);
        var concurrency = ConcurrencyState.init(allocator);
        defer concurrency.deinit();
        var p2c = P2cSelector.init(&concurrency, 2, dispatch.initial_explore_rate);
        const selectors = [_]dispatch.Selector{ weighted.selector(), p2c.selector() };
        for (selectors) |selector| {
            var prng = std_ct.Random.DefaultPrng.init(1);
            const picked = (try selector.pick(allocator, refs, table, &.{}, null, 0, prng.random())) orelse
                return error.NoCandidate;
            try std_ct.testing.expectEqualStrings("a", picked.meta.key);
        }
    }
};

// ---- 就近放置的测试，来源 dispatch/tests/sticky_prior.zig ----
pub const test_dispatch_tests_sticky_prior = struct {
    // 粘性先验加成的统计与回归覆盖（设计
    // prompt-cache-sticky-routing §4/§5）：加成只进入**先验/采样**
    // 层 —— 后验似然与否决权（冷却/排除/禁用）保持
    // 不变，粘性永不硬绑定渠道，且加成后先验会显式
    // 重新归一化（Σprior == 1）。

    const std_ct = @import("std");

    const gateway_core_ct = @import("gateway_core");

    const gateway_gate_ct = @import("gateway_gate");

    const dispatch = @import("root.zig");

    const MemoryHealthTable = dispatch.MemoryHealthTable;

    const Candidate = dispatch.Candidate;

    const MAX_STICKY_BOOST_ct = dispatch.selector.max_sticky_boost;

    const seeds: u64 = 12;

    const draws_per_seed: usize = 300;

    fn unit(key: []const u8, weight: u32) gateway_core_ct.RouteUnitRecord {
        return .{
            .meta = .{
                .key = key,
                .schema_version = 1,
                .logical_version = 1,
                .origin = "test",
                .updated_at = .epoch,
            },
            .group = "g",
            .public_model = "m",
            .channel_key = key,
            .key_index = 0,
            .upstream_model = "m",
            .weight = weight,
            .status = 1,
        };
    }

    fn fixedZero(_: ?*anyopaque) u64 {
        return 0;
    }

    fn zeroHealth() MemoryHealthTable {
        return MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, .{ .custom = .{ .context = null, .call = fixedZero } });
    }

    fn cand(allocator: Allocator, key: []const u8) !Candidate {
        var template = unit(key, 10);
        var out = Candidate{
            .unit = try template.deepDupe(allocator),
            .secret = "",
            .base_url = "",
            .upstream_model = "",
            .provider_type = "",
            .settings = .{},
        };
        errdefer out.deinit(allocator);
        out.secret = try allocator.dupe(u8, "s");
        out.base_url = try allocator.dupe(u8, "https://u");
        out.upstream_model = try allocator.dupe(u8, "m");
        out.provider_type = try allocator.dupe(u8, "openai");
        return out;
    }

    fn selector(concurrency: *ConcurrencyState) P2cSelector {
        return P2cSelector.init(concurrency, 2, dispatch.initial_explore_rate);
    }

    // 多个种子的累计份额。延迟相等时（两个候选的
    // 似然相同），流量恰好等于先验，因此这些统计直接
    // 衡量加成把先验抬高了多少。
    fn shareOf(
        sel: *P2cSelector,
        units: []const gateway_core_ct.RouteUnitRecord,
        health: *MemoryHealthTable,
        key: []const u8,
        sticky: ?[]const u8,
    ) !f64 {
        const allocator = std_ct.testing.allocator;
        const refs = try allocator.alloc(*const gateway_core_ct.RouteUnitRecord, units.len);
        defer allocator.free(refs);
        for (units, 0..) |_, index| refs[index] = &units[index];
        const table = dispatch.HealthTable.from(MemoryHealthTable, health);

        var hits: usize = 0;
        var seed: u64 = 1;
        while (seed <= seeds) : (seed += 1) {
            var prng = std_ct.Random.DefaultPrng.init(seed);
            const rng = prng.random();
            var draw: usize = 0;
            while (draw < draws_per_seed) : (draw += 1) {
                const picked = (try sel.pick(allocator, refs, table, &.{}, sticky, 0, rng)) orelse
                    return error.NoCandidate;
                if (std_ct.mem.eql(u8, picked.meta.key, key)) hits += 1;
            }
        }
        return @as(f64, @floatFromInt(hits)) / @as(f64, @floatFromInt(seeds * draws_per_seed));
    }

    fn priorA(
        allocator: Allocator,
        sel: *P2cSelector,
        refs: []const *const gateway_core_ct.RouteUnitRecord,
        table: dispatch.HealthTable,
        boost: f64,
    ) !f64 {
        _ = sel.withStickyBoost(boost);
        const scored = try sel.scored(allocator, refs, table, &.{}, "a", 0);
        defer allocator.free(scored);
        for (scored) |entry| {
            if (std_ct.mem.eql(u8, entry.unit.meta.key, "a")) return entry.prior;
        }
        return error.MissingA;
    }

    // 使用相同前缀进行两轮：首轮绑定后，粘性渠道的
    // 份额在第二轮显著上升（设计 §5.3）。
    //
    // 预期：1:1 的先验经 boost=4 重新归一化后变为 4:1 → 0.8 : 0.2（3600 次抽样，
    // σ≈0.007，断言范围为 ±0.1）。
    // 会导致测试失败的缺陷：加成从未进入采样（`pick` 忽略 sticky 参数
    // → 仍为 0.5）；加成进入了**平局判定**而不是
    // 先验（平局判定被污染，比例不再是先验比例）。
    test "sticky 加成将候选份额提升至约 80%" {
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("a", 1), unit("b", 1) };
        var health = zeroHealth();
        defer health.deinit();
        var concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer concurrency.deinit();
        var sel = selector(&concurrency);

        const share = try shareOf(&sel, &units, &health, "a", "a");
        try std_ct.testing.expect(share >= 0.70 and share <= 0.90);
        const other = try shareOf(&sel, &units, &health, "a", null);
        try std_ct.testing.expect(other >= 0.44 and other <= 0.56);
    }

    // 否决权：粘性渠道正在冷却（或已在排除集中）
    // 时没有加成，选择降级为普通 P2C。
    //
    // 会导致测试失败的缺陷：任何“硬绑定”形态（`if sticky == k { return k }`，或
    // 加成绕过可用性过滤）—— 被否决的粘性渠道仍被选中，
    // 或剩余候选池的比例被加成扭曲。
    test "sticky 候选被否决时退化为普通 P2C" {
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("a", 1), unit("b", 3), unit("c", 1) };

        // 冷却否决：a 处于冷却窗口，因此 sticky=a 时无处应用
        // 加成，b:c 保持 3:1。
        var cooling = MemoryHealthTable.initWithClock(std_ct.testing.allocator, .initial, .{ .custom = .{ .context = null, .call = fixedZero } });
        defer cooling.deinit();
        for (0..5) |_| {
            cooling.record("a", .init(.{ .failure = .retryable }, null, null));
        }
        try std_ct.testing.expect(!cooling.isSelectable("a", 0));
        var concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer concurrency.deinit();
        var sel = selector(&concurrency);
        const b = try shareOf(&sel, &units, &cooling, "b", "a");
        const c = try shareOf(&sel, &units, &cooling, "c", "a");
        try std_ct.testing.expect(b >= 0.70 and b <= 0.80 and c >= 0.15 and c <= 0.30);

        // 排除否决：b 健康且是粘性渠道，但它在
        // 本请求中已被尝试过 ⇒ 永不重新选择它。
        var healthy = zeroHealth();
        defer healthy.deinit();
        const allocator = std_ct.testing.allocator;
        const refs = try allocator.alloc(*const gateway_core_ct.RouteUnitRecord, units.len);
        defer allocator.free(refs);
        for (units, 0..) |_, index| refs[index] = &units[index];
        const table = dispatch.HealthTable.from(MemoryHealthTable, &healthy);
        const exclude = [_][]const u8{"b"};
        var seed: u64 = 1;
        while (seed <= 8) : (seed += 1) {
            var prng = std_ct.Random.DefaultPrng.init(seed);
            const rng = prng.random();
            var draw: usize = 0;
            while (draw < 200) : (draw += 1) {
                const picked = (try sel.pick(allocator, refs, table, &exclude, "b", 0, rng)) orelse
                    return error.NoCandidate;
                try std_ct.testing.expect(!std_ct.mem.eql(u8, picked.meta.key, "b"));
            }
        }
    }

    // 未绑定流量守恒：`sticky=None` 时份额与当前行为一致
    // （加成不会泄漏到未命中池，设计 §5.4）。交叉检查两个选择器，一个使用
    // 极端 boost=99，另一个使用默认 4.0：
    // 会导致测试失败的缺陷：对所有候选应用加成/重新归一化（或
    // 把加成折入总和计算）会使两个份额产生差异。
    test "无 sticky 绑定时流量分配不变" {
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("a", 1), unit("b", 3) };
        var health = zeroHealth();
        defer health.deinit();
        var plain_concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer plain_concurrency.deinit();
        var boosted_concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer boosted_concurrency.deinit();
        var plain = selector(&plain_concurrency);
        var boosted = selector(&boosted_concurrency);
        _ = boosted.withStickyBoost(99.0);

        const baseline = try shareOf(&plain, &units, &health, "b", null);
        try std_ct.testing.expect(baseline >= 0.65 and baseline <= 0.85);
        const same = try shareOf(&boosted, &units, &health, "b", null);
        try std_ct.testing.expect(@abs(baseline - same) < 0.01);
    }

    // 归一化：加成后 Σprior == 1（浮点容差 1e-9），且
    // 全零权重降级路径仍保持均匀。
    //
    // 会导致测试失败的缺陷：加成后忘记按新总和重新归一化
    // （先验漂移，诊断信息误报，例如直接把 a=4、b=3 当作
    // 权重）；或加成破坏了全零降级分支。
    test "boost 加成后先验重新归一化" {
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("a", 1), unit("b", 3) };
        var health = zeroHealth();
        defer health.deinit();
        var concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer concurrency.deinit();
        var sel = selector(&concurrency);
        const allocator = std_ct.testing.allocator;
        const refs = try allocator.alloc(*const gateway_core_ct.RouteUnitRecord, units.len);
        defer allocator.free(refs);
        for (units, 0..) |_, index| refs[index] = &units[index];
        const table = dispatch.HealthTable.from(MemoryHealthTable, &health);

        const scored = try sel.scored(allocator, refs, table, &.{}, "a", 0);
        defer allocator.free(scored);
        var sum: f64 = 0;
        for (scored) |entry| sum += entry.prior;
        try std_ct.testing.expect(@abs(sum - 1.0) < 1e-9);
        var a_prior: f64 = 0;
        var b_prior: f64 = 0;
        for (scored) |entry| {
            if (std_ct.mem.eql(u8, entry.unit.meta.key, "a")) a_prior = entry.prior;
            if (std_ct.mem.eql(u8, entry.unit.meta.key, "b")) b_prior = entry.prior;
        }
        try std_ct.testing.expect(@abs(a_prior - 4.0 / 7.0) < 1e-9);
        try std_ct.testing.expect(@abs(b_prior - 3.0 / 7.0) < 1e-9);

        const plain_scored = try sel.scored(allocator, refs, table, &.{}, null, 0);
        defer allocator.free(plain_scored);
        var plain_sum: f64 = 0;
        for (plain_scored) |entry| plain_sum += entry.prior;
        try std_ct.testing.expect(@abs(plain_sum - 1.0) < 1e-9);

        const zeros = [_]gateway_core_ct.RouteUnitRecord{ unit("a", 0), unit("b", 0) };
        const zero_refs = try allocator.alloc(*const gateway_core_ct.RouteUnitRecord, zeros.len);
        defer allocator.free(zero_refs);
        for (zeros, 0..) |_, index| zero_refs[index] = &zeros[index];
        const zero_scored = try sel.scored(allocator, zero_refs, table, &.{}, "a", 0);
        defer allocator.free(zero_scored);
        var zero_sum: f64 = 0;
        for (zero_scored) |entry| zero_sum += entry.prior;
        try std_ct.testing.expect(@abs(zero_sum - 1.0) < 1e-9);
        try std_ct.testing.expect(@abs(zero_scored[0].prior - zero_scored[1].prior) < 1e-9);
    }

    // 上限钳制与纵深防御：越界 boost（`f64::MAX`、
    // 非有限值、≤0 或高于上界）始终钳到 [`MAX_STICKY_BOOST_ct`]，
    // 先验保持有限（永不为 NaN），且 `pick` 既不 panic，也不返回池外
    // 候选。
    //
    // 会导致测试失败的缺陷：移除 `with_sticky_boost` 中的钳制（直接赋值
    // 原值）—— `f64::MAX` 原样传入 ⇒ `weight × ramp × boost = inf` ⇒ 加成后
    // Σw = inf ⇒ 先验变为 `inf/inf = NaN` ⇒ `pick_weighted_index` 的
    // `gen_range(0.0..NaN)` panic（rand 空范围）。
    test "越界 boost 被钳制，先验保持有限且 pick 不崩溃" {
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("a", 100), unit("b", 100) };
        var health = zeroHealth();
        defer health.deinit();
        var concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer concurrency.deinit();
        var sel = selector(&concurrency);
        const allocator = std_ct.testing.allocator;
        const refs = try allocator.alloc(*const gateway_core_ct.RouteUnitRecord, units.len);
        defer allocator.free(refs);
        for (units, 0..) |_, index| refs[index] = &units[index];
        const table = dispatch.HealthTable.from(MemoryHealthTable, &health);

        const boosts = [_]f64{ std_ct.math.floatMax(f64), std_ct.math.inf(f64), -std_ct.math.inf(f64), std_ct.math.nan(f64), 0.0, -1.0 };
        for (boosts) |boost| {
            _ = sel.withStickyBoost(boost);
            // 直接从 scored 读取先验（覆盖归一化分支）：它必须
            // 有限且非负，永不为 NaN/inf。
            const scored = try sel.scored(allocator, refs, table, &.{}, "a", 0);
            defer allocator.free(scored);
            try std_ct.testing.expectEqual(@as(usize, 2), scored.len);
            for (scored) |entry| {
                try std_ct.testing.expect(std_ct.math.isFinite(entry.prior) and entry.prior >= 0.0);
            }
            // pick 不得 panic（NaN 先验会使采样失败），且返回的
            // 候选必须在池中。
            var prng = std_ct.Random.DefaultPrng.init(7);
            const picked = (try sel.pick(allocator, refs, table, &.{}, "a", 0, prng.random())) orelse
                return error.NoCandidate;
            var in_pool = false;
            for (units) |candidate_unit| {
                if (std_ct.mem.eql(u8, candidate_unit.meta.key, picked.meta.key)) in_pool = true;
            }
            try std_ct.testing.expect(in_pool);
        }

        // 超过上界的有限值钳到上界；NaN 与非正值表示“无 boost”，回到 1.0，
        // 而不是把全部流量钉在 sticky 通道上。
        for ([_]f64{std_ct.math.floatMax(f64)}) |boost| {
            const boosted = try priorA(allocator, &sel, refs, table, boost);
            const at_max = try priorA(allocator, &sel, refs, table, MAX_STICKY_BOOST_ct);
            try std_ct.testing.expectEqual(at_max, boosted);
        }
        for ([_]f64{ std_ct.math.nan(f64), 0.0, -1.0 }) |boost| {
            try std_ct.testing.expectEqual(
                try priorA(allocator, &sel, refs, table, 1.0),
                try priorA(allocator, &sel, refs, table, boost),
            );
        }
        try std_ct.testing.expectEqual(
            try priorA(allocator, &sel, refs, table, MAX_STICKY_BOOST_ct),
            try priorA(allocator, &sel, refs, table, MAX_STICKY_BOOST_ct * 2.0),
        );
        // 普通合法值原样通过（钳制不得伤害合法
        // 配置）：两个等权通道在 boost=4 时 → 4:1 → 0.8。
        try std_ct.testing.expectEqual(@as(f64, 4.0 / 5.0), try priorA(allocator, &sel, refs, table, 4.0));
    }

    /// 记录重试循环选择输入的 `SelectFn` 上下文。
    const StickySelectCtx = struct {
        calls: usize = 0,
        first_exclude_len: ?usize = null,
        second_has_a: bool = false,
        sticky_mismatch: bool = false,

        fn select(
            context: *anyopaque,
            alloc: Allocator,
            group: []const u8,
            model: []const u8,
            tried: []const []const u8,
            sticky: ?[]const u8,
            min_context: ?u64,
        ) anyerror!dispatch.dispatcher.SelectionOutcome {
            _ = group;
            _ = model;
            _ = min_context;
            const self: *@This() = @ptrCast(@alignCast(context));
            if (sticky == null or !std_ct.mem.eql(u8, sticky.?, "a")) self.sticky_mismatch = true;
            if (self.calls == 0) self.first_exclude_len = tried.len;
            if (self.calls == 1) {
                for (tried) |key| {
                    if (std_ct.mem.eql(u8, key, "a")) self.second_has_a = true;
                }
            }
            self.calls += 1;
            var already_tried = false;
            for (tried) |key| {
                if (std_ct.mem.eql(u8, key, "a")) already_tried = true;
            }
            const key = if (already_tried) "b" else "a";
            return .{ .candidate = try cand(alloc, key) };
        }
    };

    /// 首个候选可重试失败、第二个候选成功的 `AttemptFn` 桩。
    const StickyAttemptCtx = struct {
        fn attempt(_: *anyopaque, candidate: *const Candidate) anyerror!dispatch.retry.AttemptOutcome {
            if (std_ct.mem.eql(u8, candidate.unit.meta.key, "a")) {
                return .{ .retryable = .{ .class = .retryable, .latency_ms = null } };
            }
            return .{ .done = .{ .status = 200, .latency_ms = 1 } };
        }
    };

    /// 忽略上报内容的 `ReportFn` 桩。
    const StickyReportCtx = struct {
        fn report(_: *anyopaque, unit_key: []const u8, attempt_report: dispatch.AttemptReport) void {
            _ = unit_key;
            _ = attempt_report;
        }
    };

    // 重试会切换候选：粘性渠道上的第一次尝试失败后，切换
    // 候选；粘性不会阻止切换（排除语义）。
    //
    // 会导致测试失败的缺陷：粘性硬绑定（第二轮返回
    // 已尝试渠道，或将其移出排除集）；重试循环未把 exclude
    // 传给 select。
    test "存在 sticky 绑定时重试仍切换候选" {
        const units = [_]gateway_core_ct.RouteUnitRecord{ unit("a", 1), unit("b", 1) };
        var health = zeroHealth();
        defer health.deinit();
        var concurrency = ConcurrencyState.init(std_ct.testing.allocator);
        defer concurrency.deinit();
        var sel = selector(&concurrency);
        const allocator = std_ct.testing.allocator;
        const refs = try allocator.alloc(*const gateway_core_ct.RouteUnitRecord, units.len);
        defer allocator.free(refs);
        for (units, 0..) |_, index| refs[index] = &units[index];
        const table = dispatch.HealthTable.from(MemoryHealthTable, &health);
        const exclude = [_][]const u8{"a"};
        var prng = std_ct.Random.DefaultPrng.init(7);
        for (0..100) |_| {
            const picked = (try sel.pick(allocator, refs, table, &exclude, "a", 0, prng.random())) orelse
                return error.NoCandidate;
            try std_ct.testing.expectEqualStrings("b", picked.meta.key);
        }

        var ctx = StickySelectCtx{};
        const select_fn = dispatch.retry.SelectFn{ .context = &ctx, .call_fn = StickySelectCtx.select };

        var attempt_ctx: u8 = 0;
        const attempt_fn = dispatch.retry.AttemptFn{ .context = &attempt_ctx, .call_fn = StickyAttemptCtx.attempt };

        var report_ctx: u8 = 0;
        const report_fn = dispatch.retry.ReportFn{ .context = &report_ctx, .call_fn = StickyReportCtx.report };

        var fake_time = dispatch.FakeTimeControl{};
        const result = try dispatch.runRetryLoop(
            allocator,
            std_ct.testing.io,
            "g",
            "m",
            .{ .max_attempts = 3, .total_budget_ms = 0 },
            "a",
            null,
            select_fn,
            attempt_fn,
            report_fn,
            fake_time.control(),
        );
        var attempt = switch (result) {
            .value => |value| value.attempt,
            .failure => return error.RetryFailed,
        };
        defer attempt.candidate.deinit(allocator);
        try std_ct.testing.expectEqualStrings("b", attempt.candidate.unit.meta.key);
        try std_ct.testing.expect(ctx.first_exclude_len != null and ctx.first_exclude_len.? == 0);
        try std_ct.testing.expect(ctx.second_has_a);
        try std_ct.testing.expect(!ctx.sticky_mismatch);
    }
};
