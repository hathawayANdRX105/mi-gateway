//! 所有网关阶段共享的请求级公共类型。
//!
//! `RequestCtx` 绝不会在请求之间共享。长期存在的目录与健康状态由
//! `gateway_core` 中的共享句柄持有；响应流由传输层拉取，并且只关闭一次。

const std = @import("std");
const gateway_core = @import("gateway_core");

const Allocator = std.mem.Allocator;

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

/// 为 `T` 生成 `ByteStream` 的函数表适配器：`T` 须提供 `next()` 与 `deinit()`。
/// 每个流实现生成的回调都不同，因此按类型参数生成结构体，而不是共享一个具名单例。
fn ByteStreamImpl(comptime T: type) type {
    return struct {
        fn next(context: *anyopaque) anyerror!?[]const u8 {
            const self: *T = @ptrCast(@alignCast(context));
            return self.next();
        }
        fn deinit(context: *anyopaque) void {
            const self: *T = @ptrCast(@alignCast(context));
            self.deinit();
        }
    };
}

const EmptyByteStreamImpl = struct {
    fn next(_: *anyopaque) anyerror!?[]const u8 {
        return null;
    }
    fn deinit(_: *anyopaque) void {}
};

/// 拉取式字节流。返回的数据块不负责释放，
/// 仅保证有效到下次调用；消费方必须在再次拉取前完成写入。
pub const ByteStream = struct {
    context: *anyopaque,
    vtable: *const Vtable,

    pub const Vtable = struct {
        next: *const fn (context: *anyopaque) anyerror!?[]const u8,
        deinit: *const fn (context: *anyopaque) void,
    };

    pub fn next(self: ByteStream) anyerror!?[]const u8 {
        return self.vtable.next(self.context);
    }

    pub fn deinit(self: ByteStream) void {
        self.vtable.deinit(self.context);
    }

    pub fn from(comptime T: type, instance: *T) ByteStream {
        const Impl = ByteStreamImpl(T);
        return .{ .context = instance, .vtable = &.{ .next = Impl.next, .deinit = Impl.deinit } };
    }

    pub fn empty() ByteStream {
        return .{ .context = @ptrCast(@constCast(&empty_state)), .vtable = &.{ .next = EmptyByteStreamImpl.next, .deinit = EmptyByteStreamImpl.deinit } };
    }

    var empty_state: u8 = 0;
};

pub const Body = union(enum) {
    empty,
    bytes: []const u8,
    stream: ByteStream,

    pub fn deinit(self: *Body) void {
        switch (self.*) {
            .stream => |stream| stream.deinit(),
            else => {},
        }
        self.* = .empty;
    }
};

pub const RouteAttribution = struct {
    channel_key: []const u8,
    channel_name: []const u8,
    model: []const u8,
};

pub const Response = struct {
    status: u16 = 200,
    headers: []const Header = &.{},
    body: Body = .empty,
    /// 随响应携带的类型化归属条目。
    attribution: ?RouteAttribution = null,

    pub fn deinit(self: *Response) void {
        self.body.deinit();
    }

    pub fn header(self: *const Response, name: []const u8) ?[]const u8 {
        for (self.headers) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.name, name)) return entry.value;
        }
        return null;
    }
};

pub const PipeStream = struct {
    body: ByteStream,
    content_type: []const u8,
    /// 转发阶段已把请求预扣移交给响应流；流水线不得在返回响应前退款。
    retain_hold: bool = false,

    pub fn withContentType(body: ByteStream, content_type: []const u8) PipeStream {
        return .{ .body = body, .content_type = content_type };
    }

    pub fn initSse(body: ByteStream) PipeStream {
        return withContentType(body, "text/event-stream");
    }

    pub fn toResponse(self: PipeStream, allocator: Allocator) Allocator.Error!Response {
        const valid = self.content_type.len != 0 and
            std.mem.indexOfAny(u8, self.content_type, "\r\n") == null;
        const headers = if (valid)
            try allocator.alloc(Header, 1)
        else
            try allocator.alloc(Header, 0);

        if (valid) headers[0] = .{ .name = "content-type", .value = self.content_type };
        return .{ .headers = headers, .body = .{ .stream = self.body } };
    }
};

