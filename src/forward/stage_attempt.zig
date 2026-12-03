//! 一次请求的重试尝试状态：渠道许可、token 预占、上游响应与失败分类。
//!
//! `AttemptOutcome` 不携带响应载荷，因此这里用每请求槽位保存胜出响应；
//! 重试循环只负责选择、报告和排除候选。

const std = @import("std");
const gateway_core = @import("gateway_core");
const gateway_dispatch = @import("gateway_dispatch");
const gateway_gate = @import("gateway_gate");
const gateway_pipeline = @import("gateway_pipeline");
const gateway_protocol_bridge = @import("gateway_protocol_bridge");

const egress = @import("egress.zig");
const forward_pipeline = @import("pipeline.zig");

const Allocator = std.mem.Allocator;
const Candidate = gateway_pipeline.SelectedRoute;
const StageError = gateway_pipeline.StageError;
const Permit = gateway_gate.concurrency.Permit;

pub const Deps = struct {
    io: std.Io,
    egress: egress.Egress,
    formats: *const gateway_protocol_bridge.FormatRegistry,
    timeouts: gateway_core.Timeouts,
    concurrency: *gateway_gate.ConcurrencyState,
    token_budget: ?*gateway_dispatch.TokenBudgetState,
};

pub const AttemptSlots = struct {
    deps: Deps,
    request: *gateway_pipeline.RequestCtx,
    headers: []const gateway_pipeline.Header,
    body: []const u8,
    stream: bool,
    estimate: u64,
    global_permit: ?Permit = null,
    channel_permit: ?Permit = null,
    token_handle: ?gateway_dispatch.TokenHandle = null,
    response: ?egress.ForwardedResponse = null,
    normalized_error: ?gateway_core.NormalizedError = null,
    stage_failure: ?StageError = null,

    pub fn call(context: *anyopaque, candidate: *const Candidate) anyerror!gateway_dispatch.AttemptOutcome {
        const self: *AttemptSlots = @ptrCast(@alignCast(context));
        return self.run(candidate);
    }

    fn run(self: *AttemptSlots, candidate: *const Candidate) anyerror!gateway_dispatch.AttemptOutcome {
        self.stage_failure = null;
        const started = gateway_gate.snapshot.monotonicNanos();

        if (self.deps.concurrency.tryAcquire(candidate.unit.channel_key)) |outcome| switch (outcome) {
            .acquired => |permit| self.channel_permit = permit,
            .saturated => {
                self.stage_failure = .rate_limited;
                return .{ .fatal_but_switchable = .{ .class = .fatal, .latency_ms = 0 } };
            },
        };

        if (self.deps.token_budget) |budget| {
            if (!try budget.admitWindow(candidate.unit.channel_key, self.estimate)) {
                self.releaseAttempt();
                self.stage_failure = .rate_limited;
                return .{ .fatal_but_switchable = .{ .class = .fatal, .latency_ms = 0 } };
            }
            self.token_handle = try budget.preclaim(candidate.unit.channel_key, self.estimate);
        }

        const task = forward_pipeline.ForwardTask{
            .candidate = candidate,
            .path = self.request.request.path,
            .headers = self.headers,
            .body = self.body,
            .stream = self.stream,
            .inbound = self.request.request.inbound_protocol,
        };
        const outcome = forward_pipeline.forwardOnce(
            self.request.allocator,
            &task,
            self.deps.egress,
            self.deps.formats,
            &self.deps.timeouts,
        ) catch |err| {
            self.releaseAttempt();
            return err;
        };

        const latency_ms = elapsedMs(started);
        switch (outcome) {
            .failure => |failure| {
                self.normalized_error = failure;
                self.releaseAttempt();
                if (failure.status == 429) return .{ .throttled = .{
                    .latency_ms = latency_ms,
                    .retry_after_ms = failure.retry_after_ms,
                } };
                if (failure.retryable) return .{ .retryable = .{ .class = .retryable, .latency_ms = latency_ms } };
                if (failure.channel_scoped) return .{ .fatal_but_switchable = .{ .class = .fatal, .latency_ms = latency_ms } };
                return .{ .fatal = .{ .class = .fatal, .latency_ms = latency_ms } };
            },
            .response => |response| {
                self.response = response;
                self.normalized_error = null;
                self.stage_failure = null;
                return .{ .done = .{ .status = response.status, .latency_ms = latency_ms } };
            },
        }
    }

    fn releaseAttempt(self: *AttemptSlots) void {
        if (self.channel_permit) |*permit| {
            permit.release();
            self.channel_permit = null;
        }
        if (self.token_handle) |*handle| {
            handle.deinit();
            self.token_handle = null;
        }
    }

    pub fn releaseAll(self: *AttemptSlots) void {
        self.releaseAttempt();
        if (self.global_permit) |*permit| {
            permit.release();
            self.global_permit = null;
        }
    }
};

fn elapsedMs(started: i128) u32 {
    const elapsed = gateway_gate.snapshot.monotonicNanos() -| started;
    const millis = @divTrunc(elapsed, 1_000_000);
    return if (millis > std.math.maxInt(u32)) std.math.maxInt(u32) else @intCast(millis);
}
