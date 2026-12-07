//! SSE 流韧性：在首个下游字节之前透明缓冲，窗口到期后进行非破坏性的实时转发。

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const StreamResilience = struct {
    window_ms: u64 = 2_000,
    heartbeat_ms: u64 = 15_000,
    max_retries: u32 = 3,

    pub const initial: StreamResilience = .{};
};

pub const StreamPhase = enum { window, live };

const LiveStreamTruncation = struct {
    bytes: []const u8,
    budget_exhausted: bool,
};

/// 流韧性状态机的一步结果。
pub const ResilientChunk = union(enum) {
    /// 向下游输出这些字节。来源有两种：内部缓冲区 flush（切片归调用方，用传入的
    /// allocator 分配，需要释放）或空缓冲时的零拷贝透传（切片仍归上游 chunk）。
    emit: []const u8,
    /// 字节已留在内部缓冲区，本次不向下游输出。
    buffered,
    /// 窗口阶段 EOF 且没有完成证据：整段可安全重试。缓冲区在返回前已清空，
    /// 重试会从空缓冲重新累积，不会把上一次的字节拼到新流前面。
    window_eof_retryable,
    /// 实时阶段 EOF 且没有完成证据：流被截断。`bytes` 是尚未下发的尾部字节，
    /// 调用方必须写出/结算（不得静默丢弃）；`budget_exhausted` 表示已无切换预算。
    broken: LiveStreamTruncation,
};

const done_mark = "[DONE]";
const finish_mark = "finish_reason";
pub const live_flush_threshold: usize = 32 * 1024;

pub fn hasCompletionEvidence(buffer: []const u8) bool {
    return std.mem.indexOf(u8, buffer, done_mark) != null or std.mem.indexOf(u8, buffer, finish_mark) != null;
}

/// 推进流韧性状态机一步。
///
/// `buffer` 是跨调用的累积缓冲：
///
/// - `window` 阶段把所有片段攒进缓冲；EOF 时有完成证据就整段下发，没有则清空
///   缓冲并返回 `window_eof_retryable`（重试不会拼接到旧字节）；
/// - `live` 阶段缓冲为空时零拷贝透传片段；缓冲非空时（进入 live 时携带的尾部）
///   先并入尾部，达到 [`live_flush_threshold`] 再整体下发。EOF 时尾部一律交给
///   调用方：有完成证据走 `emit`，没有则走 `broken` 并携带 `bytes`。
pub fn pipeResilient(
    allocator: Allocator,
    buffer: *std.ArrayList(u8),
    chunk: ?[]const u8,
    phase: StreamPhase,
    switches_remaining: u32,
) Allocator.Error!ResilientChunk {
    switch (phase) {
        .window => {
            if (chunk) |bytes| {
                try buffer.appendSlice(allocator, bytes);
                return .buffered;
            }

            if (hasCompletionEvidence(buffer.items)) {
                return .{ .emit = try buffer.toOwnedSlice(allocator) };
            }

            // 可重试：清空窗口缓冲。否则重试时新流的字节会追加在旧流尾巴之后，
            // 下游会看到拼接出来的重复内容。
            buffer.clearRetainingCapacity();
            return .window_eof_retryable;
        },
        .live => {
            if (chunk) |bytes| {
                if (buffer.items.len == 0) return .{ .emit = bytes };

                try buffer.appendSlice(allocator, bytes);
                if (buffer.items.len >= live_flush_threshold) return .{ .emit = try buffer.toOwnedSlice(allocator) };
                return .buffered;
            }

            // EOF：完成证据也留在缓冲里（尚未下发），必须先交出尾部再结束。
            if (hasCompletionEvidence(buffer.items)) return .{ .emit = try buffer.toOwnedSlice(allocator) };

            // 截断：尾部字节随 `broken` 交给调用方，不再静默丢弃。
            return .{ .broken = .{
                .bytes = try buffer.toOwnedSlice(allocator),
                .budget_exhausted = switches_remaining == 0,
            } };
        },
    }
}

const WindowDrainEof = struct {
    complete: bool,
    bytes: []u8,
};

const WindowDrainFailure = struct {
    message: []const u8,
    bytes: []u8,
};

pub const WindowDrain = union(enum) {
    eof: WindowDrainEof,
    live: []u8,
    broken: WindowDrainFailure,
};

