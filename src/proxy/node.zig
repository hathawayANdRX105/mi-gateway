//! `node` —— [`ProxyNode`] 的 egress 投影
//!
//! 节点类型与其 URL 解析住在 `gateway_core::proxy::node`：管理面解析并校验已存
//! 链接，而且必须能在不链接出站引擎的前提下做到。留在这里的是需要引擎的部分——
//! 把节点变成可拨号的 [`ProxySpec`]（Rust 侧是 `reqwest::Proxy`，经
//! `ClientBuilder::proxy()` 注入 `reqwest::Client`）。
//!
//! 协议握手（vless/vmess/ss/trojan/hysteria2/anytls/snell）也不在这里：
//! [`super::adapter`] 把节点映射成带传输链的适配器，握手发生在它的 `dial` 里。
//!
//! Rust 的 `reqwest::Client` 在 Zig 里没有对应物，因此 [`HttpClient`] 同时承担
//! 「客户端配置」和「直连 / HTTP CONNECT / SOCKS5 拨号」两件事——这正是
//! reqwest 在该 crate 中实际做的事。重定向策略 `none`、连接超时 5s、
//! `pool_max_idle_per_host=8` 作为配置常量保留。

const std = @import("std");
const Allocator = std.mem.Allocator;

const gateway_core = @import("gateway_core");
pub const BasicAuth = gateway_core.proxy.node.BasicAuth;
pub const NodeOpts = gateway_core.proxy.node.NodeOpts;
pub const ParseError = gateway_core.proxy.node.ParseError;
pub const ProxyNode = gateway_core.proxy.node.ProxyNode;
pub const ProxyScheme = gateway_core.proxy.node.ProxyScheme;

/// 代理规则转换失败。
///
/// Zig 用错误集 + [`proxySpecErrorMessage`] 提供可诊断文本。
pub const ProxySpecError = error{
    /// 该 scheme 需要协议适配器，不能转换为普通代理规则。
    ProxySchemeRequiresAdapter,
    /// Http/Socks5 节点的 URL 无法构建。
    InvalidProxyUrl,
};

/// 代理规则转换错误的诊断文本。
pub fn proxySpecErrorMessage(err: ProxySpecError) []const u8 {
    return switch (err) {
        error.ProxySchemeRequiresAdapter => "scheme requires a protocol adapter",
        error.InvalidProxyUrl => "invalid http/socks5 proxy url",
    };
}

/// 一条出站代理规则。
///
/// 借用 `node` 的字符串（Rust 侧 `reqwest::Proxy` 内部拥有副本）；节点在客户端
/// 生命周期内不变，因此不需要复制。
pub const ProxySpec = struct {
    scheme: ProxyScheme,
    host: []const u8,
    port: u16,
    auth: ?BasicAuth,
};

/// 转换成 [`ProxySpec`]（Rust `to_reqwest_proxy`）。
///
/// - 直连 -> `null`
/// - Http/Socks5 -> 带 scheme/host/port 的规则 + `auth`（若有）
/// - Vless/Vmess/Shadowsocks/Trojan/Hysteria2/AnyTls/Snell ->
///   `error.ProxySchemeRequiresAdapter`（这些需要协议适配器）
///
/// auth 单独传递而不是塞进 URL，避免特殊字符转义问题（与 Rust 的
/// `.basic_auth()` 选择一致）。
pub fn toProxySpec(node: *const ProxyNode) ProxySpecError!?ProxySpec {
    return switch (node.scheme) {
        .direct => null,
        .http, .socks5 => {
            if (node.host.len == 0 or node.port == 0) return error.InvalidProxyUrl;
            return .{
                .scheme = node.scheme,
                .host = node.host,
                .port = node.port,
                .auth = node.auth,
            };
        },
        .vless, .vmess, .shadowsocks, .trojan, .hysteria2, .any_tls, .snell => error.ProxySchemeRequiresAdapter,
    };
}

