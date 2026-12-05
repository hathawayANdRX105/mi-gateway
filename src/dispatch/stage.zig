//! DispatchStage：粘性查询、上下文容量估算、候选选择，
//! 并将渠道归因信息写入共享请求上下文。

const std = @import("std");
const dispatcher = @import("dispatcher.zig");
const sticky_mod = @import("sticky.zig");
const gateway_pipeline = @import("gateway_pipeline");
const gateway_metering = @import("gateway_metering");

const Allocator = std.mem.Allocator;
const Stage = gateway_pipeline.Stage;
const StageRunOutcome = gateway_pipeline.StageRunOutcome;
const StageError = gateway_pipeline.StageError;

pub const DispatchStage = struct {
    dispatch: dispatcher.Dispatch,
    sticky: ?*sticky_mod.StickyTable = null,

    pub fn init(dispatch: dispatcher.Dispatch) DispatchStage {
        return .{ .dispatch = dispatch };
    }

    pub fn withStickyTable(self: *DispatchStage, table: *sticky_mod.StickyTable) *DispatchStage {
        self.sticky = table;
        return self;
    }

    pub fn name(_: *DispatchStage) []const u8 {
        return "dispatch";
    }

    pub fn stage(self: *DispatchStage) Stage {
        return Stage.from(DispatchStage, self);
    }

    pub fn stickyChannelFor(self: *DispatchStage, allocator: Allocator, ctx: *const gateway_pipeline.RequestCtx) Allocator.Error!?[]u8 {
        const table = self.sticky orelse return null;
        const public_model = ctx.requested_model orelse return null;
        var session_hint = ctx.session_hint;
        if (session_hint == null) {
            for (ctx.request.headers) |header| {
                if (std.ascii.eqlIgnoreCase(header.name, sticky_mod.session_header)) {
                    session_hint = header.value;
                    break;
                }
            }
        }
        const raw_body = switch (ctx.request.body) {
            .in_memory => |body| body,
            .on_disk => null,
        };
        var key = (try sticky_mod.StickyKey.fromRequest(allocator, public_model, session_hint, raw_body)) orelse return null;
        defer key.deinit(allocator);
        return table.lookup(&key, table.nowMs());
    }

    pub fn handle(self: *DispatchStage, ctx: *gateway_pipeline.RequestCtx) anyerror!StageRunOutcome {
        const group = if (ctx.token) |token| token.group else "";
        const public_model = ctx.requested_model orelse "";

        // `stickyChannelFor` 返回的粘性渠道键是本次调用拥有的副本；`select` 只借用它，
        // 成功/失败/中途出错都必须在这里释放。
        const sticky_channel_key = try self.stickyChannelFor(ctx.allocator, ctx);
        defer if (sticky_channel_key) |key| ctx.allocator.free(key);

        const min_context = switch (ctx.request.body) {
            .in_memory => |body| blk: {
                const prompt = try gateway_metering.estimate.estimatePromptTokens(ctx.allocator, body);
                break :blk prompt.tokens +| @as(u64, ctx.requested_max_tokens orelse 4096);
            },
            .on_disk => null,
        };

        const result = try self.dispatch.select(
            ctx.allocator,
            group,
            public_model,
            &.{},
            sticky_channel_key,
            min_context,
        );

        switch (result) {
            .candidate => |candidate| {
                const channel_key = candidate.unit.channel_key;
                if (ctx.route) |*previous| previous.deinit(ctx.allocator);
                ctx.route = candidate;

                ctx.selected_channel_key = try ctx.allocator.dupe(u8, channel_key);
                ctx.selected_channel_name = try self.dispatch.channelName(ctx.allocator, channel_key);

                return .{ .outcome = .proceed };
            },
            .failure => |dispatch_error| return .{ .failure = try mapDispatchError(ctx.allocator, dispatch_error) },
        }
    }
};

fn mapDispatchError(allocator: Allocator, dispatch_error: dispatcher.DispatchError) Allocator.Error!StageError {
    _ = allocator;
    return switch (dispatch_error) {
        .snapshot_not_ready => .not_ready,
        .model_unknown => |failure| .{ .no_route = .{ .group = failure.group, .model = failure.model } },
        .all_unavailable => |failure| .{ .unavailable = .{
            .group = failure.group,
            .model = failure.model,
            .retry_after_ms = failure.retry_after_ms,
        } },
        .budget_exhausted => |failure| .{ .unavailable = .{
            .group = failure.group,
            .model = failure.model,
            .retry_after_ms = failure.retry_after_ms,
        } },
        .rate_limited => .rate_limited,
    };
}

