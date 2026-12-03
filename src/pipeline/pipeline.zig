//! 有序阶段编排：在缓冲与流式退出路径上，预扣恰好清理一次，并保留响应归属信息。

const std = @import("std");
const gateway_core = @import("gateway_core");
const ctx_mod = @import("ctx.zig");
const stage_mod = @import("stage.zig");
const held_stream = @import("held_stream.zig");

const Allocator = std.mem.Allocator;

pub const PipelineRunOutcome = union(enum) {
    response: ctx_mod.Response,
    failure: stage_mod.StageError,
};

pub const Pipeline = struct {
    allocator: Allocator,
    stages: std.ArrayListUnmanaged(stage_mod.Stage) = .empty,
    ledger: ?gateway_core.Ledger = null,

    pub fn init(allocator: Allocator) Pipeline {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Pipeline) void {
        self.stages.deinit(self.allocator);
    }

    pub fn withLedger(self: *Pipeline, ledger: ?gateway_core.Ledger) *Pipeline {
        self.ledger = ledger;
        return self;
    }

    pub fn pushShared(self: *Pipeline, stage: stage_mod.Stage) Allocator.Error!*Pipeline {
        try self.stages.append(self.allocator, stage);
        return self;
    }

    pub fn push(self: *Pipeline, comptime T: type, instance: *T) Allocator.Error!*Pipeline {
        return self.pushShared(stage_mod.Stage.from(T, instance));
    }

    pub fn len(self: *const Pipeline) usize {
        return self.stages.items.len;
    }

    pub fn isEmpty(self: *const Pipeline) bool {
        return self.stages.items.len == 0;
    }

    /// 按声明顺序执行阶段。第一个领域错误、短路或流会终止链；后续阶段不会调用。
    pub fn run(self: *Pipeline, request: ctx_mod.RequestCtx) anyerror!PipelineRunOutcome {
        var request_ctx = request;
        defer request_ctx.deinit();

        for (self.stages.items) |stage| {
            const result = stage.handle(&request_ctx) catch |err| {
                self.releasePendingHold(&request_ctx);
                return err;
            };
            switch (result) {
                .failure => |stage_error| {
                    self.releasePendingHold(&request_ctx);
                    return .{ .failure = stage_error };
                },
                .outcome => |outcome| switch (outcome) {
                    .proceed => {},
                    .short_circuit => |response| {
                        self.releasePendingHold(&request_ctx);
                        return .{ .response = try self.attachAttribution(&request_ctx, response) };
                    },
                    .stream => |stream| {
                        // 流建立后请求上下文立即销毁。转发阶段可把预扣交给
                        // 响应流；否则仍在本分支退款，分配失败也不会漏账。
                        var pipe_stream = stream;
                        var body = pipe_stream.body;
                        errdefer body.deinit();
                        if (pipe_stream.retain_hold) {
                            if (request_ctx.hold) |hold| {
                                const state = held_stream.HeldBodyStream.create(
                                    request_ctx.allocator,
                                    body,
                                    hold,
                                    self.ledger,
                                ) catch |err| {
                                    self.releasePendingHold(&request_ctx);
                                    return err;
                                };
                                request_ctx.hold = null;
                                body = state.stream();
                                pipe_stream.body = body;
                            }
                        } else {
                            self.releasePendingHold(&request_ctx);
                        }

                        const response = try pipe_stream.toResponse(request_ctx.allocator);
                        return .{ .response = try self.attachAttribution(&request_ctx, response) };
                    },
                },
            }
        }

        self.releasePendingHold(&request_ctx);

        return .{ .failure = .{ .internal = try std.fmt.allocPrint(
            request_ctx.allocator,
            "pipeline ended without producing a response (stages={d})",
            .{self.stages.items.len},
        ) } };
    }

    /// 在预扣的键被释放前消费并释放该预扣。对已消费的预扣调用此函数是空操作，
    /// 可避免闸门在流水线自身最终清理前拒绝时发生重复退款。
    fn releasePendingHold(self: *Pipeline, request: *ctx_mod.RequestCtx) void {
        const hold = request.hold orelse return;
        request.hold = null;

        if (self.ledger) |ledger| ledger.release(&hold);
        hold.deinit(request.allocator);
    }

    fn attachAttribution(
        self: *Pipeline,
        request: *const ctx_mod.RequestCtx,
        response: ctx_mod.Response,
    ) Allocator.Error!ctx_mod.Response {
        _ = self;
        const route = request.route orelse return response;
        var out = response;
        errdefer out.deinit();

        const channel_key = request.selected_channel_key orelse route.unit.channel_key;
        const owned_key = try request.allocator.dupe(u8, channel_key);
        errdefer request.allocator.free(owned_key);
        const channel_name = request.selected_channel_name orelse "";
        const owned_name = try request.allocator.dupe(u8, channel_name);
        errdefer request.allocator.free(owned_name);
        const model = request.requested_model orelse "";
        const owned_model = try request.allocator.dupe(u8, model);

        // 归属字符串必须在请求上下文释放 route 之前复制到响应。
        out.attribution = .{
            .channel_key = owned_key,
            .channel_name = owned_name,
            .model = owned_model,
        };
        return out;
    }
};