/// 连接超时上限（Rust `build_client`：`connect_timeout(5s)`）。
pub const connect_timeout_ns: u64 = 5 * std.time.ns_per_s;
/// 每 host 空闲连接上限（Rust `pool_max_idle_per_host(8)`）。
pub const pool_max_idle_per_host: u32 = 8;

/// 出站 HTTP 客户端（Rust `reqwest::Client` 的投影）。
///
/// 配置：重定向禁用、连接超时 5s、可选代理规则。引用计数，供
/// `gateway_cache.TtlCache` 按 `(node id, config fingerprint)` 缓存。
pub const HttpClient = struct {
    allocator: Allocator,
    refs: std.atomic.Value(u32),
    /// 代理规则；`null` 表示直连。
    proxy: ?ProxySpec,
    /// 连接超时（纳秒）。
    connect_timeout_ns: u64 = connect_timeout_ns,

    pub fn create(allocator: Allocator, proxy: ?ProxySpec) Allocator.Error!*HttpClient {
        const self = try allocator.create(HttpClient);

        self.* = .{ .allocator = allocator, .refs = .init(1), .proxy = proxy };
        return self;
    }

    pub fn retain(self: *HttpClient) *HttpClient {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }

    pub fn release(self: *HttpClient) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) self.allocator.destroy(self);
    }

    /// 拨号到 `host:port`：直连、HTTP CONNECT 或 SOCKS5（取决于 `proxy`）。
    ///
    /// 返回已建立的隧道 TCP 流；协议层（TLS/HTTP）由调用方负责，与 reqwest 的
    /// 代理注入语义一致。
    pub fn dial(self: *const HttpClient, io: std.Io, host: []const u8, port: u16) !std.Io.net.Stream {
        const spec = self.proxy orelse
            return connectWithTimeout(io, host, port, self.connect_timeout_ns);
        switch (spec.scheme) {
            .http => {
                const stream = try connectWithTimeout(io, spec.host, spec.port, self.connect_timeout_ns);
                errdefer stream.close(io);
                try httpConnect(stream, io, host, port, spec.auth);
                return stream;
            },
            .socks5 => {
                const stream = try connectWithTimeout(io, spec.host, spec.port, self.connect_timeout_ns);
                errdefer stream.close(io);
                try socks5Connect(stream, io, host, port, spec.auth);
                return stream;
            },
            else => return error.InvalidProxySpec,
        }
    }
};

const ConnectRace = union(enum) {
    dial: anyerror!std.Io.net.Stream,
    timer: void,
};

const ConnectTask = struct {
    fn dial(io: std.Io, host: []const u8, port: u16) anyerror!std.Io.net.Stream {
        if (std.Io.net.IpAddress.parse(host, port)) |address| {
            var addr = address;
            return addr.connect(io, .{ .mode = .stream });
        } else |_| {}

        const name = try std.Io.net.HostName.init(host);
        return name.connect(io, port, .{ .mode = .stream });
    }

    fn timer(io: std.Io, ns: u64) void {
        std.Io.sleep(io, std.Io.Duration.fromNanoseconds(@intCast(ns)), .awake) catch {};
    }
};

/// 带超时的 TCP 连接（`host` 可为域名、IPv4 或 IPv6 字面量）。
///
/// `std.Io` 的 `ConnectOptions.timeout` 在 Threaded 实现里是 TODO（会 panic），
/// 因此用 `Select` 让「拨号」与「计时器」赛跑，先到者决定结果——与 Rust 侧
/// `tokio::time::timeout(dial_tcp)` 的语义一致。
pub fn connectWithTimeout(io: std.Io, host: []const u8, port: u16, timeout_ns: u64) !std.Io.net.Stream {
    var buffer: [2]ConnectRace = undefined;
    var select = std.Io.Select(ConnectRace).init(io, &buffer);
    defer while (select.cancel()) |result| {
        switch (result) {
            .dial => |maybe| if (maybe) |stream| stream.close(io) else |_| {},
            .timer => {},
        }
    };

    select.async(.timer, ConnectTask.timer, .{ io, timeout_ns });
    select.async(.dial, ConnectTask.dial, .{ io, host, port });

    switch (try select.await()) {
        .dial => |maybe| return maybe,
        .timer => return error.timeout,
    }
}

