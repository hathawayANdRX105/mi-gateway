//! 上游寻址、提供商认证、通道请求头策略以及客户端请求头过滤。
//! 协议请求体转换仍由 `protocol-bridge` 负责。

const std = @import("std");
const gateway_core = @import("gateway_core");
const gateway_pipeline = @import("gateway_pipeline");

const Allocator = std.mem.Allocator;
const Candidate = gateway_pipeline.SelectedRoute;
const ProtocolKind = gateway_pipeline.ProtocolKind;
const Header = gateway_pipeline.Header;

pub const PreparedRequest = struct {
    url: []const u8,
    auth_header: Header,
    extra_headers: []const Header,

    pub fn deinit(self: *PreparedRequest, allocator: Allocator) void {
        allocator.free(self.url);
        allocator.free(self.auth_header.name);
        allocator.free(self.auth_header.value);

        for (self.extra_headers) |header| {
            allocator.free(header.name);
            allocator.free(header.value);
        }

        allocator.free(self.extra_headers);
    }
};

/// 渠道 `provider_type` 归一后的协议族。
///
/// 别名集合必须与 `protocol-bridge` 的 `Protocol.fromProviderType` 保持一致：
/// `anthropic`/`claude`、`google`/`gemini`、
/// `openai-resp`/`openai-responses`/`responses`。空值在桥接侧等同 `openai`，
/// 这里也按 `openai` 处理，避免“转换按 OpenAI、寻址按透传”的错配。
const ProviderFamily = enum { openai, openai_responses, anthropic, gemini, passthrough };

/// 把 `provider_type` 归一成小写并去掉首尾空白，使别名匹配大小写不敏感。
fn normalizedProvider(allocator: Allocator, provider: []const u8) Allocator.Error![]u8 {
    return std.ascii.allocLowerString(allocator, std.mem.trim(u8, provider, " \t"));
}

fn providerFamily(normalized_provider: []const u8) ProviderFamily {
    if (normalized_provider.len == 0 or std.mem.eql(u8, normalized_provider, "openai")) return .openai;
    if (std.mem.eql(u8, normalized_provider, "openai-resp") or
        std.mem.eql(u8, normalized_provider, "openai-responses") or
        std.mem.eql(u8, normalized_provider, "responses")) return .openai_responses;
    if (std.mem.eql(u8, normalized_provider, "claude") or
        std.mem.eql(u8, normalized_provider, "anthropic")) return .anthropic;
    if (std.mem.eql(u8, normalized_provider, "gemini") or
        std.mem.eql(u8, normalized_provider, "google")) return .gemini;
    return .passthrough;
}

fn authHeaderFor(allocator: Allocator, provider: []const u8, secret: []const u8) Allocator.Error!Header {
    const normalized = try normalizedProvider(allocator, provider);
    defer allocator.free(normalized);
    return switch (providerFamily(normalized)) {
        .anthropic => .{
            .name = try allocator.dupe(u8, "x-api-key"),
            .value = try allocator.dupe(u8, secret),
        },
        .gemini => .{
            .name = try allocator.dupe(u8, "x-goog-api-key"),
            .value = try allocator.dupe(u8, secret),
        },
        else => .{
            .name = try allocator.dupe(u8, "Authorization"),
            .value = try std.fmt.allocPrint(allocator, "Bearer {s}", .{secret}),
        },
    };
}

