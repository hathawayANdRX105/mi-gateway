//! 直连上游 egress：把一次已准备好的请求发出去，并把响应交回拉取式
//! `ByteStream`。
//!
//! 当前实现只做直连，不做代理租约；代理运行时需要把 `DirectEgress`
//! 换成走 `gateway_proxy.HttpClient` 的实现。重定向一律不跟随，避免把
//! 渠道凭据带到非预期主机。

const std = @import("std");
const gateway_core = @import("gateway_core");
const gateway_pipeline = @import("gateway_pipeline");

const Allocator = std.mem.Allocator;
const Header = gateway_pipeline.Header;

/// 上游响应。`body` 由响应流负责分配，调用方用 `deinit` 关闭。
pub const ForwardedResponse = struct {
    status: u16,
    content_type: []const u8,
    retry_after_ms: ?u64,
    body: gateway_pipeline.ByteStream,
};

/// 为 `T` 生成 `Egress` 的函数表适配器：`T` 须提供
/// `execute(allocator, alias, url, headers, body, timeouts)`。
/// 直连实现与测试替身不同，因此按类型参数生成结构体，而不是共享一个具名单例。
fn EgressImpl(comptime T: type) type {
    return struct {
        fn execute(
            context: *anyopaque,
            allocator: Allocator,
            alias: []const u8,
            url: []const u8,
            headers: []const Header,
            body: []const u8,
            timeouts: *const gateway_core.Timeouts,
        ) anyerror!ForwardedResponse {
            const self: *T = @ptrCast(@alignCast(context));
            return self.execute(allocator, alias, url, headers, body, timeouts);
        }
    };
}

/// 上游执行器端口。`alias` 预留给按模型分片的连接池；直连实现忽略它。
pub const Egress = struct {
    context: *anyopaque,
    vtable: *const Vtable,

    pub const Vtable = struct {
        execute: *const fn (
            context: *anyopaque,
            allocator: Allocator,
            alias: []const u8,
            url: []const u8,
            headers: []const Header,
            body: []const u8,
            timeouts: *const gateway_core.Timeouts,
        ) anyerror!ForwardedResponse,
    };

    pub fn execute(
        self: Egress,
        allocator: Allocator,
        alias: []const u8,
        url: []const u8,
        headers: []const Header,
        body: []const u8,
        timeouts: *const gateway_core.Timeouts,
    ) anyerror!ForwardedResponse {
        return self.vtable.execute(self.context, allocator, alias, url, headers, body, timeouts);
    }

    pub fn from(comptime T: type, instance: *T) Egress {
        const Impl = EgressImpl(T);
        return .{ .context = instance, .vtable = &.{ .execute = Impl.execute } };
    }
};

/// 一个共享的 `std.http.Client`。`Client` 自身线程安全，连接池在进程内复用。
pub const DirectEgress = struct {
    allocator: Allocator,
    io: std.Io,
    client: std.http.Client,

    pub fn init(allocator: Allocator, io: std.Io) DirectEgress {
        return .{
            .allocator = allocator,
            .io = io,
            .client = .{ .allocator = allocator, .io = io },
        };
    }

    pub fn deinit(self: *DirectEgress) void {
        self.client.deinit();
    }

    pub fn egress(self: *DirectEgress) Egress {
        return Egress.from(DirectEgress, self);
    }

    pub fn execute(
        self: *DirectEgress,
        allocator: Allocator,
        alias: []const u8,
        url: []const u8,
        headers: []const Header,
        body: []const u8,
        timeouts: *const gateway_core.Timeouts,
    ) anyerror!ForwardedResponse {
        _ = alias;
        // `std.http.Client` 没有逐请求 deadline 参数；这里先把请求发出并读取
        // 响应头，流式读取阶段由调用方按 `timeouts` 控制消费节奏。连接阶段
        // 的超时仍是后续需要补的缺口（见文件顶注释）。
        _ = timeouts;

        const http_headers = try allocator.alloc(std.http.Header, headers.len);
        defer allocator.free(http_headers);
        for (headers, 0..) |header, index| {
            http_headers[index] = .{ .name = header.name, .value = header.value };
        }
        const uri = try std.Uri.parse(url);
        var request = try self.client.request(.POST, uri, .{
            .redirect_behavior = .not_allowed,
            .extra_headers = http_headers,
        });
        errdefer request.deinit();
        // 当前 ResponseStream 使用非解压 reader；省略 Accept-Encoding，避免
        // 标准客户端默认协商 gzip/deflate 后把压缩字节误当 JSON/SSE。
        request.headers.accept_encoding = .omit;

        request.transfer_encoding = .{ .content_length = body.len };
        var body_writer = try request.sendBodyUnflushed(&.{});
        try body_writer.writer.writeAll(body);
        try body_writer.end();
        try request.connection.?.flush();

        var redirect_buffer: [4096]u8 = undefined;
        var response = try request.receiveHead(&redirect_buffer);

        const status: u16 = @backingInt(response.head.status);
        const content_type = if (response.head.content_type) |value|
            try allocator.dupe(u8, value)
        else
            "";
        const retry_after_ms = parseRetryAfter(&response, status, std.Io.Clock.real.now(self.io).toMilliseconds());
        const state = try allocator.create(ResponseStream);
        state.* = .{
            .request = request,
            .response = response,
            .content_type = content_type,
            .retry_after_ms = retry_after_ms,
        };
        // `Response.request` 指向栈上的临时 request；移动进状态后必须重指，
        // 否则 reader 会在下一次读取时踩到旧栈帧。
        state.response.request = &state.request;
        state.reader = state.response.reader(&state.transfer_buffer);

        return .{
            .status = status,
            .content_type = content_type,
            .retry_after_ms = retry_after_ms,
            .body = gateway_pipeline.ByteStream.from(ResponseStream, state),
        };
    }
};

fn parseRetryAfter(response: *const std.http.Client.Response, status: u16, now_ms: i64) ?u64 {
    if (status != 429) return null;
    var iterator = response.head.iterateHeaders();
    while (iterator.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "retry-after")) {
            return @import("status.zig").parseRetryAfterMs(header.value, now_ms);
        }
    }
    return null;
}

const ResponseStream = struct {
    request: std.http.Client.Request,
    response: std.http.Client.Response,
    reader: *std.Io.Reader = undefined,
    transfer_buffer: [16 * 1024]u8 = undefined,
    chunk_buffer: [4 * 1024]u8 = undefined,
    content_type: []const u8,
    retry_after_ms: ?u64,

    pub fn next(self: *ResponseStream) anyerror!?[]const u8 {
        while (true) {
            const buffered = self.reader.buffered();
            if (buffered.len != 0) {
                const count = @min(buffered.len, self.chunk_buffer.len);
                @memcpy(self.chunk_buffer[0..count], buffered[0..count]);
                self.reader.toss(count);
                return self.chunk_buffer[0..count];
            }
            var buffers = [_][]u8{&self.chunk_buffer};
            const read = self.reader.readVec(&buffers) catch |err| switch (err) {
                error.EndOfStream => return null,
                else => return error.UpstreamReadFailed,
            };
            if (read != 0) return self.chunk_buffer[0..read];
        }
    }

    pub fn deinit(self: *ResponseStream) void {
        self.request.deinit();
    }
};
