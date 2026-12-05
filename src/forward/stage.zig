//! 转发阶段：编排请求准入后的选路、重试、并发/token 预算与上游提交。
//!
//! 单次尝试位于 `stage_attempt`，响应流生命周期位于 `stage_stream`；本文件只
//! 负责阶段接口、重试循环和胜出结果的提交。

const std = @import("std");
const gateway_core = @import("gateway_core");
const gateway_dispatch = @import("gateway_dispatch");
const gateway_gate = @import("gateway_gate");
const gateway_metering = @import("gateway_metering");
const gateway_pipeline = @import("gateway_pipeline");
const gateway_protocol_bridge = @import("gateway_protocol_bridge");

const adapter = @import("adapter.zig");
const egress = @import("egress.zig");
const forward_pipeline = @import("pipeline.zig");
const stage_attempt = @import("stage_attempt.zig");
const stage_stream = @import("stage_stream.zig");
const stream_mod = @import("stream.zig");

const Allocator = std.mem.Allocator;
const Candidate = gateway_pipeline.SelectedRoute;
const StageError = gateway_pipeline.StageError;
const StageRunOutcome = gateway_pipeline.StageRunOutcome;

pub const ForwardStage = struct {
    io: std.Io,
    egress: egress.Egress,
    formats: *const gateway_protocol_bridge.FormatRegistry,
    dispatcher: *gateway_dispatch.Dispatcher,
    retry_policy: *gateway_core.gate.SharedSnapshot(gateway_core.RetryPolicy),
    timeouts: gateway_core.Timeouts,
    concurrency: *gateway_gate.ConcurrencyState,
    token_budget: ?*gateway_dispatch.TokenBudgetState,
    sticky: ?*gateway_dispatch.StickyTable = null,
    /// 结算注入点；`null` = 不产生用量事件（预扣仍由流水线/流式路径释放）。
    settle: ?stream_mod.Settlement = null,
    /// 准入账本；结算时用实际成本对账预扣，而不是整笔退还。
    ledger: ?gateway_core.Ledger = null,
    /// 组倍率快照；结算与准入必须使用同一个 effective group。
    groups: ?gateway_gate.GroupSnapshotHandle = null,
    time_control: gateway_dispatch.RealTimeControl = .{},

    pub fn init(
        io: std.Io,
        egress_executor: egress.Egress,
        formats: *const gateway_protocol_bridge.FormatRegistry,
        dispatcher: *gateway_dispatch.Dispatcher,
        retry_policy: *gateway_core.gate.SharedSnapshot(gateway_core.RetryPolicy),
        timeouts: gateway_core.Timeouts,
        concurrency: *gateway_gate.ConcurrencyState,
        token_budget: ?*gateway_dispatch.TokenBudgetState,
    ) ForwardStage {
        return .{
            .io = io,
            .egress = egress_executor,
            .formats = formats,
            .dispatcher = dispatcher,
            .retry_policy = retry_policy,
            .timeouts = timeouts,
            .concurrency = concurrency,
            .token_budget = token_budget,
        };
    }

    pub fn withStickyTable(self: *ForwardStage, table: *gateway_dispatch.StickyTable) *ForwardStage {
        self.sticky = table;
        return self;
    }

    /// 安装结算注入点（价格表 + sink）。阶段只在成功提交点/流结束时发布事件。
    pub fn withSettlement(
        self: *ForwardStage,
        price_table: gateway_core.PriceTable,
        sink: gateway_core.SettleSink,
    ) *ForwardStage {
        self.settle = .{ .price_table = price_table, .sink = sink };
        return self;
    }

    /// 安装准入账本：结算点用实际成本对账预扣。
    pub fn withLedger(self: *ForwardStage, ledger: gateway_core.Ledger) *ForwardStage {
        self.ledger = ledger;
        return self;
    }
    pub fn withGroups(self: *ForwardStage, groups: gateway_gate.GroupSnapshotHandle) *ForwardStage {
        self.groups = groups;
        return self;
    }

    pub fn name(_: *ForwardStage) []const u8 {
        return "forward";
    }

    pub fn stage(self: *ForwardStage) gateway_pipeline.Stage {
        return gateway_pipeline.Stage.from(ForwardStage, self);
    }

    fn groupRatio(self: *ForwardStage, group: []const u8) f64 {
        const groups_handle = self.groups orelse return 1.0;
        const lease = groups_handle.acquire();
        defer lease.release();
        const ratio = lease.value.multiplier(group);
        return ratio;
    }

    pub fn handle(self: *ForwardStage, request: *gateway_pipeline.RequestCtx) anyerror!StageRunOutcome {
        const token = request.token orelse return failThroughBridge(request, .{ .unauthenticated = "missing token" });
        if (token.group.len == 0) return failThroughBridge(request, .{ .no_route = .{
            .group = "",
            .model = request.requested_model orelse "",
        } });
        const model = request.requested_model orelse return failThroughBridge(request, .{ .no_route = .{
            .group = token.group,
            .model = "",
        } });

        var body_reader = request.request.body.reader();
        const body = try body_reader.readAll(request.allocator, self.io);
        const wants_stream = stream_mod.bodyWantsStream(request.allocator, body);
        const headers = try adapter.sanitizeClientHeaders(request.allocator, request.request.headers);
        const estimate = try gateway_metering.estimate.estimatePromptTokens(request.allocator, body);
        // 结算事件的耗时从准入之后开始度量，覆盖重试与上游读取。
        const started_ns = gateway_gate.snapshot.monotonicNanos();
        const sticky_channel = try self.stickyChannel(request, model, body);
        defer if (sticky_channel) |key| request.allocator.free(key);

        var slots = stage_attempt.AttemptSlots{
            .deps = .{
                .io = self.io,
                .egress = self.egress,
                .formats = self.formats,
                .timeouts = self.timeouts,
                .concurrency = self.concurrency,
                .token_budget = self.token_budget,
            },
            .request = request,
            .headers = headers,
            .body = body,
            .stream = wants_stream,
            .estimate = estimate.tokens,
        };
        defer slots.releaseAll();

        if (self.concurrency.tryAcquireGlobal()) |outcome| switch (outcome) {
            .acquired => |permit| slots.global_permit = permit,
            .saturated => return failThroughBridge(request, .rate_limited),
        };

        const retry = gateway_dispatch.retry;
        const retry_policy_lease = self.retry_policy.acquire();
        defer retry_policy_lease.release();
        const result = try retry.runRetryLoop(
            request.allocator,
            self.io,
            token.group,
            model,
            retry_policy_lease.value.*,
            sticky_channel,
            null,
            retry.SelectFn.fromDispatch(self.dispatcher),
            .{ .context = &slots, .call_fn = stage_attempt.AttemptSlots.call },
            retry.ReportFn.fromDispatch(self.dispatcher),
            self.time_control.control(),
        );

        var candidate_moved = false;
        switch (result) {
            .failure => |dispatch_error| {
                if (slots.normalized_error) |failure| {
                    return failThroughBridge(request, .{ .normalized = failure });
                }
                return failThroughBridge(request, mapDispatchError(dispatch_error));
            },
            .value => |summary| {
                var owned_candidate = summary.attempt.candidate;
                defer if (!candidate_moved) owned_candidate.deinit(request.allocator);
                if (slots.stage_failure) |failure| return failThroughBridge(request, failure);
                const response = slots.response orelse return failThroughBridge(request, .{ .normalized = slots.normalized_error orelse .{
                    .code = .upstream_error,
                    .status = 502,
                    .retryable = false,
                    .channel_scoped = false,
                    .message = "forward produced no response",
                    .retry_after_ms = null,
                } });
                return try self.commit(request, &owned_candidate, &candidate_moved, response, &slots, started_ns);
            },
        }
    }

    fn stickyChannel(
        self: *ForwardStage,
        request: *const gateway_pipeline.RequestCtx,
        model: []const u8,
        body: []const u8,
    ) Allocator.Error!?[]const u8 {
        const table = self.sticky orelse return null;
        var hint = request.session_hint;
        if (hint == null) {
            for (request.request.headers) |header| {
                if (std.ascii.eqlIgnoreCase(header.name, gateway_dispatch.sticky.session_header)) {
                    hint = header.value;
                    break;
                }
            }
        }
        var key = (try gateway_dispatch.StickyKey.fromRequest(request.allocator, model, hint, body)) orelse return null;
        defer key.deinit(request.allocator);
        return table.lookup(&key, table.nowMs());
    }

    fn commit(
        self: *ForwardStage,
        request: *gateway_pipeline.RequestCtx,
        candidate: *Candidate,
        candidate_moved: *bool,
        response: egress.ForwardedResponse,
        slots: *stage_attempt.AttemptSlots,
        started_ns: i128,
    ) anyerror!StageRunOutcome {
        if (request.route) |*previous| previous.deinit(request.allocator);
        request.route = candidate.*;
        candidate_moved.* = true;
        request.selected_channel_key = try request.allocator.dupe(u8, candidate.unit.channel_key);
        request.selected_channel_name = (try self.dispatcher.channelName(request.allocator, candidate.unit.channel_key)) orelse "";

        if (slots.stream) {
            const token = request.token orelse return error.MissingToken;
            const state = try stage_stream.ForwardStream.create(
                request.allocator,
                response.body,
                slots.estimate,
                &token,
                candidate,
                slots.global_permit,
                slots.channel_permit,
                slots.token_handle,
                self.settle,
                self.ledger,
                request.hold,
                self.groupRatio(token.group),
                request.grant_key orelse "",
                started_ns,
            );
            slots.global_permit = null;
            slots.channel_permit = null;
            slots.token_handle = null;
            request.hold = null;

            var pipe = gateway_pipeline.PipeStream.withContentType(
                gateway_pipeline.ByteStream.from(stage_stream.ForwardStream, state),
                if (response.content_type.len == 0) "text/event-stream" else response.content_type,
            );
            pipe.retain_hold = true;
            return .{ .outcome = .{ .stream = pipe } };
        }

        var forwarded = response;
        defer forwarded.body.deinit();
        const bytes = readAllBody(request.allocator, &forwarded.body) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return failThroughBridge(request, .{ .normalized = .{
                .code = .upstream_error,
                .status = 502,
                .retryable = true,
                .channel_scoped = false,
                .message = "failed to read upstream response body",
                .retry_after_ms = null,
            } }),
        };
        var counts = gateway_metering.scanner.TokenCounts{
            .prompt = slots.estimate,
            .completion = bytes.len / 4,
            .prompt_includes_cache = false,
        };
        if (gateway_metering.extractUsage(request.allocator, bytes) catch null) |parsed| {
            counts = parsed;
        }
        if (slots.token_handle) |*token_handle| {
            if (counts.prompt > 0 or counts.completion > 0) {
                token_handle.settleActual(counts.prompt +| counts.completion, counts.completion);
            }
        }
        if (self.settle) |settle| {
            const token = request.token orelse return error.MissingToken;
            const route = request.route orelse return error.MissingRoute;
            var fallback_hold = gateway_core.Hold{
                .id = 0,
                .amount = 0,
                .user_key = token.user_key,
                .token_key = token.id,
            };
            const event_hold: *const gateway_core.Hold = if (request.hold) |*hold| hold else &fallback_hold;
            var event = try gateway_metering.settleEvent(
                request.allocator,
                counts,
                false,
                token.group,
                self.groupRatio(token.group),
                event_hold,
                settle.price_table,
                route.unit.channel_key,
                route.unit.meta.key,
                route.unit.public_model,
                route.unit.upstream_model,
                0,
                elapsedMs(started_ns),
                forwarded.status,
                null,
                null,
                request.grant_key orelse "",
            );
            settle.sink.submit(&event);
            if (request.hold) |*hold| {
                if (self.ledger) |ledger| _ = ledger.settle(hold, event.cost);
                hold.deinit(request.allocator);
                request.hold = null;
            }
            event.deinit(request.allocator);
        }
        slots.releaseAll();
        request.upstream = .{
            .status = forwarded.status,
            .body = bytes,
            .content_type = if (forwarded.content_type.len == 0) "application/json" else forwarded.content_type,
        };
        return .{ .outcome = .proceed };
    }
};

