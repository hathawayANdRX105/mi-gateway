//! 双向 SSE 管道转发、token 计数、取消以及终止结算事件的构造。

const std = @import("std");
const gateway_core = @import("gateway_core");
const gateway_pipeline = @import("gateway_pipeline");
const gateway_metering = @import("gateway_metering");
const protocol_bridge = @import("gateway_protocol_bridge");

const Allocator = std.mem.Allocator;

pub const PipedChunk = struct {
    passthrough: []const u8,
    events: []const protocol_bridge.sse.SseEvent,
};

/// 流式结算所需的两个注入点；二者由装配层成对安装。
pub const Settlement = struct {
    price_table: gateway_core.PriceTable,
    sink: gateway_core.SettleSink,
};

pub const SseContext = struct {
    allocator: Allocator,
    scanner: protocol_bridge.sse.SseScanner,
    token_scanner: gateway_metering.StreamScanner,
    user_key: []const u8 = "",
    token_key: []const u8 = "",
    channel_key: []const u8 = "",
    route_unit_key: []const u8 = "",
    public_model: []const u8 = "",
    upstream_model: []const u8 = "",
    group: []const u8 = "",
    group_ratio: f64 = 1.0,
    /// 命中的权益键；空表示未走 Grant。
    grant_key: []const u8 = "",
    price_table: ?gateway_core.PriceTable = null,

    pub fn init(allocator: Allocator) SseContext {
        return .{
            .allocator = allocator,
            .scanner = protocol_bridge.sse.SseScanner.initPassthrough(allocator),
            .token_scanner = gateway_metering.StreamScanner.init(allocator),
        };
    }

    pub fn deinit(self: *SseContext) void {
        self.scanner.deinit();
        self.token_scanner.deinit();
    }
};

pub fn pipeChunk(ctx: *SseContext, chunk: []const u8) Allocator.Error!PipedChunk {
    const scanned = try ctx.scanner.push(chunk);

    try ctx.token_scanner.push(chunk);

    return .{ .passthrough = scanned.passthrough, .events = scanned.events };
}

pub const FinishOutcome = struct {
    end: protocol_bridge.sse.SseEnd,
    counts: gateway_metering.scanner.TokenCounts,
    event: ?gateway_core.UsageEvent,
};

/// 各扫描器只结束一次。`status_code/error_message` 描述上游的终止状态；
/// 即使流不完整，仍会结算已经读取到的 token。
pub fn finish(
    ctx: *SseContext,
    prompt: u64,
    status_code: u16,
    error_message: ?[]const u8,
    duration_ms: u32,
) Allocator.Error!FinishOutcome {
    const end = ctx.scanner.finish();
    const scan = ctx.token_scanner.finish(prompt);

    const event = if (ctx.price_table) |price_table| blk: {
        // 流式结算不再调整内存预扣，零金额 hold 只为提供 user/token 归属。
        const hold = gateway_core.Hold{
            .id = 0,
            .amount = 0,
            .user_key = ctx.user_key,
            .token_key = ctx.token_key,
        };

        break :blk try gateway_metering.settleEvent(
            ctx.allocator,
            scan.counts,
            true,
            ctx.group,
            ctx.group_ratio,
            &hold,
            price_table,
            ctx.channel_key,
            ctx.route_unit_key,
            ctx.public_model,
            ctx.upstream_model,
            0,
            duration_ms,
            status_code,
            error_message,
            scan.finish_reason,
            ctx.grant_key,
        );
    } else null;

    return .{ .end = end, .counts = scan.counts, .event = event };
}

pub const AbortGuard = struct {
    cancelled_flag: std.atomic.Value(bool) = .init(false),

    pub fn cancel(self: *AbortGuard) void {
        self.cancelled_flag.store(true, .release);
    }

    pub fn cancelled(self: *const AbortGuard) bool {
        return self.cancelled_flag.load(.acquire);
    }

    pub fn deinit(self: *AbortGuard) void {
        self.cancel();
    }
};

pub const AbortableStream = struct {
    inner: gateway_pipeline.ByteStream,
    guard: *AbortGuard,

    pub fn next(self: *AbortableStream) anyerror!?[]const u8 {
        if (self.guard.cancelled()) return null;
        return self.inner.next();
    }

    pub fn deinit(self: *AbortableStream) void {
        self.guard.deinit();
        self.inner.deinit();
    }

    pub fn stream(self: *AbortableStream) gateway_pipeline.ByteStream {
        return gateway_pipeline.ByteStream.from(AbortableStream, self);
    }
};

pub fn abortableStream(inner: gateway_pipeline.ByteStream, guard: *AbortGuard) AbortableStream {
    return .{ .inner = inner, .guard = guard };
}

const StreamFlag = struct { stream: bool = false };

pub fn bodyWantsStream(allocator: Allocator, body: []const u8) bool {
    const parsed = std.json.parseFromSliceLeaky(StreamFlag, allocator, body, .{ .ignore_unknown_fields = true }) catch return false;
    return parsed.stream;
}