pub fn buildUrl(
    allocator: Allocator,
    provider: []const u8,
    base_url: []const u8,
    path: []const u8,
    inbound: ProtocolKind,
    model: []const u8,
    stream: bool,
) Allocator.Error![]u8 {
    const raw_base = std.mem.trimEnd(u8, base_url, "/");
    const normalized = try normalizedProvider(allocator, provider);
    defer allocator.free(normalized);
    const family = providerFamily(normalized);

    // 已知协议族的上游端点都自带版本段；目录里常见的 `.../v1` 尾缀先剥掉，
    // 避免拼出 `/v1/v1/...`。
    const base = if (family != .passthrough and std.mem.endsWith(u8, raw_base, "/v1"))
        raw_base[0 .. raw_base.len - 3]
    else
        raw_base;

    switch (family) {
        .anthropic => return std.fmt.allocPrint(allocator, "{s}/v1/messages", .{base}),
        .gemini => {
            if (model.len == 0) {
                const trimmed = std.mem.trimStart(u8, path, "/");
                const built = if (std.mem.startsWith(u8, trimmed, "v1beta/"))
                    try std.fmt.allocPrint(allocator, "{s}/{s}", .{ base, trimmed })
                else
                    try std.fmt.allocPrint(allocator, "{s}/v1beta/{s}", .{ base, trimmed });
                return geminiStreamUrl(allocator, built, stream);
            }

            const built = try std.fmt.allocPrint(
                allocator,
                "{s}/v1beta/models/{s}:{s}",
                .{ base, model, if (stream) "streamGenerateContent" else "generateContent" },
            );
            return geminiStreamUrl(allocator, built, stream);
        },
        .openai => return if (inbound == .openai_responses)
            std.fmt.allocPrint(allocator, "{s}/v1/responses", .{base})
        else
            std.fmt.allocPrint(allocator, "{s}/v1/chat/completions", .{base}),
        .openai_responses => return std.fmt.allocPrint(allocator, "{s}/v1/responses", .{base}),
        .passthrough => {
            const trimmed = std.mem.trimStart(u8, path, "/");
            if (trimmed.len == 0) return allocator.dupe(u8, base);
            return std.fmt.allocPrint(allocator, "{s}/{s}", .{ base, trimmed });
        },
    }
}

/// Gemini 流式端点必须带 `?alt=sse` 才返回 SSE；非流式不加查询参数。
fn geminiStreamUrl(allocator: Allocator, url: []u8, stream: bool) Allocator.Error![]u8 {
    if (!stream) return url;

    defer allocator.free(url);
    const separator: []const u8 = if (std.mem.indexOfScalar(u8, url, '?') != null) "&" else "?";
    return std.fmt.allocPrint(allocator, "{s}{s}alt=sse", .{ url, separator });
}

/// 提取字符串类型的通道覆盖项。非字符串 JSON 值仍保留在类型化设置映射中，
/// 但在此处有意跳过。
pub fn extraHeadersFromSettings(
    allocator: Allocator,
    settings: *const gateway_core.ChannelSettings,
) Allocator.Error![]Header {
    const out = try allocator.alloc(Header, settings.headers.count());
    var used: usize = 0;
    errdefer {
        for (out[0..used]) |header| {
            allocator.free(header.name);
            allocator.free(header.value);
        }
        allocator.free(out);
    }

    var iterator = settings.headers.iterator();
    while (iterator.next()) |entry| {
        const text = entry.value_ptr.asString() orelse continue;
        const name = try std.ascii.allocLowerString(allocator, entry.key_ptr.*);
        errdefer allocator.free(name);

        const value = try allocator.dupe(u8, text);
        out[used] = .{ .name = name, .value = value };
        used += 1;
    }

    return allocator.realloc(out, used);
}

pub fn freeHeaders(allocator: Allocator, headers: []const Header) void {
    for (headers) |header| {
        allocator.free(header.name);
        allocator.free(header.value);
    }
    allocator.free(headers);
}

pub fn prepare(
    allocator: Allocator,
    candidate: *const Candidate,
    path: []const u8,
    provider_type: []const u8,
    inbound: ProtocolKind,
    stream: bool,
    upstream_model: []const u8,
    extra_headers: []Header,
) Allocator.Error!PreparedRequest {
    const url = try buildUrl(allocator, provider_type, candidate.base_url, path, inbound, upstream_model, stream);
    errdefer allocator.free(url);

    const auth = try authHeaderFor(allocator, provider_type, candidate.secret);

    return .{ .url = url, .auth_header = auth, .extra_headers = extra_headers };
}

/// header 名小写化栈缓冲容量；超过此长度的头名回退到分配路径。
/// HTTP 头名几乎都远小于 128 字节（RFC 8941 建议实现支持至少 256，实测常见头名 < 40）。
const max_inline_header_name: usize = 128;

