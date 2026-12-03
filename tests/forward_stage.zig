const std = @import("std");
const gateway_core = @import("gateway_core");
const gateway_dispatch = @import("gateway_dispatch");
const gateway_gate = @import("gateway_gate");
const gateway_pipeline = @import("gateway_pipeline");
const gateway_protocol_bridge = @import("gateway_protocol_bridge");
const forward = @import("gateway_forward");

const Allocator = std.mem.Allocator;
const ForwardStage = forward.ForwardStage;

const test_forward_stage_tests_stage = struct {
    const std_ct = std;
    const testing = std_ct.testing;
    const pipeline_types = gateway_pipeline;

    const now_ms: u64 = 1_700_000_000_000;

    const FirstSelector = struct {
        pub fn pick(
            _: *FirstSelector,
            _: Allocator,
            units: []const *const gateway_core.RouteUnitRecord,
            _: gateway_dispatch.HealthTable,
            exclude: []const []const u8,
            _: ?[]const u8,
            _: u64,
            _: std_ct.Random,
        ) Allocator.Error!?*const gateway_core.RouteUnitRecord {
            for (units) |candidate| {
                var skipped = false;
                for (exclude) |key| {
                    if (std_ct.mem.eql(u8, candidate.meta.key, key)) {
                        skipped = true;
                        break;
                    }
                }
                if (!skipped) return candidate;
            }
            return null;
        }
    };

    const StubBody = struct {
        chunks: []const []const u8 = &.{},
        index: usize = 0,
        deinit_calls: usize = 0,

        pub fn next(self: *StubBody) anyerror!?[]const u8 {
            if (self.index == self.chunks.len) return null;
            const chunk = self.chunks[self.index];
            self.index += 1;
            return chunk;
        }

        pub fn deinit(self: *StubBody) void {
            self.deinit_calls += 1;
        }
    };

    const ScriptedEgress = struct {
        fail_first: ?u16 = null,
        always_fail: bool = false,
        stream: bool = false,
        calls: usize = 0,
        last_url: []const u8 = "",
        last_body: []const u8 = "",
        saw_client_secret: bool = false,
        saw_authorization: bool = false,
        saw_client_header: bool = false,
        response_body: StubBody = .{},

        pub fn egress(self: *ScriptedEgress) forward.Egress {
            return forward.Egress.from(ScriptedEgress, self);
        }

        pub fn execute(
            self: *ScriptedEgress,
            allocator: Allocator,
            _: []const u8,
            url: []const u8,
            headers: []const pipeline_types.Header,
            body: []const u8,
            _: *const gateway_core.Timeouts,
        ) anyerror!forward.ForwardedResponse {
            self.calls += 1;
            self.last_url = try allocator.dupe(u8, url);
            self.last_body = try allocator.dupe(u8, body);
            for (headers) |header| {
                if (std_ct.ascii.eqlIgnoreCase(header.name, "authorization")) {
                    self.saw_authorization = true;
                    if (std_ct.mem.indexOf(u8, header.value, "client-secret") != null) self.saw_client_secret = true;
                }
                if (std_ct.ascii.eqlIgnoreCase(header.name, "x-client")) self.saw_client_header = true;
            }

            const failed = self.always_fail or (self.calls == 1 and self.fail_first != null);
            const status: u16 = if (failed) self.fail_first orelse 500 else 200;
            const chunks: []const []const u8 = if (self.stream)
                &.{ "data: one\n\n", "data: [DONE]\n\n" }
            else if (failed)
                &.{"{\"error\":\"upstream failed\"}"}
            else
                &.{"{\"choices\":[]}"};
            self.response_body = .{ .chunks = chunks };
            return .{
                .status = status,
                .content_type = if (self.stream) "text/event-stream" else "application/json",
                .retry_after_ms = null,
                .body = pipeline_types.ByteStream.from(StubBody, &self.response_body),
            };
        }
    };

    const Fixture = struct {
        allocator: Allocator,
        health: gateway_dispatch.MemoryHealthTable,
        concurrency: gateway_gate.ConcurrencyState,
        dispatcher: gateway_dispatch.Dispatcher,
        selector: FirstSelector = .{},
        formats: gateway_protocol_bridge.FormatRegistry,
        retry_policy: *gateway_core.gate.SharedSnapshot(gateway_core.RetryPolicy),
        token_budget: *gateway_dispatch.TokenBudgetState,
        stage: ForwardStage,

        fn init(a: Allocator, egress_executor: *ScriptedEgress) !*Fixture {
            const snapshot = try a.create(gateway_core.Snapshot);
            snapshot.* = gateway_core.Snapshot.init(a);
            try snapshot.addUnit(try unit(a, "a"));
            try snapshot.addUnit(try unit(a, "b"));
            try snapshot.setChannel(try channel(a, "a"));
            try snapshot.setChannel(try channel(a, "b"));

            const self = try a.create(Fixture);
            self.* = .{
                .allocator = a,
                .health = gateway_dispatch.MemoryHealthTable.initWithClock(a, .initial, .fixed(&now_ms)),
                .concurrency = gateway_gate.ConcurrencyState.init(a),
                .dispatcher = gateway_dispatch.Dispatcher.initWithClock(a, snapshot, &self.health, &self.concurrency, .fixed(&now_ms)),
                .formats = gateway_protocol_bridge.FormatRegistry.init(a),
                .retry_policy = try gateway_core.gate.SharedSnapshot(gateway_core.RetryPolicy).init(a, .{
                    .max_attempts = 2,
                    .total_budget_ms = 0,
                }),
                .token_budget = gateway_dispatch.TokenBudgetState.initWithClock(a, std_ct.testing.io, .fixed(&now_ms)),
                .stage = undefined,
            };
            _ = self.dispatcher.withSelector(gateway_dispatch.Selector.from(FirstSelector, &self.selector));
            try self.concurrency.setGlobalCapacity(1);
            self.token_budget.setGlobalDefault(1_000);
            _ = self.dispatcher.withTokenBudget(self.token_budget);
            self.stage = ForwardStage.init(
                std_ct.testing.io,
                egress_executor.egress(),
                &self.formats,
                &self.dispatcher,
                self.retry_policy,
                .initial,
                &self.concurrency,
                self.token_budget,
            );
            return self;
        }

        fn deinit(self: *Fixture) void {
            self.token_budget.deinit();
            self.allocator.destroy(self.token_budget);
            self.retry_policy.deinit();
            self.dispatcher.deinit();
            self.concurrency.deinit();
            self.health.deinit();
            self.formats.deinit();
        }
    };

    fn meta(a: Allocator, key: []const u8) !gateway_core.SyncMeta {
        return .{
            .key = try a.dupe(u8, key),
            .schema_version = 1,
            .logical_version = 1,
            .origin = try a.dupe(u8, "test"),
            .updated_at = .epoch,
        };
    }

    fn unit(a: Allocator, key: []const u8) !gateway_core.RouteUnitRecord {
        return .{
            .meta = try meta(a, key),
            .group = try a.dupe(u8, "default"),
            .public_model = try a.dupe(u8, "public"),
            .channel_key = try a.dupe(u8, key),
            .key_index = 0,
            .upstream_model = try a.dupe(u8, "real"),
            .weight = 10,
            .status = 1,
        };
    }

    fn channel(a: Allocator, key: []const u8) !gateway_core.ChannelRecord {
        const keys = try a.alloc(gateway_core.ChannelKey, 1);
        keys[0] = .{ .index = 0, .secret = try a.dupe(u8, "secret"), .rpm_limit = 0 };
        const groups = try a.alloc([]const u8, 1);
        groups[0] = try a.dupe(u8, "default");
        return .{
            .meta = try meta(a, key),
            .name = try a.dupe(u8, key),
            .provider_type = try a.dupe(u8, "openai"),
            .base_url = try std_ct.fmt.allocPrint(a, "http://{s}", .{key}),
            .keys = keys,
            .max_concurrency = 1,
            .status = 1,
            .groups = groups,
            .settings = .{},
        };
    }

    fn request(a: Allocator, stream: bool) !pipeline_types.RequestCtx {
        const body = if (stream)
            "{\"model\":\"public\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}],\"stream\":true}"
        else
            "{\"model\":\"public\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}";
        const headers = try a.alloc(pipeline_types.Header, 2);
        headers[0] = .{ .name = "authorization", .value = "Bearer client-secret" };
        headers[1] = .{ .name = "x-client", .value = "kept" };
        var ctx = try pipeline_types.RequestCtx.fromParts(a, "POST", "/v1/chat/completions", headers, body, "127.0.0.1");
        ctx.token = .{
            .id = "token-1",
            .user_key = "user-1",
            .group = "default",
            .enabled = true,
            .allowed_models = null,
            .auth_version = 1,
        };
        ctx.requested_model = "public";
        return ctx;
    }

    test "非流式成功重写 model 并清理客户端认证头" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var egress_executor = ScriptedEgress{};
        const fixture = try Fixture.init(a, &egress_executor);
        defer fixture.deinit();
        var ctx = try request(a, false);
        defer ctx.deinit();

        const result = try fixture.stage.handle(&ctx);
        try testing.expect(result.outcome == .proceed);
        try testing.expectEqualStrings("{\"choices\":[]}", ctx.upstream.?.body);
        try testing.expect(!egress_executor.saw_client_secret);
        try testing.expect(egress_executor.saw_client_header);
        try testing.expect(std_ct.mem.indexOf(u8, egress_executor.last_body, "\"real\"") != null);
        try testing.expectEqual(@as(?usize, 1), fixture.concurrency.availableGlobalPermits());
        try testing.expectEqual(@as(?usize, 1), fixture.concurrency.availablePermits("a"));
        try testing.expectEqual(@as(u64, 0), fixture.token_budget.inflight("a"));
    }

    test "首渠道 500 后切换到第二渠道" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var egress_executor = ScriptedEgress{ .fail_first = 500 };
        const fixture = try Fixture.init(a, &egress_executor);
        defer fixture.deinit();
        var ctx = try request(a, false);
        defer ctx.deinit();

        const result = try fixture.stage.handle(&ctx);
        try testing.expect(result.outcome == .proceed);
        try testing.expectEqual(@as(usize, 2), egress_executor.calls);
        try testing.expectEqualStrings("http://b/v1/chat/completions", egress_executor.last_url);
        try testing.expectEqual(@as(u64, 0), fixture.token_budget.inflight("a"));
        try testing.expectEqual(@as(u64, 0), fixture.token_budget.inflight("b"));
    }

    test "首渠道 401 后切换到第二渠道" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var egress_executor = ScriptedEgress{ .fail_first = 401 };
        const fixture = try Fixture.init(a, &egress_executor);
        defer fixture.deinit();
        var ctx = try request(a, false);
        defer ctx.deinit();

        const result = try fixture.stage.handle(&ctx);
        try testing.expect(result.outcome == .proceed);
        try testing.expectEqual(@as(usize, 2), egress_executor.calls);
        try testing.expectEqualStrings("http://b/v1/chat/completions", egress_executor.last_url);
    }

    test "全部候选失败保留最后的上游状态" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var egress_executor = ScriptedEgress{ .always_fail = true };
        const fixture = try Fixture.init(a, &egress_executor);
        defer fixture.deinit();
        var ctx = try request(a, false);
        defer ctx.deinit();

        const result = try fixture.stage.handle(&ctx);
        try testing.expect(result.outcome == .proceed);
        const failure = ctx.stage_error orelse return error.ExpectedStageError;
        try testing.expect(failure == .normalized);
        try testing.expectEqual(@as(u16, 500), failure.normalized.status);
        try testing.expectEqual(@as(?usize, 1), fixture.concurrency.availableGlobalPermits());
        try testing.expectEqual(@as(u64, 0), fixture.token_budget.inflight("a"));
        try testing.expectEqual(@as(u64, 0), fixture.token_budget.inflight("b"));
    }

    test "SSE 原样透传且资源随流释放" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var egress_executor = ScriptedEgress{ .stream = true };
        const fixture = try Fixture.init(a, &egress_executor);
        defer fixture.deinit();
        var ctx = try request(a, true);
        defer ctx.deinit();

        const result = try fixture.stage.handle(&ctx);
        const pipe = result.outcome.stream;
        try testing.expectEqualStrings("text/event-stream", pipe.content_type);
        try testing.expect(pipe.retain_hold);
        try testing.expectEqual(@as(?usize, 0), fixture.concurrency.availableGlobalPermits());
        try testing.expectEqual(@as(?usize, 0), fixture.concurrency.availablePermits("a"));
        try testing.expect(fixture.token_budget.inflight("a") > 0);

        try testing.expectEqualStrings("data: one\n\n", (try pipe.body.next()).?);
        try testing.expectEqualStrings("data: [DONE]\n\n", (try pipe.body.next()).?);
        try testing.expect((try pipe.body.next()) == null);
        try testing.expectEqual(@as(?usize, 1), fixture.concurrency.availableGlobalPermits());
        try testing.expectEqual(@as(?usize, 1), fixture.concurrency.availablePermits("a"));
        try testing.expectEqual(@as(u64, 0), fixture.token_budget.inflight("a"));
        pipe.body.deinit();
        pipe.body.deinit();
        try testing.expectEqual(@as(usize, 1), egress_executor.response_body.deinit_calls);
    }
};

test {
    std.testing.refAllDecls(test_forward_stage_tests_stage);
}