fn elapsedMs(started_ns: i128) u32 {
    const elapsed = gateway_gate.snapshot.monotonicNanos() -| started_ns;
    const millis = @divTrunc(elapsed, 1_000_000);
    return if (millis > std.math.maxInt(u32)) std.math.maxInt(u32) else @intCast(millis);
}

fn failThroughBridge(request: *gateway_pipeline.RequestCtx, failure: StageError) StageRunOutcome {
    request.stage_error = failure;
    return .{ .outcome = .proceed };
}

fn mapDispatchError(failure: gateway_dispatch.DispatchError) StageError {
    return switch (failure) {
        .model_unknown => |route| .{ .no_route = .{ .group = route.group, .model = route.model } },
        .all_unavailable => |route| .{ .unavailable = .{
            .group = route.group,
            .model = route.model,
            .retry_after_ms = route.retry_after_ms,
        } },
        .budget_exhausted => |route| .{ .unavailable = .{
            .group = route.group,
            .model = route.model,
            .retry_after_ms = route.retry_after_ms,
        } },
        .rate_limited => .rate_limited,
        .snapshot_not_ready => .not_ready,
    };
}

fn readAllBody(allocator: Allocator, body: *gateway_pipeline.ByteStream) anyerror![]const u8 {
    var collected: std.ArrayListUnmanaged(u8) = .empty;
    errdefer collected.deinit(allocator);
    while (true) {
        const chunk = body.next() catch return error.UpstreamBodyReadFailed;
        const bytes = chunk orelse break;
        try collected.appendSlice(allocator, bytes);
    }
    return collected.toOwnedSlice(allocator);
}
