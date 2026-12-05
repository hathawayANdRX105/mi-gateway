//! 胜出上游响应流的生命周期：SSE 扫描、token 实测、许可释放与连接关闭。
//!
//! 正常 EOF、上游错误和客户端提前断开都汇入同一个 `finish`/`deinit` 路径，
//! 每个资源只释放一次。

const std = @import("std");
const gateway_dispatch = @import("gateway_dispatch");
const gateway_core = @import("gateway_core");
const gateway_gate = @import("gateway_gate");
const gateway_pipeline = @import("gateway_pipeline");

const stream_mod = @import("stream.zig");

const Allocator = std.mem.Allocator;
const Permit = gateway_gate.concurrency.Permit;

pub const ForwardStream = struct {
    allocator: Allocator,
    inner: gateway_pipeline.ByteStream,
    scanner: stream_mod.SseContext,
    estimate: u64,
    global_permit: ?Permit = null,
    channel_permit: ?Permit = null,
    token_handle: ?gateway_dispatch.TokenHandle = null,
    settle: ?stream_mod.Settlement = null,
    ledger: ?gateway_core.Ledger = null,
    hold: ?gateway_core.Hold = null,
    started_ns: i128 = 0,
    finished: bool = false,
    inner_closed: bool = false,
    scanner_closed: bool = false,

    /// 创建后接管上游 body；字符串复制失败时只关闭 body，不触碰调用方仍持有的
    /// 并发许可和 token 句柄。全部成功后资源所有权才转移给返回的流。
    pub fn create(
        allocator: Allocator,
        inner: gateway_pipeline.ByteStream,
        estimate: u64,
        token: *const gateway_pipeline.TokenInfo,
        candidate: *const gateway_pipeline.SelectedRoute,
        global_permit: ?Permit,
        channel_permit: ?Permit,
        token_handle: ?gateway_dispatch.TokenHandle,
        settle: ?stream_mod.Settlement,
        ledger: ?gateway_core.Ledger,
        hold: ?gateway_core.Hold,
        group_ratio: f64,
        grant_key: []const u8,
        started_ns: i128,
    ) Allocator.Error!*ForwardStream {
        const state = try allocator.create(ForwardStream);
        state.* = .{
            .allocator = allocator,
            .inner = inner,
            .scanner = stream_mod.SseContext.init(allocator),
            .estimate = estimate,
            .settle = settle,
            .ledger = ledger,
            .hold = hold,
            .started_ns = started_ns,
        };
        errdefer {
            state.hold = null;
            state.deinit();
        }

        state.scanner.user_key = try allocator.dupe(u8, token.user_key);
        state.scanner.token_key = try allocator.dupe(u8, token.id);
        state.scanner.group = try allocator.dupe(u8, token.group);
        state.scanner.channel_key = try allocator.dupe(u8, candidate.unit.channel_key);
        state.scanner.route_unit_key = try allocator.dupe(u8, candidate.unit.meta.key);
        state.scanner.public_model = try allocator.dupe(u8, candidate.unit.public_model);
        state.scanner.upstream_model = try allocator.dupe(u8, candidate.upstream_model);
        if (settle) |s| state.scanner.price_table = s.price_table;
        state.scanner.group_ratio = group_ratio;
        state.scanner.grant_key = try allocator.dupe(u8, grant_key);
        state.channel_permit = channel_permit;
        state.global_permit = global_permit;
        state.token_handle = token_handle;
        return state;
    }

    pub fn next(self: *ForwardStream) anyerror!?[]const u8 {
        if (self.finished) return null;
        const chunk = self.inner.next() catch |err| {
            self.finish(500, @errorName(err));
            return err;
        };
        const bytes = chunk orelse {
            self.finish(200, null);
            return null;
        };
        const piped = stream_mod.pipeChunk(&self.scanner, bytes) catch |err| {
            self.finish(500, @errorName(err));
            return err;
        };
        return piped.passthrough;
    }

    fn finish(self: *ForwardStream, status: u16, message: ?[]const u8) void {
        if (self.finished) return;
        self.finished = true;
        const duration_ms = elapsedMs(self.started_ns);
        if (stream_mod.finish(&self.scanner, self.estimate, status, message, duration_ms)) |outcome| {
            if (outcome.event) |event| {
                if (self.settle) |settle| settle.sink.submit(&event);
                if (self.hold) |*hold| {
                    if (self.ledger) |ledger| _ = ledger.settle(hold, event.cost);
                    self.releaseHold();
                }
                event.deinit(self.allocator);
            } else {
                self.releaseHold();
            }
            if (self.token_handle) |*handle| {
                const prompt = if (outcome.counts.prompt == 0) self.estimate else outcome.counts.prompt;
                handle.settleActual(prompt +| outcome.counts.completion, outcome.counts.completion);
            }
        } else |_| self.releaseHold();
        self.releaseResources();
    }

    fn releaseHold(self: *ForwardStream) void {
        if (self.hold) |*hold| {
            if (self.ledger) |ledger| ledger.release(hold);
            hold.deinit(self.allocator);
            self.hold = null;
        }
    }

    fn releaseResources(self: *ForwardStream) void {
        if (self.channel_permit) |*permit| {
            permit.release();
            self.channel_permit = null;
        }
        if (self.global_permit) |*permit| {
            permit.release();
            self.global_permit = null;
        }
        if (self.token_handle) |*handle| {
            handle.deinit();
            self.token_handle = null;
        }
        self.releaseHold();
    }

    pub fn deinit(self: *ForwardStream) void {
        self.finish(500, "stream closed before completion");
        if (!self.inner_closed) {
            self.inner.deinit();
            self.inner_closed = true;
        }
        if (!self.scanner_closed) {
            self.scanner.deinit();
            self.scanner_closed = true;
            freeOwned(self.allocator, self.scanner.user_key);
            freeOwned(self.allocator, self.scanner.token_key);
            freeOwned(self.allocator, self.scanner.group);
            freeOwned(self.allocator, self.scanner.channel_key);
            freeOwned(self.allocator, self.scanner.route_unit_key);
            freeOwned(self.allocator, self.scanner.grant_key);
            freeOwned(self.allocator, self.scanner.public_model);
            freeOwned(self.allocator, self.scanner.upstream_model);
        }
    }
};

fn elapsedMs(started_ns: i128) u32 {
    const elapsed = gateway_gate.snapshot.monotonicNanos() -| started_ns;
    const millis = @divTrunc(elapsed, 1_000_000);
    return if (millis > std.math.maxInt(u32)) std.math.maxInt(u32) else @intCast(millis);
}

fn freeOwned(allocator: Allocator, text: []const u8) void {
    if (text.len != 0) allocator.free(text);
}