/// 过滤客户端请求头：移除凭据类与逐跳（hop-by-hop）头，保留其余头。
///
/// 返回值是紧凑的 `Header` 结构切片（name/value 引用原数组，不复制字符串）；
/// 调用方必须保证 `headers` 在使用期间有效。判定依据是 trim 后的小写名，
/// 但保留原样名传给上游（与原有行为一致）。
pub fn sanitizeClientHeaders(allocator: Allocator, headers: []const Header) Allocator.Error![]Header {
    const stripped = [_][]const u8{
        "connection",          "keep-alive",         "transfer-encoding", "upgrade",
        "proxy-authorization", "proxy-authenticate", "authorization",     "cookie",
        "x-api-key",           "x-goog-api-key",     "host",              "content-length",
    };
    const out = try allocator.alloc(Header, headers.len);
    var used: usize = 0;
    errdefer allocator.free(out);

    // 栈缓冲做小写化：header 名通常远小于缓冲容量，避免每个头一次 alloc/free。
    var lower_buffer: [max_inline_header_name]u8 = undefined;

    for (headers) |header| {
        const trimmed = std.mem.trim(u8, header.name, " \t");
        if (trimmed.len > lower_buffer.len) {
            // 超长头名回退到分配路径。
            const lower = try std.ascii.allocLowerString(allocator, trimmed);
            defer allocator.free(lower);
            if (isBlocked(lower, &stripped)) continue;
        } else {
            const lower = std.ascii.lowerString(&lower_buffer, trimmed);
            if (isBlocked(lower, &stripped)) continue;
        }

        out[used] = header;
        used += 1;
    }

    return allocator.realloc(out, used);
}

fn isBlocked(lower: []const u8, stripped: *const [12][]const u8) bool {
    if (std.mem.startsWith(u8, lower, "proxy-")) return true;
    for (stripped) |name| if (std.mem.eql(u8, lower, name)) return true;
    return false;
}

const __colocated_test_namespace = @This();