const __colocated_test_namespace = @This();

// ---- 同文件测试，来源于 pipeline/tests/pipeline.zig ----
const test_pipeline_tests_pipeline = struct {
    // 行为测试：覆盖有序阶段、路由归属信息、请求元数据抽取以及
    // 路由错误映射。测试使用真实的阶段 vtable 与响应流。

    const std_ct = @import("std");

    const gateway_core_ct = @import("gateway_core");

    const gateway_pipeline = @import("root.zig");

    fn request(gpa: std_ct.mem.Allocator, path: []const u8) !gateway_pipeline.RequestCtx {
        return gateway_pipeline.RequestCtx.fromParts(
            gpa,
            "POST",
            path,
            &.{},
            "",
            "127.0.0.1",
        );
    }

    const Behavior = union(enum) {
        proceed,
        short_circuit: u16,
        stream,
    };

    const SpyStage = struct {
        stage_name: []const u8,
        behavior: Behavior,
        calls: *std_ct.atomic.Value(u32),

        pub fn name(self: *SpyStage) []const u8 {
            return self.stage_name;
        }

        pub fn handle(self: *SpyStage, _: *gateway_pipeline.RequestCtx) !gateway_pipeline.StageRunOutcome {
            _ = self.calls.fetchAdd(1, .monotonic);
            return switch (self.behavior) {
                .proceed => .{ .outcome = .proceed },
                .short_circuit => |status| .{ .outcome = .{ .short_circuit = .{ .status = status } } },
                .stream => .{ .outcome = .{ .stream = gateway_pipeline.PipeStream.initSse(gateway_pipeline.ByteStream.empty()) } },
            };
        }
    };

    const AttributionStreamStage = struct {
        pub fn name(_: *AttributionStreamStage) []const u8 {
            return "attribution-stream";
        }

        pub fn handle(_: *AttributionStreamStage, ctx: *gateway_pipeline.RequestCtx) !gateway_pipeline.StageRunOutcome {
            const a = ctx.allocator;
            ctx.route = .{
                .unit = .{
                    .meta = .{
                        .key = try a.dupe(u8, "u1"),
                        .schema_version = 1,
                        .logical_version = 1,
                        .origin = try a.dupe(u8, "test"),
                        .updated_at = .epoch,
                    },
                    .group = try a.dupe(u8, "g"),
                    .public_model = try a.dupe(u8, "m"),
                    .channel_key = try a.dupe(u8, "ch-uuid"),
                    .key_index = 0,
                    .upstream_model = try a.dupe(u8, "m"),
                    .weight = 10,
                    .status = 1,
                },
                .secret = try a.dupe(u8, "s"),
                .base_url = try a.dupe(u8, "https://u"),
                .upstream_model = try a.dupe(u8, "m"),
                .provider_type = try a.dupe(u8, "openai"),
                .settings = .{},
            };
            ctx.selected_channel_key = "ch-uuid";
            ctx.selected_channel_name = "Channel A";
            ctx.requested_model = "m";
            return .{ .outcome = .{ .stream = gateway_pipeline.PipeStream.initSse(gateway_pipeline.ByteStream.empty()) } };
        }
    };

    const ErrStage = struct {
        pub fn name(_: *ErrStage) []const u8 {
            return "err";
        }
        pub fn handle(_: *ErrStage, _: *gateway_pipeline.RequestCtx) !gateway_pipeline.StageRunOutcome {
            return .{ .failure = .{ .unauthenticated = "bad key" } };
        }
    };

    /// 账本桩：记录余额与在途预扣，用来断言退出路径是否释放了预扣。
    ///
    /// 只实现端口要求的最小语义（没有跨线程保证）：测试按顺序驱动，不需要真锁。
    const LedgerStub = struct {
        allocator: std_ct.mem.Allocator,
        balance: i64,
        /// `hold_id` → 预扣金额。
        holds: std_ct.AutoHashMapUnmanaged(u64, i64) = .empty,
        next_id: u64 = 1,

        fn deinit(self: *LedgerStub) void {
            self.holds.deinit(self.allocator);
        }

        pub fn prehold(
            self: *LedgerStub,
            user_key: []const u8,
            token_key: []const u8,
            estimated: i64,
        ) gateway_core_ct.metering.PreholdOutcome {
            if (self.balance < estimated) {
                return .{ .insufficient = .{ .need = estimated, .have = self.balance } };
            }
            const id = self.next_id;
            self.next_id += 1;
            self.balance -= estimated;
            self.holds.put(self.allocator, id, estimated) catch @panic("ledger stub: out of memory");
            const hold = gateway_core_ct.Hold.init(self.allocator, id, estimated, user_key, token_key) catch
                @panic("ledger stub: out of memory");
            return .{ .hold = hold };
        }

        pub fn settle(self: *LedgerStub, hold: *const gateway_core_ct.Hold, actual: i64) i64 {
            const removed = self.holds.fetchRemove(hold.id) orelse return 0;
            const diff = removed.value - actual;
            self.balance += diff;
            return diff;
        }

        pub fn release(self: *LedgerStub, hold: *const gateway_core_ct.Hold) void {
            const removed = self.holds.fetchRemove(hold.id) orelse return;
            self.balance += removed.value;
        }

        pub fn reseed(self: *LedgerStub, quotas: *const gateway_core_ct.gate.QuotaSnapshot) void {
            _ = self;
            _ = quotas;
        }
    };

    /// 在请求上下文里挂一个预扣，模拟 quota 闸门准入时取得的 hold。
    const HoldStage = struct {
        ledger: *LedgerStub,
        amount: i64,

        pub fn name(_: *HoldStage) []const u8 {
            return "hold";
        }

        pub fn handle(self: *HoldStage, ctx: *gateway_pipeline.RequestCtx) !gateway_pipeline.StageRunOutcome {
            switch (self.ledger.prehold("u-1", "t-1", self.amount)) {
                .hold => |hold| ctx.hold = hold,
                .insufficient => return error.UnexpectedInsufficient,
            }
            return .{ .outcome = .proceed };
        }
    };

    const RetainHoldStreamStage = struct {
        pub fn name(_: *RetainHoldStreamStage) []const u8 {
            return "retain-hold-stream";
        }

        pub fn handle(_: *RetainHoldStreamStage, _: *gateway_pipeline.RequestCtx) !gateway_pipeline.StageRunOutcome {
            var pipe = gateway_pipeline.PipeStream.initSse(gateway_pipeline.ByteStream.empty());
            pipe.retain_hold = true;
            return .{ .outcome = .{ .stream = pipe } };
        }
    };

    // 链未产生响应时，必须等所有阶段执行完毕后才失败。
    test "Pipeline 正常继续时执行所有阶段" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const gpa = arena.allocator();
        var calls = std_ct.atomic.Value(u32).init(0);
        var first = SpyStage{ .stage_name = "a", .behavior = .proceed, .calls = &calls };
        var second = SpyStage{ .stage_name = "b", .behavior = .proceed, .calls = &calls };
        var pipe = gateway_pipeline.Pipeline.init(gpa);
        defer pipe.deinit();
        _ = try pipe.push(SpyStage, &first);
        _ = try pipe.push(SpyStage, &second);
        const result = try pipe.run(try request(gpa, "/v1/chat/completions"));
        try std_ct.testing.expect(result == .failure);
        try std_ct.testing.expect(result.failure == .internal);
        try std_ct.testing.expectEqual(@as(u32, 2), calls.load(.monotonic));
    }

    // ShortCircuit 保留状态码，并阻止对后续阶段的所有调用。
    test "Pipeline 短路时终止阶段链" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const gpa = arena.allocator();
        var calls = std_ct.atomic.Value(u32).init(0);
        var first = SpyStage{ .stage_name = "first", .behavior = .proceed, .calls = &calls };
        var stop = SpyStage{ .stage_name = "stop", .behavior = .{ .short_circuit = 401 }, .calls = &calls };
        var never = SpyStage{ .stage_name = "never", .behavior = .proceed, .calls = &calls };
        var pipe = gateway_pipeline.Pipeline.init(gpa);
        defer pipe.deinit();
        _ = try pipe.push(SpyStage, &first);
        _ = try pipe.push(SpyStage, &stop);
        _ = try pipe.push(SpyStage, &never);
        const result = try pipe.run(try request(gpa, "/v1/chat/completions"));
        try std_ct.testing.expect(result == .response);
        try std_ct.testing.expectEqual(@as(u16, 401), result.response.status);
        try std_ct.testing.expectEqual(@as(u32, 2), calls.load(.monotonic));
    }

    // Stream 与 Rust 的三态流水线一样，是终止性结果。
    test "Pipeline 流式结果立即终止阶段链" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const gpa = arena.allocator();
        var calls = std_ct.atomic.Value(u32).init(0);
        var first = SpyStage{ .stage_name = "first", .behavior = .stream, .calls = &calls };
        var never = SpyStage{ .stage_name = "never", .behavior = .proceed, .calls = &calls };
        var pipe = gateway_pipeline.Pipeline.init(gpa);
        defer pipe.deinit();
        _ = try pipe.push(SpyStage, &first);
        _ = try pipe.push(SpyStage, &never);
        const result = try pipe.run(try request(gpa, "/v1/chat/completions"));
        try std_ct.testing.expect(result == .response);
        try std_ct.testing.expectEqual(@as(u32, 1), calls.load(.monotonic));
        var response = result.response;
        response.deinit();
    }

    // 流式退出路径必须释放预扣：链在这里终止，没有后续 settle 阶段，预留不能滞留
    // 到下一次 reload 重建账本（否则余额永久少扣）。
    test "Pipeline 流式退出时释放预扣" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const gpa = arena.allocator();

        var ledger = LedgerStub{ .allocator = gpa, .balance = 1000 };
        defer ledger.deinit();

        var hold_stage = HoldStage{ .ledger = &ledger, .amount = 400 };
        var calls = std_ct.atomic.Value(u32).init(0);
        var stream_stage = SpyStage{ .stage_name = "stream", .behavior = .stream, .calls = &calls };

        var pipe = gateway_pipeline.Pipeline.init(gpa);
        defer pipe.deinit();
        _ = pipe.withLedger(gateway_core_ct.Ledger.from(LedgerStub, &ledger));
        _ = try pipe.push(HoldStage, &hold_stage);
        _ = try pipe.push(SpyStage, &stream_stage);

        const result = try pipe.run(try request(gpa, "/v1/chat/completions"));
        try std_ct.testing.expect(result == .response);
        // 预扣全额归还，账本里不留任何 hold。
        try std_ct.testing.expectEqual(@as(i64, 1000), ledger.balance);
        try std_ct.testing.expectEqual(@as(usize, 0), ledger.holds.count());

        var response = result.response;
        response.deinit();
    }

    test "Pipeline 把预扣交给流且只退款一次" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const gpa = arena.allocator();

        var ledger = LedgerStub{ .allocator = gpa, .balance = 1000 };
        defer ledger.deinit();
        var hold_stage = HoldStage{ .ledger = &ledger, .amount = 400 };
        var stream_stage = RetainHoldStreamStage{};

        var pipe = gateway_pipeline.Pipeline.init(gpa);
        defer pipe.deinit();
        _ = pipe.withLedger(gateway_core_ct.Ledger.from(LedgerStub, &ledger));
        _ = try pipe.push(HoldStage, &hold_stage);
        _ = try pipe.push(RetainHoldStreamStage, &stream_stage);

        const result = try pipe.run(try request(gpa, "/v1/chat/completions"));
        try std_ct.testing.expect(result == .response);
        try std_ct.testing.expectEqual(@as(i64, 600), ledger.balance);
        try std_ct.testing.expectEqual(@as(usize, 1), ledger.holds.count());

        var response = result.response;
        response.deinit();
        response.deinit();
        try std_ct.testing.expectEqual(@as(i64, 1000), ledger.balance);
        try std_ct.testing.expectEqual(@as(usize, 0), ledger.holds.count());
    }

    // 流式响应在 RequestCtx 释放其路由之前携带路由归属信息。
    test "Pipeline 为流式响应附加归属信息" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const gpa = arena.allocator();
        var stage = AttributionStreamStage{};
        var pipe = gateway_pipeline.Pipeline.init(gpa);
        defer pipe.deinit();
        _ = try pipe.push(AttributionStreamStage, &stage);
        const result = try pipe.run(try request(gpa, "/v1/chat/completions"));
        try std_ct.testing.expect(result == .response);
        const attribution = result.response.attribution.?;
        try std_ct.testing.expectEqualStrings("ch-uuid", attribution.channel_key);
        try std_ct.testing.expectEqualStrings("Channel A", attribution.channel_name);
        try std_ct.testing.expectEqualStrings("m", attribution.model);
        var response = result.response;
        response.deinit();
    }

    // 派发前的拒绝不得凭空生成空的通道归属信息。
    test "无路由短路时不附加归属信息" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const gpa = arena.allocator();
        var calls = std_ct.atomic.Value(u32).init(0);
        var reject = SpyStage{ .stage_name = "reject", .behavior = .{ .short_circuit = 401 }, .calls = &calls };
        var pipe = gateway_pipeline.Pipeline.init(gpa);
        defer pipe.deinit();
        _ = try pipe.push(SpyStage, &reject);
        const result = try pipe.run(try request(gpa, "/v1/chat/completions"));
        try std_ct.testing.expect(result.response.attribution == null);
    }

    // 领域错误原样向上传播并终止链。
    test "Pipeline 发生错误时终止阶段链" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const gpa = arena.allocator();
        var stage = ErrStage{};
        var pipe = gateway_pipeline.Pipeline.init(gpa);
        defer pipe.deinit();
        _ = try pipe.push(ErrStage, &stage);
        const result = try pipe.run(try request(gpa, "/v1/chat/completions"));
        try std_ct.testing.expect(result == .failure);
        try std_ct.testing.expect(result.failure == .unauthenticated);
    }
};
test {
    std.testing.refAllDecls(test_pipeline_tests_pipeline);
}