const __colocated_test_namespace = @This();

// ---- 就近放置的测试，来源 dispatch/tests/assemble.zig ----
const test_dispatch_tests_assemble = struct {
    // 在 dispatch 模块的导入边界内，对门链 + 调度 + 转发 + 协议出口形态
    // 做装配集成测试。
    //
    // 验证最短流水线链路 —— `GateChain`（空）→ `DispatchStage` → 转发出口 →
    // 协议桥 —— 能让一个请求完整运行并产生响应，且渠道归因信息能保留到
    // 响应扩展中。
    //
    // Rust 原版向 `ForwardStage` 注入模拟 `Egress`。Zig 移植版尚未把
    // `ForwardStage`/`ProtocolBridgeStage` 拆进本模块的导入边界，因此这里
    // 的两个中间阶段沿用 Rust 测试思路中的测试替身：一个转发阶段产生固定
    // 上游响应，一个桥接阶段把 `ctx.upstream` 打包进最终响应。它们之前的
    // 所有阶段（门链、调度器、调度阶段）和之后的流水线归因均使用真实实现。
    //
    // 从 Rust `crates/gateway-dispatch/tests/assemble.rs` 移植。

    const std_ct = @import("std");

    const gateway_core = @import("gateway_core");

    const gateway_gate = @import("gateway_gate");

    const gateway_pipeline_ct = @import("gateway_pipeline");

    const dispatch = @import("root.zig");

    // ---------------------------------------------------------------------------
    // 模拟出口 / 协议桥
    // ---------------------------------------------------------------------------

    /// 模拟上游：始终返回 200 和固定的 JSON 响应体。
    const MockForwardStage = struct {
        expected_channel_key: []const u8 = "ch1",
        calls: u32 = 0,

        pub fn name(_: *MockForwardStage) []const u8 {
            return "forward";
        }

        pub fn handle(self: *MockForwardStage, ctx: *gateway_pipeline_ct.RequestCtx) anyerror!gateway_pipeline_ct.StageRunOutcome {
            const route = ctx.route orelse return error.MissingRoute;
            if (!std_ct.mem.eql(u8, route.unit.channel_key, self.expected_channel_key)) return error.WrongChannel;
            if (route.secret.len == 0 or route.base_url.len == 0) return error.IncompleteCandidate;
            self.calls += 1;
            // 真实的转发阶段会调用上游，并在桥接阶段打包前把响应体转换成
            // 入站协议。
            ctx.upstream = .{ .status = 200, .body = "{\"choices\":[]}" };
            return .{ .outcome = .proceed };
        }
    };

    /// 将已转换的上游响应打包进最终响应 —— 契约与
    /// `protocol_bridge.stage.ProtocolBridgeStage` 的成功路径相同。
    const MockProtocolBridgeStage = struct {
        pub fn name(_: *MockProtocolBridgeStage) []const u8 {
            return "protocol-bridge";
        }

        pub fn handle(_: *MockProtocolBridgeStage, ctx: *gateway_pipeline_ct.RequestCtx) anyerror!gateway_pipeline_ct.StageRunOutcome {
            const upstream = ctx.upstream orelse return error.NoUpstreamResponse;
            ctx.upstream = null;
            const headers = try ctx.allocator.alloc(gateway_pipeline_ct.Header, 1);
            headers[0] = .{ .name = "content-type", .value = "application/json" };
            return .{ .outcome = .{ .short_circuit = .{
                .status = upstream.status,
                .headers = headers,
                .body = .{ .bytes = upstream.body },
            } } };
        }
    };

    // ---------------------------------------------------------------------------
    // 测试夹具
    // ---------------------------------------------------------------------------

    fn mkSnapshot(a: Allocator) !*dispatch.Snapshot {
        const snapshot = try a.create(dispatch.Snapshot);
        snapshot.* = dispatch.Snapshot.init(a);

        const unit = gateway_core.RouteUnitRecord{
            .meta = .{
                .key = try a.dupe(u8, "u1"),
                .schema_version = 1,
                .logical_version = 1,
                .origin = try a.dupe(u8, "test"),
                .updated_at = .epoch,
            },
            .group = try a.dupe(u8, "default"),
            .public_model = try a.dupe(u8, "gpt-4o"),
            .channel_key = try a.dupe(u8, "ch1"),
            .key_index = 0,
            .upstream_model = try a.dupe(u8, "gpt-4o"),
            .weight = 10,
            .status = gateway_core.status_enabled,
        };
        try snapshot.addUnit(unit);

        const keys = try a.alloc(gateway_core.ChannelKey, 1);
        keys[0] = .{ .index = 0, .secret = try a.dupe(u8, "sk-test"), .rpm_limit = 0 };
        const groups = try a.alloc([]const u8, 1);
        groups[0] = try a.dupe(u8, "default");
        try snapshot.setChannel(.{
            .meta = .{
                .key = try a.dupe(u8, "ch1"),
                .schema_version = 1,
                .logical_version = 1,
                .origin = try a.dupe(u8, "test"),
                .updated_at = .epoch,
            },
            .name = try a.dupe(u8, "ch1"),
            .provider_type = try a.dupe(u8, "openai"),
            .base_url = try a.dupe(u8, "https://upstream.example"),
            .keys = keys,
            .max_concurrency = 10,
            .status = gateway_core.status_enabled,
            .groups = groups,
            .settings = .{},
        });
        return snapshot;
    }

    fn mkCtx(a: Allocator) !gateway_pipeline_ct.RequestCtx {
        var ctx = try gateway_pipeline_ct.RequestCtx.fromParts(
            a,
            "POST",
            "/v1/chat/completions",
            &.{},
            "{\"model\":\"gpt-4o\"}",
            "127.0.0.1",
        );
        ctx.token = .{
            .id = "tok-1",
            .user_key = "user-test",
            .group = "default",
            .enabled = true,
            .allowed_models = null,
            .auth_version = 1,
        };
        ctx.requested_model = "gpt-4o";
        return ctx;
    }

    const Fixture = struct {
        health: dispatch.MemoryHealthTable,
        concurrency: gateway_gate.concurrency.ConcurrencyState,
        dispatcher: dispatch.Dispatcher,

        fn init(a: Allocator, snapshot: *dispatch.Snapshot) !*Fixture {
            const self = try a.create(Fixture);
            self.health = dispatch.MemoryHealthTable.init(a, std_ct.testing.io);
            self.concurrency = gateway_gate.concurrency.ConcurrencyState.init(a);
            self.dispatcher = dispatch.Dispatcher.init(a, snapshot, &self.health, &self.concurrency, std_ct.testing.io);
            return self;
        }

        fn deinit(self: *Fixture) void {
            self.dispatcher.deinit();
            self.concurrency.deinit();
            self.health.deinit();
        }
    };

    // ---------------------------------------------------------------------------
    // 测试
    // ---------------------------------------------------------------------------

    test "完整链路经协议桥返回响应并保留渠道归因" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        // 组装四阶段链路
        var gate = gateway_gate.GateChain.init(a); // 空门链 → 直接放行
        defer gate.deinit();
        var fixture = try Fixture.init(a, try mkSnapshot(a));
        defer fixture.deinit();
        var dispatch_stage = dispatch.DispatchStage.init(fixture.dispatcher.dispatch());
        var forward_stage = MockForwardStage{ .expected_channel_key = "ch1" };
        var bridge = MockProtocolBridgeStage{};

        var pipe = gateway_pipeline_ct.Pipeline.init(a);
        defer pipe.deinit();
        _ = try pipe.push(gateway_gate.GateChain, &gate);
        _ = try pipe.push(dispatch.DispatchStage, &dispatch_stage);
        _ = try pipe.push(MockForwardStage, &forward_stage);
        _ = try pipe.push(MockProtocolBridgeStage, &bridge);

        const result = try pipe.run(try mkCtx(a));

        try std_ct.testing.expect(result == .response);
        var response = result.response;
        defer response.deinit();
        try std_ct.testing.expectEqual(@as(u16, 200), response.status);
        try std_ct.testing.expectEqual(@as(u32, 1), forward_stage.calls);
        try std_ct.testing.expect(response.body == .bytes);
        try std_ct.testing.expectEqualStrings("{\"choices\":[]}", response.body.bytes);
        try std_ct.testing.expectEqualStrings("application/json", response.header("content-type").?);

        // 运行返回前必须把 Dispatch 选中的渠道打包进响应（覆盖流式与非流式
        // 出口）—— 链路外的用量中间件从这里读取渠道归因信息。
        const attribution = response.attribution orelse return error.MissingAttribution;
        try std_ct.testing.expectEqualStrings("ch1", attribution.channel_key);
        try std_ct.testing.expectEqualStrings("ch1", attribution.channel_name);
        try std_ct.testing.expectEqualStrings("gpt-4o", attribution.model);
    }

    test "门链拒绝请求时短路返回 401" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        // 会拒绝请求的门（AuthGate 使用空 token 快照 → InvalidApiKey
        // 短路返回 401）。
        const shared = try gateway_core.gate.SharedSnapshot(gateway_gate.TokenSnapshot).init(
            a,
            gateway_gate.TokenSnapshot.init(a),
        );
        defer shared.deinit();
        var auth = gateway_gate.AuthGate.init(shared);
        var gate = gateway_gate.GateChain.init(a);
        defer gate.deinit();
        _ = try gate.push(gateway_gate.AuthGate, &auth);

        var pipe = gateway_pipeline_ct.Pipeline.init(a);
        defer pipe.deinit();
        _ = try pipe.push(gateway_gate.GateChain, &gate);

        const result = try pipe.run(try mkCtx(a));
        try std_ct.testing.expect(result == .response);
        var response = result.response;
        defer response.deinit();
        try std_ct.testing.expectEqual(@as(u16, 401), response.status);
    }
};
test {
    std.testing.refAllDecls(test_dispatch_tests_assemble);
}