/// 逐字节读到填满（低层 `Stream.read`，不引入会吞掉后续字节的缓冲）。
pub fn readExact(stream: std.Io.net.Stream, io: std.Io, out: []u8) !void {
    var filled: usize = 0;
    while (filled < out.len) {
        var slice = out[filled..];
        const n = try stream.read(io, (&slice)[0..1]);
        if (n == 0) return error.EndOfStream;
        filled += n;
    }
}

/// 一次性写完并 flush（握手期的小写入）。
pub fn writeAll(stream: std.Io.net.Stream, io: std.Io, data: []const u8) !void {
    var buffer: [512]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    try writer.interface.writeAll(data);
    try writer.interface.flush();
}

/// `host:port` 的 authority 文本；IPv6 字面量补方括号。
pub fn formatAuthority(buffer: []u8, host: []const u8, port: u16) ![]const u8 {
    const needs_brackets = std.mem.indexOfScalar(u8, host, ':') != null and
        !(std.mem.startsWith(u8, host, "[") and std.mem.endsWith(u8, host, "]"));

    if (needs_brackets) return std.fmt.bufPrint(buffer, "[{s}]:{d}", .{ host, port });
    return std.fmt.bufPrint(buffer, "{s}:{d}", .{ host, port });
}

/// HTTP CONNECT 隧道（Rust 由 reqwest 完成；这里手写同样的请求）。
fn httpConnect(stream: std.Io.net.Stream, io: std.Io, host: []const u8, port: u16, auth: ?BasicAuth) !void {
    var authority_buffer: [320]u8 = undefined;
    const authority = try formatAuthority(&authority_buffer, host, port);

    var request_buffer: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&request_buffer);
    try writer.print("CONNECT {s} HTTP/1.1\r\nHost: {s}\r\n", .{ authority, authority });

    if (auth) |credentials| {
        // Basic base64(user:pass) 凭据
        var raw_buffer: [512]u8 = undefined;
        const raw = std.fmt.bufPrint(&raw_buffer, "{s}:{s}", .{ credentials.user, credentials.pass }) catch
            return error.InvalidProxyAuth;
        var encoded_buffer: [1024]u8 = undefined;
        const encoded = std.base64.standard.Encoder.encode(&encoded_buffer, raw);
        try writer.print("Proxy-Authorization: Basic {s}\r\n", .{encoded});
    }

    try writer.writeAll("\r\n");
    try writeAll(stream, io, writer.buffered());

    // 读响应头直到空行；要求 2xx。
    var head: [2048]u8 = undefined;
    var used: usize = 0;
    while (true) {
        if (used == head.len) return error.InvalidProxyResponse;
        var byte: [1]u8 = undefined;
        try readExact(stream, io, &byte);
        head[used] = byte[0];
        used += 1;
        if (used >= 4 and std.mem.eql(u8, head[used - 4 .. used], "\r\n\r\n")) break;
    }

    const response = head[0..used];
    const space = std.mem.indexOfScalar(u8, response, ' ') orelse return error.InvalidProxyResponse;
    const status_text = response[space + 1 ..];

    if (status_text.len < 3) return error.InvalidProxyResponse;
    const status = std.fmt.parseInt(u16, status_text[0..3], 10) catch return error.InvalidProxyResponse;

    if (status < 200 or status >= 300) return error.ProxyConnectFailed;
}