/// 持续累积 egress 读取器提供的数据块，直到其单调时钟截止时间。
/// 调用方随 Live 结果返回剩余流。读取超时仍由 egress 边界处理，
/// 因此重试窗口绝不会取消已提交给下游的响应体。
pub fn drainWindowChunks(
    allocator: Allocator,
    chunks: []const []const u8,
    elapsed_ms: u64,
    window_ms: u64,
    terminal_error: ?[]const u8,
) Allocator.Error!WindowDrain {
    var buffer: std.ArrayList(u8) = .empty;
    errdefer buffer.deinit(allocator);
    for (chunks) |chunk| try buffer.appendSlice(allocator, chunk);

    const bytes = try buffer.toOwnedSlice(allocator);

    if (terminal_error) |message| return .{ .broken = .{ .message = message, .bytes = bytes } };
    if (elapsed_ms >= window_ms) return .{ .live = bytes };

    return .{ .eof = .{ .complete = hasCompletionEvidence(bytes), .bytes = bytes } };
}

/// 将透明窗口期间累积的字节拼接到剩余上游流之前。
pub const BufferedStream = struct {
    pending: ?[]const u8,
    inner: @import("gateway_pipeline").ByteStream,
    terminated: bool = false,

    pub fn next(self: *BufferedStream) anyerror!?[]const u8 {
        if (self.pending) |bytes| {
            self.pending = null;
            return bytes;
        }

        if (self.terminated) return null;

        const next_chunk = try self.inner.next();
        if (next_chunk == null) self.terminated = true;
        return next_chunk;
    }

    pub fn deinit(self: *BufferedStream) void {
        self.inner.deinit();
    }

    pub fn stream(self: *BufferedStream) @import("gateway_pipeline").ByteStream {
        return @import("gateway_pipeline").ByteStream.from(BufferedStream, self);
    }
};

const __colocated_test_namespace = @This();