// ---- 就近放置的测试，来源 dispatch/tests/dispatch.zig ----
const test_dispatch_tests_dispatch = struct {
    // 针对调度健康表、全局 P2C 选择、故障转移预算、候选解析、调度器与
    // 调度阶段的行为测试。
    //
    // 从 Rust `crates/gateway-dispatch/tests/dispatch.rs` 移植。

    const std_ct = @import("std");

    const gateway_core = @import("gateway_core");

    const gateway_gate = @import("gateway_gate");

    const gateway_pipeline_ct = @import("gateway_pipeline");

    const dispatch = @import("root.zig");

    const RouteUnitRecord = gateway_core.RouteUnitRecord;

    const ChannelRecord = gateway_core.ChannelRecord;

    const ChannelKey = gateway_core.ChannelKey;

    const ChannelSettings = gateway_core.ChannelSettings;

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

    fn meta(a: Allocator, key: []const u8) !gateway_core.SyncMeta {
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
            .status = gateway_core.status_enabled,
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
            .unit = try unit(a, "g", "m", key, 10, gateway_core.status_enabled),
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
    // 调度阶段的渠道归因
    // ---------------------------------------------------------------------------

    test "DispatchStage 填充选中渠道字段" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const units = [_]RouteUnitRecord{try unit(a, "g", "m", "ch1", 10, 1)};
        const channels = [_]ChannelRecord{try channel(a, "ch1", "s1", "https://u1")};

        var fixture = try Fixture.init(a, try snapshotWith(a, &units, &channels), .{ .real = std_ct.testing.io });
        defer fixture.deinit();

        var ctx = try gateway_pipeline_ct.RequestCtx.fromParts(
            a,
            "POST",
            "/v1/chat/completions",
            &.{},
            "{\"model\":\"m\"}",
            "127.0.0.1",
        );
        defer ctx.deinit();
        ctx.token = .{
            .id = "tok-1",
            .user_key = "user-test",
            .group = "g",
            .enabled = true,
            .allowed_models = null,
            .auth_version = 1,
        };
        ctx.requested_model = "m";

        var stage = dispatch.DispatchStage.init(fixture.dispatcher.dispatch());
        const result = try stage.handle(&ctx);
        try std_ct.testing.expect(result == .outcome);
        try std_ct.testing.expect(result.outcome == .proceed);
        try std_ct.testing.expectEqualStrings("ch1", ctx.selected_channel_key.?);
        // channel() 辅助函数中 name = key，因此查询会返回相同的名称。
        try std_ct.testing.expectEqualStrings("ch1", ctx.selected_channel_name.?);
    }
};
test {
    std.testing.refAllDecls(test_dispatch_tests_dispatch);
}