const OnDiskBody = struct { path: []const u8, len: u64 };

/// 请求体可在每次上游尝试时从头重新读取。
pub const BodySource = union(enum) {
    in_memory: []const u8,
    on_disk: OnDiskBody,

    pub fn reader(self: *const BodySource) BodyReader {
        return .{ .source = self.* };
    }
};

/// 指向 `BodySource` 的新游标。`readAll` 有意与转发阶段的行为保持一致：
/// 每次尝试都获得完整请求体，绝不会拿到上一次尝试留下的 EOF 游标。
pub const BodyReader = struct {
    source: BodySource,

    pub fn readAll(self: *BodyReader, allocator: Allocator, io: std.Io) ![]u8 {
        return switch (self.source) {
            .in_memory => |bytes| try allocator.dupe(u8, bytes),
            .on_disk => |disk| try std.Io.Dir.cwd().readFileAlloc(
                io,
                disk.path,
                allocator,
                .limited64(disk.len + 1),
            ),
        };
    }
};

pub const RequestMeta = struct {
    method: []const u8,
    path: []const u8,
    headers: []const Header,
    body: BodySource,
    /// 对端地址或受信任代理地址的文本形式。闸门的 IP 策略使用与所配置网络
    /// 相同的 CIDR 解析器解析它。
    client_ip: []const u8,
    request_id: [36]u8,
    inbound_protocol: gateway_core.ProtocolKind,
};

pub const SelectedRoute = struct {
    unit: gateway_core.RouteUnitRecord,
    secret: []const u8,
    base_url: []const u8,
    upstream_model: []const u8,
    provider_type: []const u8,
    settings: gateway_core.ChannelSettings,

    pub fn deinit(self: *SelectedRoute, allocator: Allocator) void {
        self.unit.deinit(allocator);
        allocator.free(self.secret);
        allocator.free(self.base_url);
        allocator.free(self.upstream_model);
        allocator.free(self.provider_type);
        self.settings.deinit(allocator);
    }

    pub fn deepDupe(self: SelectedRoute, allocator: Allocator) Allocator.Error!SelectedRoute {
        var out = SelectedRoute{
            .unit = try self.unit.deepDupe(allocator),
            .secret = "",
            .base_url = "",
            .upstream_model = self.upstream_model,
            .provider_type = self.provider_type,
            .settings = self.settings,
        };
        errdefer out.unit.deinit(allocator);

        out.secret = try allocator.dupe(u8, self.secret);
        errdefer allocator.free(out.secret);
        out.base_url = try allocator.dupe(u8, self.base_url);
        errdefer allocator.free(out.base_url);
        out.upstream_model = try allocator.dupe(u8, self.upstream_model);
        errdefer allocator.free(out.upstream_model);
        out.provider_type = try allocator.dupe(u8, self.provider_type);
        errdefer allocator.free(out.provider_type);

        out.settings = try self.settings.deepDupe(allocator);
        return out;
    }
};

pub const UpstreamResponse = struct {
    status: u16,
    body: []const u8,
    content_type: []const u8 = "application/json",
};

pub const StreamedAccum = struct {
    prompt_tokens: u32 = 0,
    completion_tokens: u32 = 0,
    first_token_at_ns: ?i96 = null,
};

/// 类型擦除的延迟释放资源，持有至请求上下文 `deinit`。
pub const DropGuard = struct {
    context: *anyopaque,
    deinit_fn: *const fn (context: *anyopaque) void,

    pub fn deinit(self: DropGuard) void {
        self.deinit_fn(self.context);
    }
};

pub const DropGuards = std.ArrayListUnmanaged(DropGuard);