// ---- 同文件测试，来源于 forward/tests/forward.zig ----
pub const test_forward_tests_forward = struct {
    // 适配器行为：覆盖上游端点选择、认证、覆盖项与请求头清理。
    // 这些纯转换测试不需要网络 mock。

    const std_ct = @import("std");

    const forward = @import("root.zig");

    const gateway_pipeline_ct = @import("gateway_pipeline");

    fn candidate(provider: []const u8) gateway_pipeline_ct.SelectedRoute {
        return .{
            .unit = .{
                .meta = .{ .key = "u1", .schema_version = 1, .logical_version = 1, .origin = "test", .updated_at = .epoch },
                .group = "g",
                .public_model = "m",
                .channel_key = "ch1",
                .key_index = 0,
                .upstream_model = "m",
                .weight = 10,
                .status = 1,
            },
            .secret = "sk-secret",
            .base_url = "https://upstream.example",
            .upstream_model = "m",
            .provider_type = provider,
            .settings = .{},
        };
    }

    /// 上游 URL 选择的表驱动用例。
    const AdapterUrlCase = struct {
        provider: []const u8,
        path: []const u8,
        inbound: gateway_pipeline_ct.ProtocolKind,
        stream: bool,
        model: []const u8,
        expected: []const u8,
        base_url: []const u8 = "https://upstream.example",
    };

    test "adapter 按上游协议而非客户端路径构造 url" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const cases = [_]AdapterUrlCase{
            .{ .provider = "openai", .path = "/v1/messages", .inbound = .anthropic, .stream = false, .model = "m", .expected = "https://upstream.example/v1/chat/completions" },
            .{ .provider = "claude", .path = "/v1beta/models/gemini-pro:generateContent", .inbound = .gemini, .stream = false, .model = "m", .expected = "https://upstream.example/v1/messages" },
            // anthropic 是 claude 的别名；目录里带 /v1 的 base 不应拼出 /v1/v1。
            .{ .provider = "anthropic", .base_url = "https://upstream.example/v1/", .path = "/v1/chat/completions", .inbound = .openai, .stream = false, .model = "m", .expected = "https://upstream.example/v1/messages" },
            // 别名匹配大小写不敏感。
            .{ .provider = " Anthropic ", .path = "/v1/chat/completions", .inbound = .openai, .stream = false, .model = "m", .expected = "https://upstream.example/v1/messages" },
            .{ .provider = "openai", .path = "/v1/chat/completions", .inbound = .openai_responses, .stream = false, .model = "m", .expected = "https://upstream.example/v1/responses" },
            .{ .provider = "gemini", .path = "/v1/messages", .inbound = .openai, .stream = true, .model = "gpt-4-0613", .expected = "https://upstream.example/v1beta/models/gpt-4-0613:streamGenerateContent?alt=sse" },
            .{ .provider = "google", .path = "/v1/messages", .inbound = .openai, .stream = false, .model = "gemini-pro", .expected = "https://upstream.example/v1beta/models/gemini-pro:generateContent" },
            .{ .provider = " Google ", .path = "/v1/messages", .inbound = .openai, .stream = true, .model = "gemini-pro", .expected = "https://upstream.example/v1beta/models/gemini-pro:streamGenerateContent?alt=sse" },
            // gemini 未指定模型时按路径透传，流式同样补 alt=sse。
            .{ .provider = "gemini", .path = "v1beta/models/gemini-pro:streamGenerateContent", .inbound = .openai, .stream = true, .model = "", .expected = "https://upstream.example/v1beta/models/gemini-pro:streamGenerateContent?alt=sse" },
            .{ .provider = "openai-resp", .path = "/v1/chat/completions", .inbound = .openai, .stream = false, .model = "m", .expected = "https://upstream.example/v1/responses" },
            .{ .provider = "openai-responses", .path = "/v1/chat/completions", .inbound = .openai, .stream = false, .model = "m", .expected = "https://upstream.example/v1/responses" },
            .{ .provider = "responses", .path = "/v1/chat/completions", .inbound = .openai, .stream = false, .model = "m", .expected = "https://upstream.example/v1/responses" },
            // 空 provider_type 与 bridge 一致按 openai 处理。
            .{ .provider = "", .path = "/whatever", .inbound = .openai, .stream = false, .model = "m", .expected = "https://upstream.example/v1/chat/completions" },
            .{ .provider = "passthrough", .path = "/custom/endpoint", .inbound = .openai, .stream = false, .model = "m", .expected = "https://upstream.example/custom/endpoint" },
        };
        for (cases) |case| {
            var route = candidate(case.provider);
            route.base_url = case.base_url;
            var prepared = try forward.adapter.prepare(a, &route, case.path, case.provider, case.inbound, case.stream, case.model, &.{});
            defer prepared.deinit(a);
            try std_ct.testing.expectEqualStrings(case.expected, prepared.url);
        }
    }

    /// 上游认证头选择的表驱动用例。
    const AdapterAuthCase = struct {
        provider: []const u8,
        expected_name: []const u8,
        expected_value: []const u8,
    };

    test "adapter 按服务商别名选择认证头" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const cases = [_]AdapterAuthCase{
            .{ .provider = "anthropic", .expected_name = "x-api-key", .expected_value = "sk-secret" },
            .{ .provider = "Anthropic", .expected_name = "x-api-key", .expected_value = "sk-secret" },
            .{ .provider = "claude", .expected_name = "x-api-key", .expected_value = "sk-secret" },
            .{ .provider = "google", .expected_name = "x-goog-api-key", .expected_value = "sk-secret" },
            .{ .provider = " GEMINI ", .expected_name = "x-goog-api-key", .expected_value = "sk-secret" },
            .{ .provider = "openai", .expected_name = "Authorization", .expected_value = "Bearer sk-secret" },
            .{ .provider = "openai-resp", .expected_name = "Authorization", .expected_value = "Bearer sk-secret" },
            .{ .provider = "", .expected_name = "Authorization", .expected_value = "Bearer sk-secret" },
        };
        for (cases) |case| {
            const route = candidate(case.provider);
            var prepared = try forward.adapter.prepare(a, &route, "/ignored", case.provider, .openai, false, "m", &.{});
            defer prepared.deinit(a);
            try std_ct.testing.expectEqualStrings(case.expected_name, prepared.auth_header.name);
            try std_ct.testing.expectEqualStrings(case.expected_value, prepared.auth_header.value);
        }
    }

    test "adapter 构造服务商认证并归一化 base_url 的 v1 前缀" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const route = candidate("openai");
        var prepared = try forward.adapter.prepare(a, &route, "/chat/completions", "openai", .openai, false, "m", &.{});
        defer prepared.deinit(a);
        try std_ct.testing.expectEqualStrings("https://upstream.example/v1/chat/completions", prepared.url);
        try std_ct.testing.expectEqualStrings("Authorization", prepared.auth_header.name);
        try std_ct.testing.expectEqualStrings("Bearer sk-secret", prepared.auth_header.value);

        const url = try forward.adapter.buildUrl(a, "openai", "https://upstream.example/v1/", "/ignored", .openai, "m", false);
        try std_ct.testing.expectEqualStrings("https://upstream.example/v1/chat/completions", url);
    }

    test "adapter 过滤客户端凭据和逐跳（hop by hop）头" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const headers = [_]gateway_pipeline_ct.Header{
            .{ .name = "Authorization", .value = "client" },
            .{ .name = "X-Api-Key", .value = "client" },
            .{ .name = "Proxy-Authorization", .value = "client" },
            .{ .name = "Content-Length", .value = "10" },
            .{ .name = "Accept", .value = "text/event-stream" },
            .{ .name = "User-Agent", .value = "sdk" },
        };
        const sanitized = try forward.adapter.sanitizeClientHeaders(a, &headers);
        try std_ct.testing.expectEqual(@as(usize, 2), sanitized.len);
        try std_ct.testing.expectEqualStrings("Accept", sanitized[0].name);
        try std_ct.testing.expectEqualStrings("User-Agent", sanitized[1].name);
    }

    test "sanitize 判定 trim 后的小写名，保留原样名与值" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const headers = [_]gateway_pipeline_ct.Header{
            // 前后空白 + 大小写混合的逐跳头 → 仍被拦截。
            .{ .name = "  Connection ", .value = "keep-alive" },
            .{ .name = "\tHOST\t", .value = "example" },
            // trim 后落在黑名单的大小写变体 → 拦截。
            .{ .name = "  COOKIE  ", .value = "sess" },
            // 前后空白的保留头 → 通过，且原样保留空白传给上游。
            .{ .name = " X-Custom ", .value = " v " },
        };
        const sanitized = try forward.adapter.sanitizeClientHeaders(a, &headers);
        try std_ct.testing.expectEqual(@as(usize, 1), sanitized.len);
        try std_ct.testing.expectEqualStrings(" X-Custom ", sanitized[0].name);
        try std_ct.testing.expectEqualStrings(" v ", sanitized[0].value);
    }

    test "sanitize 超长头名回退分配路径仍正确判定" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        // 超过栈缓冲（128B）的超长 CONNECTION 头 → 走 allocLowerString 路径并被拦截。
        var long_name: [200]u8 = undefined;
        @memset(long_name[0..], 'a');
        const conn = "connection";
        @memcpy(long_name[0..conn.len], conn);
        const headers = [_]gateway_pipeline_ct.Header{
            .{ .name = long_name[0..], .value = "x" },
            .{ .name = "Accept", .value = "*/*" },
        };
        const sanitized = try forward.adapter.sanitizeClientHeaders(a, &headers);
        try std_ct.testing.expectEqual(@as(usize, 2), sanitized.len);
        try std_ct.testing.expectEqualStrings(long_name[0..], sanitized[0].name);
        try std_ct.testing.expectEqualStrings("Accept", sanitized[1].name);
    }

    test "sanitize 空输入与全被过滤输入都返回空切片" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const empty = try forward.adapter.sanitizeClientHeaders(a, &.{});
        try std_ct.testing.expectEqual(@as(usize, 0), empty.len);

        const all_blocked = [_]gateway_pipeline_ct.Header{
            .{ .name = "Authorization", .value = "1" },
            .{ .name = "Cookie", .value = "2" },
            .{ .name = "Proxy-X", .value = "3" },
            .{ .name = "Host", .value = "4" },
            .{ .name = "Content-Length", .value = "5" },
        };
        const sanitized = try forward.adapter.sanitizeClientHeaders(a, &all_blocked);
        try std_ct.testing.expectEqual(@as(usize, 0), sanitized.len);
    }

    test "sanitize 恰好 128 字节头名走栈缓冲边界" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        // 恰好 128 字节（= max_inline_header_name）→ 走栈路径，`lowerString` 要求 dest.len >= s.len。
        var exact: [128]u8 = undefined;
        @memset(exact[0..], 'a');
        // 黑名单项也测一遍恰好 128B 的拦截（proxy- 前缀走栈路径）。
        var exact_blocked: [128]u8 = undefined;
        @memcpy(exact_blocked[0..6], "proxy-");
        @memset(exact_blocked[6..], 'b');

        const headers = [_]gateway_pipeline_ct.Header{
            .{ .name = exact[0..], .value = "ok" },
            .{ .name = exact_blocked[0..], .value = "no" },
        };
        const sanitized = try forward.adapter.sanitizeClientHeaders(a, &headers);
        try std_ct.testing.expectEqual(@as(usize, 1), sanitized.len);
        try std_ct.testing.expectEqualStrings(exact[0..], sanitized[0].name);
    }
};