// ---- 就近放置的测试，来源 dispatch/tests/sticky_table.zig ----
const test_dispatch_tests_sticky_table = struct {
    // 粘性键构造、TTL/容量行为，以及 DispatchStage 的查找接线。

    const std_ct = @import("std");

    const dispatch = @import("root.zig");

    const pipeline = @import("gateway_pipeline");

    const t0: u64 = 1_000_000;

    const body = "{\"model\":\"gpt-4o\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}";

    fn fpKey(a: std_ct.mem.Allocator, model: []const u8, payload: []const u8) !dispatch.StickyKey {
        return (try dispatch.StickyKey.fromRequest(a, model, null, payload)).?;
    }

    fn sidKey(a: std_ct.mem.Allocator, model: []const u8, sid: []const u8) !dispatch.StickyKey {
        return (try dispatch.StickyKey.fromRequest(a, model, sid, null)).?;
    }

    fn table(a: std_ct.mem.Allocator, now: *const u64, ttl: u64, capacity: usize) dispatch.StickyTable {
        return dispatch.StickyTable.initWithClock(a, std_ct.testing.io, dispatch.Clock.fixed(now), ttl, capacity);
    }

    fn stageRequest(a: std_ct.mem.Allocator, model: []const u8, payload: []const u8, hint: ?[]const u8, header: ?[]const u8) !pipeline.RequestCtx {
        const headers = if (header != null) try a.alloc(pipeline.Header, 1) else try a.alloc(pipeline.Header, 0);
        if (header) |value| headers[0] = .{ .name = "x-session-id", .value = value };
        var ctx = try pipeline.RequestCtx.fromParts(a, "POST", "/v1/chat/completions", headers, payload, "127.0.0.1");
        ctx.requested_model = model;
        ctx.session_hint = hint;
        return ctx;
    }

    test "未挂载粘性表时不返回粘性渠道" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var stage = dispatch.DispatchStage.init(undefined);
        var ctx = try stageRequest(a, "gpt", body, "s", null);
        defer ctx.deinit();
        try std_ct.testing.expect((try stage.stickyChannelFor(a, &ctx)) == null);
    }

    test "DispatchStage 支持会话提示及请求头回退命中" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var now = t0;
        var sticky = table(a, &now, 100, 10);
        defer sticky.deinit();
        try sticky.bind(try sidKey(a, "gpt", "field"), "ch-field");
        try sticky.bind(try sidKey(a, "gpt", "header"), "ch-header");
        var stage = dispatch.DispatchStage.init(undefined);
        _ = stage.withStickyTable(&sticky);
        var by_field = try stageRequest(a, "gpt", body, "field", "header");
        defer by_field.deinit();
        const field_hit = (try stage.stickyChannelFor(a, &by_field)).?;
        defer a.free(field_hit);
        try std_ct.testing.expectEqualStrings("ch-field", field_hit);
        var by_header = try stageRequest(a, "gpt", body, null, "header");
        defer by_header.deinit();
        const header_hit = (try stage.stickyChannelFor(a, &by_header)).?;
        defer a.free(header_hit);
        try std_ct.testing.expectEqualStrings("ch-header", header_hit);
    }

    test "DispatchStage 回退到请求体指纹，磁盘体或缺失模型时不粘性" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var now = t0;
        var sticky = table(a, &now, 100, 10);
        defer sticky.deinit();
        const key = try fpKey(a, "gpt", body);
        try sticky.bind(key, "ch");
        var stage = dispatch.DispatchStage.init(undefined);
        _ = stage.withStickyTable(&sticky);
        var ctx = try stageRequest(a, "gpt", body, null, null);
        defer ctx.deinit();
        const hit = (try stage.stickyChannelFor(a, &ctx)).?;
        defer a.free(hit);
        try std_ct.testing.expectEqualStrings("ch", hit);

        var disk = try stageRequest(a, "gpt", body, null, null);
        defer disk.deinit();
        disk.request.body = .{ .on_disk = .{ .path = "/tmp/unused", .len = 1 } };
        try std_ct.testing.expect((try stage.stickyChannelFor(a, &disk)) == null);
        var no_model = try stageRequest(a, "", body, null, null);
        defer no_model.deinit();
        no_model.requested_model = null;
        try std_ct.testing.expect((try stage.stickyChannelFor(a, &no_model)) == null);
    }
};
test {
    std.testing.refAllDecls(test_dispatch_tests_sticky_table);
}