/// SOCKS5 隧道（RFC 1928 + RFC 1929 用户名/密码认证）。
fn socks5Connect(stream: std.Io.net.Stream, io: std.Io, host: []const u8, port: u16, auth: ?BasicAuth) !void {
    // 问候：no-auth +（可选）username/password。
    if (auth) |_| {
        try writeAll(stream, io, &[_]u8{ 0x05, 0x02, 0x00, 0x02 });
    } else {
        try writeAll(stream, io, &[_]u8{ 0x05, 0x01, 0x00 });
    }

    var method: [2]u8 = undefined;
    try readExact(stream, io, &method);
    if (method[0] != 0x05) return error.InvalidSocksResponse;
    switch (method[1]) {
        0x00 => {},
        0x02 => {
            const credentials = auth orelse return error.SocksAuthRequired;
            if (credentials.user.len > 255 or credentials.pass.len > 255) return error.InvalidProxyAuth;
            var auth_buffer: [520]u8 = undefined;
            var auth_len: usize = 0;
            auth_buffer[auth_len] = 0x01;
            auth_len += 1;
            auth_buffer[auth_len] = @intCast(credentials.user.len);
            auth_len += 1;
            @memcpy(auth_buffer[auth_len..][0..credentials.user.len], credentials.user);
            auth_len += credentials.user.len;
            auth_buffer[auth_len] = @intCast(credentials.pass.len);
            auth_len += 1;
            @memcpy(auth_buffer[auth_len..][0..credentials.pass.len], credentials.pass);
            auth_len += credentials.pass.len;

            try writeAll(stream, io, auth_buffer[0..auth_len]);
            var auth_reply: [2]u8 = undefined;
            try readExact(stream, io, &auth_reply);
            if (auth_reply[1] != 0x00) return error.SocksAuthFailed;
        },
        else => return error.SocksMethodRejected,
    }

    // CONNECT：优先 IP 字面量，否则域名（远端 DNS）。
    var request: [300]u8 = undefined;
    var len: usize = 0;
    request[len] = 0x05;
    request[len + 1] = 0x01;
    request[len + 2] = 0x00;
    len += 3;
    if (std.Io.net.Ip4Address.parse(host, port)) |ip4| {
        request[len] = 0x01;
        len += 1;
        @memcpy(request[len..][0..4], &ip4.bytes);
        len += 4;
    } else |_| {
        if (std.Io.net.Ip6Address.parse(host, port)) |ip6| {
            request[len] = 0x04;
            len += 1;
            @memcpy(request[len..][0..16], &ip6.bytes);
            len += 16;
        } else |_| {
            if (host.len == 0 or host.len > 255) return error.InvalidSocksTarget;
            request[len] = 0x03;
            len += 1;
            request[len] = @intCast(host.len);
            len += 1;
            @memcpy(request[len..][0..host.len], host);
            len += host.len;
        }
    }

    request[len] = @intCast(port >> 8);
    request[len + 1] = @intCast(port & 0xff);
    len += 2;
    try writeAll(stream, io, request[0..len]);

    const reply_source = Socks5ReplySource{ .stream = stream, .io = io };
    try readSocks5Reply(reply_source);
}

/// SOCKS5 应答的按需读取器。
///
/// 直接转发到 [`readExact`]，不在流上做缓冲预读：预读会把隧道里紧随应答的
/// 首段数据吞进缓冲区，之后调用方就再也看不到它。
const Socks5ReplySource = struct {
    stream: std.Io.net.Stream,
    io: std.Io,

    fn read(self: Socks5ReplySource, out: []u8) anyerror!void {
        return readExact(self.stream, self.io, out);
    }
};

