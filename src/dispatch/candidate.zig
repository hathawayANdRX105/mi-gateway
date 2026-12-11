//! 候选解析：将一个路由单元与其渠道组合成转发层所需的完整目标，
//! 后续无需再次查询目录。

const std = @import("std");
const gateway_core = @import("gateway_core");
const gateway_pipeline = @import("gateway_pipeline");

pub const status_enabled = gateway_core.status_enabled;
pub const Candidate = gateway_pipeline.SelectedRoute;

pub fn resolveCandidate(
    allocator: std.mem.Allocator,
    unit: *const gateway_core.RouteUnitRecord,
    channel: *const gateway_core.ChannelRecord,
) std.mem.Allocator.Error!?Candidate {
    const key = for (channel.keys) |channel_key| {
        if (channel_key.index == unit.key_index) break channel_key;
    } else return null;

    // 候选拥有全部深拷贝；任一后续分配失败都由 errdefer 回收已取得的字段。
    var candidate = Candidate{
        .unit = try unit.deepDupe(allocator),
        .secret = "",
        .base_url = "",
        .upstream_model = "",
        .provider_type = "",
        .settings = .{},
    };
    errdefer candidate.deinit(allocator);

    candidate.secret = try allocator.dupe(u8, key.secret);
    candidate.base_url = try allocator.dupe(u8, channel.base_url);
    candidate.upstream_model = try allocator.dupe(u8, unit.upstream_model);
    candidate.provider_type = try allocator.dupe(u8, channel.provider_type);
    candidate.settings = try channel.settings.deepDupe(allocator);
    if (unit.layer_strategy == .context and unit.context_window != 0) {
        const channel_window = channel.settings.context_window;
        candidate.settings.context_window = if (channel_window == 0)
            unit.context_window
        else
            @min(channel_window, unit.context_window);
    }

    return candidate;
}

const __colocated_test_namespace = @This();

// ---- 就近放置的测试，来源 dispatch/tests/dispatch.zig ----
pub const test_dispatch_tests_dispatch = struct {
    // 针对调度健康表、全局 P2C 选择、故障转移预算、候选解析、调度器与
    // 调度阶段的行为测试。

    const std_ct = @import("std");

    const gateway_core_ct = @import("gateway_core");

    const gateway_gate = @import("gateway_gate");

    const gateway_pipeline_ct = @import("gateway_pipeline");

    const dispatch = @import("root.zig");

    const Allocator = std_ct.mem.Allocator;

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
        groups: []const []const u8,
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
            .groups = groups,
            .settings = settings,
        };
    }

    fn channel(a: Allocator, key: []const u8, secret: []const u8, base_url: []const u8) !ChannelRecord {
        const keys = try a.alloc(ChannelKey, 1);
        keys[0] = .{ .index = 0, .secret = try a.dupe(u8, secret), .rpm_limit = 0 };
        const groups = try a.alloc([]const u8, 1);
        groups[0] = try a.dupe(u8, "default");
        return channelFrom(a, key, base_url, keys, groups, .{});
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
        concurrency: gateway_gate.concurrency.ConcurrencyState,
        dispatcher: dispatch.Dispatcher,

        fn init(a: Allocator, snapshot: ?*dispatch.Snapshot, clock: dispatch.Clock) !*Fixture {
            const self = try a.create(Fixture);
            self.health = MemoryHealthTable.initWithClock(a, .initial, clock);
            self.concurrency = gateway_gate.concurrency.ConcurrencyState.init(a);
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
        var concurrency = gateway_gate.concurrency.ConcurrencyState.init(a);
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
    // 候选
    // ---------------------------------------------------------------------------

    test "resolveCandidate 按 key_index 选密钥，越界返回 null" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const record = try unit(a, "g", "m", "ch1", 10, 1);
        const ch = try channel(a, "ch1", "sk-secret", "https://upstream.example");

        const resolved = (try dispatch.resolveCandidate(a, &record, &ch)) orelse return error.NoCandidate;
        try std_ct.testing.expectEqualStrings("sk-secret", resolved.secret);
        try std_ct.testing.expectEqualStrings("https://upstream.example", resolved.base_url);
        try std_ct.testing.expectEqualStrings("m", resolved.upstream_model);

        // key_index 越界 → null
        var out_of_range = record;
        out_of_range.key_index = 7;
        try std_ct.testing.expect((try dispatch.resolveCandidate(a, &out_of_range, &ch)) == null);
    }
};