pub const TokenInfo = struct {
    id: []const u8,
    user_key: []const u8,
    group: []const u8,
    enabled: bool,
    allowed_models: ?[]const []const u8,
    auth_version: u64,
};

pub const RequestCtx = struct {
    allocator: Allocator,
    request: RequestMeta,
    token: ?TokenInfo = null,
    route: ?SelectedRoute = null,
    selected_channel_key: ?[]const u8 = null,
    selected_channel_name: ?[]const u8 = null,
    session_hint: ?[]const u8 = null,
    requested_model: ?[]const u8 = null,
    requested_max_tokens: ?u32 = null,
    upstream: ?UpstreamResponse = null,
    streamed: StreamedAccum = .{},
    stage_error: ?@import("stage.zig").StageError = null,
    hold: ?gateway_core.Hold = null,
    /// 命中的权益键；非空时结算事件携带它并写回预算。
    grant_key: ?[]const u8 = null,
    drop_guards: DropGuards = .empty,

    pub fn init(allocator: Allocator, request: RequestMeta) RequestCtx {
        return .{ .allocator = allocator, .request = request };
    }

    pub fn fromParts(
        allocator: Allocator,
        method: []const u8,
        path: []const u8,
        headers: []const Header,
        body: []const u8,
        client_ip: []const u8,
    ) Allocator.Error!RequestCtx {
        return fromPartsTrusted(allocator, method, path, headers, body, client_ip, .none);
    }

    /// 与 [`fromParts`] 相同，但按 `trusted` 决定是否采信 `x-forwarded-for`。
    /// 生产装配走这条路径；测试与内部构造沿用不信任任何代理的默认。
    pub fn fromPartsTrusted(
        allocator: Allocator,
        method: []const u8,
        path: []const u8,
        headers: []const Header,
        body: []const u8,
        client_ip: []const u8,
        trusted: TrustedProxies,
    ) Allocator.Error!RequestCtx {
        const parsed = try gateway_core.RequestPath.parse(allocator, path);
        defer parsed.deinit(allocator);

        return init(allocator, .{
            .method = method,
            .path = path,
            .headers = headers,
            .body = .{ .in_memory = body },
            .client_ip = clientIp(headers, client_ip, trusted),
            .request_id = newRequestId(),
            .inbound_protocol = parsed.protocol(),
        });
    }

    /// 释放请求拥有的资源。流式响应会在此前取得自己的 stream/hold guard；
    /// 此时仍存在的 route 或 hold 属于最终非成功路径。
    pub fn deinit(self: *RequestCtx) void {
        if (self.route) |*route| route.deinit(self.allocator);
        if (self.hold) |hold| hold.deinit(self.allocator);
        for (self.drop_guards.items) |guard| guard.deinit();
        self.drop_guards.deinit(self.allocator);
    }
};

/// 优先采用 `x-forwarded-for` 中第一个有效地址，其次采用 socket 对端地址；
/// 值无效或缺失时回退到未指定的 IPv4 地址。
///
/// **只有对端地址落在 [`TrustedProxies`] 中时才采信 XFF**：否则任何客户端
/// 都能用一个请求头伪造来源 IP，绕过 IP 白名单与限流归属。
pub fn clientIp(headers: []const Header, peer: []const u8, trusted: TrustedProxies) []const u8 {
    if (trusted.isTrusted(peer)) {
        for (headers) |header| {
            if (!std.ascii.eqlIgnoreCase(header.name, "x-forwarded-for")) continue;
            const raw_first = if (std.mem.indexOfScalar(u8, header.value, ',')) |index|
                header.value[0..index]
            else
                header.value;
            const first = std.mem.trim(u8, raw_first, " \t");
            if (std.Io.net.IpAddress.parse(first, 0)) |_| return first else |_| break;
        }
    }

    if (std.Io.net.IpAddress.parse(peer, 0)) |_| return peer else |_| return "0.0.0.0";
}