/// 校验并吞掉 SOCKS5 CONNECT 应答（RFC 1928 §6）。
///
/// 应答形状：`VER REP RSV ATYP BND.ADDR BND.PORT`。
/// - `VER` 必须是 0x05，`RSV` 必须是 0；
/// - `REP != 0` 表示 CONNECT 失败；
/// - `ATYP=0x03`（域名）时 `BND.ADDR` 以 1 字节长度开头，最长 255 字节；
///   丢弃缓冲必须能容纳 255 字节，否则会越界读。
fn readSocks5Reply(reader: anytype) !void {
    var head: [4]u8 = undefined;
    try reader.read(&head);
    if (head[0] != 0x05 or head[2] != 0x00) return error.InvalidSocksResponse;
    if (head[1] != 0x00) return error.SocksConnectFailed;

    const address_len: usize = switch (head[3]) {
        0x01 => 4,
        0x04 => 16,
        0x03 => blk: {
            var length: [1]u8 = undefined;
            try reader.read(&length);
            break :blk length[0];
        },
        else => return error.InvalidSocksResponse,
    };

    // 域名长度是 u8，最大 255；[256]u8 保证不会越界。
    var discard: [256]u8 = undefined;
    if (address_len > discard.len) return error.InvalidSocksResponse;
    try reader.read(discard[0..address_len]);

    var port_bytes: [2]u8 = undefined;
    try reader.read(&port_bytes);
}

const test_node_tests_socks5_reply = struct {
    /// 假应答源：按顺序交出预置字节，模拟不预读的 stream。
    const FakeReplySource = struct {
        bytes: []const u8,
        offset: usize = 0,

        fn read(self: *FakeReplySource, out: []u8) !void {
            if (self.offset + out.len > self.bytes.len) return error.EndOfStream;
            @memcpy(out, self.bytes[self.offset..][0..out.len]);
            self.offset += out.len;
        }
    };

    const domain_reply = [_]u8{ 0x05, 0x00, 0x00, 0x03, 0xff } ++
        @as([255]u8, @splat('a')) ++ [_]u8{ 0x01, 0xbb };

    test "socks5 应答接受 255 字节域名绑定地址" {
        var source = FakeReplySource{ .bytes = &domain_reply };
        try readSocks5Reply(&source);
        try std.testing.expectEqual(domain_reply.len, source.offset);
    }

    test "socks5 应答接受 ipv4 和 ipv6 绑定地址" {
        const ipv4_reply = [_]u8{ 0x05, 0x00, 0x00, 0x01, 1, 2, 3, 4, 0x00, 0x50 };
        var ipv4_source = FakeReplySource{ .bytes = &ipv4_reply };
        try readSocks5Reply(&ipv4_source);
        try std.testing.expectEqual(ipv4_reply.len, ipv4_source.offset);

        const ipv6_reply = [_]u8{ 0x05, 0x00, 0x00, 0x04 } ++
            @as([16]u8, @splat(0)) ++ [_]u8{ 0x01, 0xbb };
        var ipv6_source = FakeReplySource{ .bytes = &ipv6_reply };
        try readSocks5Reply(&ipv6_source);
        try std.testing.expectEqual(ipv6_reply.len, ipv6_source.offset);
    }

    test "socks5 应答拒绝非零保留字节" {
        const reply = [_]u8{ 0x05, 0x00, 0x01, 0x01, 1, 2, 3, 4, 0x00, 0x50 };
        var source = FakeReplySource{ .bytes = &reply };
        try std.testing.expectError(error.InvalidSocksResponse, readSocks5Reply(&source));
    }

    test "socks5 应答拒绝连接失败和未知地址类型" {
        const failed = [_]u8{ 0x05, 0x05, 0x00, 0x01, 1, 2, 3, 4, 0x00, 0x50 };
        var failed_source = FakeReplySource{ .bytes = &failed };
        try std.testing.expectError(error.SocksConnectFailed, readSocks5Reply(&failed_source));

        const unknown_atyp = [_]u8{ 0x05, 0x00, 0x00, 0x02, 0x00, 0x00 };
        var unknown_source = FakeReplySource{ .bytes = &unknown_atyp };
        try std.testing.expectError(error.InvalidSocksResponse, readSocks5Reply(&unknown_source));
    }

    test "socks5 应答拒绝截断的域名绑定地址" {
        // 声明 255 字节域名但只给 3 字节。
        const truncated = [_]u8{ 0x05, 0x00, 0x00, 0x03, 0xff, 'a', 'b', 'c' };
        var source = FakeReplySource{ .bytes = &truncated };
        try std.testing.expectError(error.EndOfStream, readSocks5Reply(&source));
    }
};