// ---- 新增：窗口/实时两阶段状态机回归 ----
pub const test_forward_tests_stream_resilience = struct {
    const std_ct = @import("std");

    const sse_done = "data: [DONE]\n\n";

    test "window 阶段缓冲分片，出现完成证据后统一发出" {
        const a = std_ct.testing.allocator;
        var buffer: std_ct.ArrayList(u8) = .empty;
        defer buffer.deinit(a);

        const first = try pipeResilient(a, &buffer, "data: {\"a\":1}\n\n", .window, 3);
        try std_ct.testing.expect(first == .buffered);
        const second = try pipeResilient(a, &buffer, sse_done, .window, 3);
        try std_ct.testing.expect(second == .buffered);
        const end = try pipeResilient(a, &buffer, null, .window, 3);
        try std_ct.testing.expect(end == .emit);
        defer a.free(end.emit);
        try std_ct.testing.expectEqualStrings("data: {\"a\":1}\n\n" ++ sse_done, end.emit);
        try std_ct.testing.expectEqual(@as(usize, 0), buffer.items.len);
    }

    test "window 阶段 eof 无完成证据时清空缓冲，避免重试拼接" {
        const a = std_ct.testing.allocator;
        var buffer: std_ct.ArrayList(u8) = .empty;
        defer buffer.deinit(a);

        _ = try pipeResilient(a, &buffer, "data: truncated", .window, 3);
        const retry = try pipeResilient(a, &buffer, null, .window, 3);
        try std_ct.testing.expect(retry == .window_eof_retryable);
        try std_ct.testing.expectEqual(@as(usize, 0), buffer.items.len);

        // 重试的新流从空缓冲开始：不会出现 "data: truncateddata: [DONE]"。
        _ = try pipeResilient(a, &buffer, sse_done, .window, 2);
        const end = try pipeResilient(a, &buffer, null, .window, 2);
        try std_ct.testing.expect(end == .emit);
        defer a.free(end.emit);
        try std_ct.testing.expectEqualStrings(sse_done, end.emit);
    }

    test "live 阶段透传分片，仅合并已有尾部" {
        const a = std_ct.testing.allocator;
        var buffer: std_ct.ArrayList(u8) = .empty;
        defer buffer.deinit(a);

        // 空缓冲区时零拷贝透传：返回的切片就是入参，调用方不得释放。
        const direct = try pipeResilient(a, &buffer, "data: a\n\n", .live, 3);
        try std_ct.testing.expect(direct == .emit);
        try std_ct.testing.expectEqualStrings("data: a\n\n", direct.emit);
        try std_ct.testing.expectEqual(@as(usize, 0), buffer.items.len);

        // 进入 live 时缓冲区已有未下发的尾部（窗口阶段残留 / 调用方预置）：
        // 后续片段先并入尾部，达到阈值再整体下发。
        try buffer.appendSlice(a, "tail");
        const merged = try pipeResilient(a, &buffer, "more", .live, 3);
        try std_ct.testing.expect(merged == .buffered);
        try std_ct.testing.expectEqual(@as(usize, "tailmore".len), buffer.items.len);

        const filler = try a.alloc(u8, live_flush_threshold);
        defer a.free(filler);
        @memset(filler, 'x');
        const flushed = try pipeResilient(a, &buffer, filler, .live, 3);
        try std_ct.testing.expect(flushed == .emit);
        defer a.free(flushed.emit);
        try std_ct.testing.expectEqual(@as(usize, "tailmore".len + live_flush_threshold), flushed.emit.len);
        try std_ct.testing.expectEqual(@as(usize, 0), buffer.items.len);
    }

    test "live 阶段 eof 有完成证据时发出缓冲尾部" {
        const a = std_ct.testing.allocator;
        var buffer: std_ct.ArrayList(u8) = .empty;
        defer buffer.deinit(a);

        // 尾部含完成证据时不能直接丢弃，必须先下发再结束。
        try buffer.appendSlice(a, "data: tail");
        try buffer.appendSlice(a, "[DONE]");
        const end = try pipeResilient(a, &buffer, null, .live, 2);
        try std_ct.testing.expect(end == .emit);
        defer a.free(end.emit);
        try std_ct.testing.expectEqualStrings("data: tail[DONE]", end.emit);
    }

    test "live 阶段 eof 无完成证据时返回缓冲尾部而不丢弃" {
        const a = std_ct.testing.allocator;
        var buffer: std_ct.ArrayList(u8) = .empty;
        defer buffer.deinit(a);

        try buffer.appendSlice(a, "data: halfpartial");
        const end = try pipeResilient(a, &buffer, null, .live, 0);
        try std_ct.testing.expect(end == .broken);
        defer a.free(end.broken.bytes);
        try std_ct.testing.expectEqualStrings("data: halfpartial", end.broken.bytes);
        try std_ct.testing.expect(end.broken.budget_exhausted);
        try std_ct.testing.expectEqual(@as(usize, 0), buffer.items.len);

        // 仍有切换预算时同样携带字节，只是不标记预算耗尽。
        var second_buffer: std_ct.ArrayList(u8) = .empty;
        defer second_buffer.deinit(a);
        try second_buffer.appendSlice(a, "partial");
        const retryable = try pipeResilient(a, &second_buffer, null, .live, 2);
        try std_ct.testing.expect(retryable == .broken);
        defer a.free(retryable.broken.bytes);
        try std_ct.testing.expectEqualStrings("partial", retryable.broken.bytes);
        try std_ct.testing.expect(!retryable.broken.budget_exhausted);
    }

    test "live 阶段 eof 且缓冲为空时报告截断且无尾部" {
        const a = std_ct.testing.allocator;
        var buffer: std_ct.ArrayList(u8) = .empty;
        defer buffer.deinit(a);

        // 所有字节都已透传：截断仍然要报告，只是没有尾部需要携带。
        const end = try pipeResilient(a, &buffer, null, .live, 0);
        try std_ct.testing.expect(end == .broken);
        defer a.free(end.broken.bytes);
        try std_ct.testing.expectEqual(@as(usize, 0), end.broken.bytes.len);
        try std_ct.testing.expect(end.broken.budget_exhausted);
    }

    test "drainWindowChunks 在终止错误时保留已累积字节" {
        const a = std_ct.testing.allocator;
        const drain = try drainWindowChunks(a, &.{ "a", "b" }, 0, 2_000, "upstream reset");
        try std_ct.testing.expect(drain == .broken);
        defer a.free(drain.broken.bytes);
        try std_ct.testing.expectEqualStrings("ab", drain.broken.bytes);
        try std_ct.testing.expectEqualStrings("upstream reset", drain.broken.message);
    }
};