/// 受信代理链。只有来自这些地址的请求才采信 `x-forwarded-for`。
///
/// 空集合是安全默认：不信任任何 XFF，客户端无法伪造来源 IP。运维在
/// 反向代理后面部署时，把代理自身的地址段写进 `GATEWAY_TRUSTED_PROXIES`
/// （逗号分隔的 CIDR，例如 `127.0.0.1/32,10.0.0.0/8`）。
pub const TrustedProxies = struct {
    entries: []const Cidr = &.{},

    /// 不信任任何代理。
    pub const none: TrustedProxies = .{};

    pub const Cidr = struct {
        family: std.Io.net.IpAddress.Family,
        /// IPv4 用前 4 字节，其余补 0；IPv6 用全部 16 字节。
        bytes: [16]u8 = @splat(0),
        prefix: u8,
    };

    pub const ParseError = error{ InvalidTrustedProxy, OutOfMemory };

    /// 解析逗号分隔的 CIDR 列表；裸地址按 /32 或 /128 处理。空串得到空集合。
    /// 结果由 `allocator` 拥有，用 [`deinit`] 释放。
    pub fn parse(allocator: Allocator, text: []const u8) ParseError!TrustedProxies {
        var list: std.ArrayListUnmanaged(Cidr) = .empty;
        errdefer list.deinit(allocator);

        var iterator = std.mem.splitScalar(u8, text, ',');
        while (iterator.next()) |raw_entry| {
            const entry = std.mem.trim(u8, raw_entry, " \t");
            if (entry.len == 0) continue;

            const slash = std.mem.indexOfScalar(u8, entry, '/');
            const addr_text = if (slash) |index| entry[0..index] else entry;
            const address = std.Io.net.IpAddress.parse(addr_text, 0) catch
                return error.InvalidTrustedProxy;

            // 裸地址使用地址族全宽前缀；显式前缀还必须落在该地址族范围内。
            var cidr: Cidr = switch (address) {
                .ip4 => |ip| .{ .family = .ip4, .bytes = .{ ip.bytes[0], ip.bytes[1], ip.bytes[2], ip.bytes[3], 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, .prefix = 32 },
                .ip6 => |ip| .{ .family = .ip6, .bytes = ip.bytes, .prefix = 128 },
            };
            if (slash) |index| {
                const max_prefix: u8 = if (cidr.family == .ip4) 32 else 128;
                cidr.prefix = std.fmt.parseInt(u8, entry[index + 1 ..], 10) catch
                    return error.InvalidTrustedProxy;
                if (cidr.prefix > max_prefix) return error.InvalidTrustedProxy;
            }

            try list.append(allocator, cidr);
        }

        return .{ .entries = try list.toOwnedSlice(allocator) };
    }

    pub fn deinit(self: TrustedProxies, allocator: Allocator) void {
        if (self.entries.len == 0) return;
        allocator.free(self.entries);
    }

    /// `peer` 是否属于受信代理集合。无法解析的地址一律不信任。
    pub fn isTrusted(self: TrustedProxies, peer: []const u8) bool {
        if (self.entries.len == 0) return false;
        const address = std.Io.net.IpAddress.parse(peer, 0) catch return false;
        const family = std.meta.activeTag(address);
        const raw: [16]u8 = switch (address) {
            .ip4 => |ip| .{ ip.bytes[0], ip.bytes[1], ip.bytes[2], ip.bytes[3], 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
            .ip6 => |ip| ip.bytes,
        };

        for (self.entries) |entry| {
            if (entry.family != family) continue;
            if (prefixMatches(raw, entry.bytes, entry.prefix)) return true;
        }

        return false;
    }

    fn prefixMatches(a: [16]u8, b: [16]u8, prefix: u8) bool {
        var remaining: u16 = prefix;
        for (a, b) |x, y| {
            if (remaining == 0) return true;
            const take: u8 = @intCast(@min(remaining, 8));
            const mask: u8 = if (take == 8) 0xff else @as(u8, 0xff) << @intCast(8 - take);
            if ((x & mask) != (y & mask)) return false;
            remaining -= take;
        }
        return true;
    }
};

/// 进程内单调序号：非 Linux 目标没有可用的跨平台熵入口时的唯一性来源。
var request_seq = std.atomic.Value(u64).init(0);

/// 不依赖进程全局时钟的 UUIDv7 文本。请求 arena 拥有相关字符串；
/// 这个固定长度数组会随 `RequestMeta` 一起复制。
fn newRequestId() [36]u8 {
    var bytes: [16]u8 = @splat(0);
    if (comptime @import("builtin").os.tag == .linux) {
        const got = std.os.linux.getrandom(bytes[6..], 10, 0);
        if (got != 10) @panic("getrandom failed");
    } else {
        // 旧写法是确定性序列，同一毫秒内会生成相同 id。改用单调序号：
        // 同进程内保证唯一，跨进程的区分交给时间戳前缀。
        std.mem.writeInt(u64, bytes[8..16], request_seq.fetchAdd(1, .monotonic), .big);
    }

    // UUID 高 48 位放毫秒时间戳，再写入 UUIDv7 的版本位与变体位。
    const millis: u48 = @truncate(@as(u64, @bitCast(nowMs())));
    std.mem.writeInt(u48, bytes[0..6], millis, .big);
    bytes[6] = 0x70 | (bytes[6] & 0x0f);
    bytes[8] = 0x80 | (bytes[8] & 0x3f);

    var out: [36]u8 = undefined;
    _ = std.fmt.bufPrint(&out, "{s}-{s}-{s}-{s}-{s}", .{
        std.fmt.bytesToHex(bytes[0..4].*, .lower),
        std.fmt.bytesToHex(bytes[4..6].*, .lower),
        std.fmt.bytesToHex(bytes[6..8].*, .lower),
        std.fmt.bytesToHex(bytes[8..10].*, .lower),
        std.fmt.bytesToHex(bytes[10..16].*, .lower),
    }) catch unreachable;
    return out;
}

fn nowMs() i64 {
    if (comptime @import("builtin").os.tag == .linux and @import("builtin").cpu.arch == .x86_64) {
        var ts: [2]u64 = .{ 0, 0 };
        const rc = std.os.linux.syscall2(.clock_gettime, 0, @intFromPtr(&ts));
        if (rc == 0) return @intCast(ts[0] * 1000 + ts[1] / 1_000_000);
    }
    return 0;
}

const __colocated_test_namespace = @This();

// ---- 同文件测试，来源于 pipeline/tests/pipeline.zig ----
pub const test_pipeline_tests_pipeline = struct {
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

    // 默认流使用 SSE；自定义上游 content-type 原样透传。
    test "PipeStream 响应携带 content-type" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const gpa = arena.allocator();
        const sse = gateway_pipeline.PipeStream.initSse(gateway_pipeline.ByteStream.empty());
        var response = try sse.toResponse(gpa);
        defer response.deinit();
        defer gpa.free(response.headers);
        try std_ct.testing.expectEqualStrings("text/event-stream", response.header("content-type").?);

        const json = gateway_pipeline.PipeStream.withContentType(
            gateway_pipeline.ByteStream.empty(),
            "application/json; charset=utf-8",
        );
        var json_response = try json.toResponse(gpa);
        defer json_response.deinit();
        defer gpa.free(json_response.headers);
        try std_ct.testing.expectEqualStrings("application/json; charset=utf-8", json_response.header("content-type").?);
    }

    // 请求元数据抽取会读取 XFF，并根据路径识别 Anthropic 协议。
    test "fromParts 提取请求元数据和协议" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const gpa = arena.allocator();
        const headers = [_]gateway_pipeline.Header{
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = "x-forwarded-for", .value = "203.0.113.9" },
        };
        const trusted = try gateway_pipeline.TrustedProxies.parse(gpa, "127.0.0.1/32");
        var ctx = try gateway_pipeline.RequestCtx.fromPartsTrusted(
            gpa,
            "POST",
            "/v1/messages",
            &headers,
            "{\"model\":\"claude-3-5\"}",
            "127.0.0.1",
            trusted,
        );
        defer ctx.deinit();
        try std_ct.testing.expectEqualStrings("POST", ctx.request.method);
        try std_ct.testing.expectEqualStrings("/v1/messages", ctx.request.path);
        try std_ct.testing.expectEqualStrings("203.0.113.9", ctx.request.client_ip);
        try std_ct.testing.expectEqual(gateway_pipeline.ProtocolKind.anthropic, ctx.request.inbound_protocol);
        try std_ct.testing.expect(ctx.request.body == .in_memory);
    }

    // XFF 只在来源属于受信代理链时采信；否则一律用 socket 对端地址。
    test "忽略不可信对端提供的 x-forwarded-for" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const gpa = arena.allocator();
        const headers = [_]gateway_pipeline.Header{
            .{ .name = "x-forwarded-for", .value = "203.0.113.9" },
        };
        var ctx = try gateway_pipeline.RequestCtx.fromParts(
            gpa,
            "POST",
            "/v1/chat/completions",
            &headers,
            "",
            "198.51.100.7",
        );
        defer ctx.deinit();
        // 默认不信任任何代理：伪造的 XFF 被丢弃，来源是真实对端。
        try std_ct.testing.expectEqualStrings("198.51.100.7", ctx.request.client_ip);
    }

    test "受信代理仅在地址族匹配时命中 CIDR" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const gpa = arena.allocator();

        const trusted = try gateway_pipeline.TrustedProxies.parse(gpa, "10.0.0.0/8, 127.0.0.1, ::1/128");
        try std_ct.testing.expect(trusted.isTrusted("10.1.2.3"));
        try std_ct.testing.expect(trusted.isTrusted("127.0.0.1"));
        try std_ct.testing.expect(trusted.isTrusted("::1"));
        try std_ct.testing.expect(!trusted.isTrusted("11.0.0.1"));
        try std_ct.testing.expect(!trusted.isTrusted("127.0.0.2"));
        try std_ct.testing.expect(!trusted.isTrusted("::a00:1"));
        try std_ct.testing.expect(!trusted.isTrusted("not-an-ip"));

        const empty = try gateway_pipeline.TrustedProxies.parse(gpa, "");
        try std_ct.testing.expect(!empty.isTrusted("127.0.0.1"));

        try std_ct.testing.expectError(
            error.InvalidTrustedProxy,
            gateway_pipeline.TrustedProxies.parse(gpa, "10.0.0.0/33"),
        );
    }

    /// 入站协议分类的表驱动用例。
    const ProtocolKindCase = struct { path: []const u8, expected: gateway_pipeline.ProtocolKind };

    // 覆盖四种协议类型、回退、查询参数归一化以及仅匹配路径段的行为。
    test "fromParts 正确分类入站协议" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const gpa = arena.allocator();
        const cases = [_]ProtocolKindCase{
            .{ .path = "/v1/chat/completions", .expected = .openai },
            .{ .path = "/v1/messages", .expected = .anthropic },
            .{ .path = "/v1/responses", .expected = .openai_responses },
            .{ .path = "/v1beta/models/gemini-2.5-pro", .expected = .gemini },
            .{ .path = "/v1/chat/completions?model=gpt-4o", .expected = .openai },
            .{ .path = "/v1/embeddings-gemini", .expected = .openai },
        };
        for (cases) |case| {
            var ctx = try gateway_pipeline.RequestCtx.fromParts(
                gpa,
                "POST",
                case.path,
                &.{},
                "",
                "127.0.0.1",
            );
            defer ctx.deinit();
            try std_ct.testing.expectEqual(case.expected, ctx.request.inbound_protocol);
        }
    }
};
