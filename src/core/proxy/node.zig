//! `node` —— `ProxyNode`：一个解析后的代理节点
//!
//! 解析只是配置映射，从不拨号：分享链接或 URL 变成一个 [`ProxyNode`] 值。协议
//! 握手（HTTP CONNECT / SOCKS5 走 reqwest，vless/vmess/ss/trojan 走 meow 适配器）
//! 属于 `gateway-proxy` —— 正是为了让管理面能在不把出站引擎拉进闭包的前提下
//! 点名一个节点。
//!
//! reqwest 投影（`to_reqwest_proxy`）同理留在 `gateway-proxy`：那是引擎类型。

const std = @import("std");
const Allocator = std.mem.Allocator;

/// 代理协议。
pub const ProxyScheme = enum {
    direct,
    http,
    socks5,
    vless,
    vmess,
    shadowsocks,
    trojan,
    hysteria2,
    any_tls,
    snell,

    /// 分享链接 scheme 文本（`direct` 没有线上 scheme，仅为词汇完整性保留）。
    pub fn wireName(self: ProxyScheme) []const u8 {
        return switch (self) {
            .direct => "direct",
            .http => "http",
            .socks5 => "socks5",
            .vless => "vless",
            .vmess => "vmess",
            .shadowsocks => "ss",
            .trojan => "trojan",
            .hysteria2 => "hysteria2",
            .any_tls => "anytls",
            .snell => "snell",
        };
    }
};

/// HTTP/SOCKS 代理的基础认证。
pub const BasicAuth = struct {
    user: []const u8,
    pass: []const u8,

    pub fn init(allocator: Allocator, user: []const u8, pass: []const u8) Allocator.Error!BasicAuth {
        const owned_user = try allocator.dupe(u8, user);
        errdefer allocator.free(owned_user);

        return .{ .user = owned_user, .pass = try allocator.dupe(u8, pass) };
    }

    pub fn deinit(self: *const BasicAuth, allocator: Allocator) void {
        allocator.free(self.user);
        allocator.free(self.pass);
    }

    pub fn dupe(self: BasicAuth, allocator: Allocator) Allocator.Error!BasicAuth {
        return init(allocator, self.user, self.pass);
    }
};

/// 节点传输选项（从 URL 查询串解析）。
///
/// vless / vmess / hysteria2 / anytls / snell 五种协议共用；其他协议恒为 null。
/// 字段语义与默认值不变（Rust 侧从 `VlessOpts` 纯符号改名为 `NodeOpts`）。
///
/// 查询参数键沿用常见分享链接约定：
/// - `flow=xtls-rprx-vision` —— XTLS-Vision 内层流模式（VLESS）
/// - `sni=<domain>` —— TLS / REALITY / Hysteria2 / `AnyTLS` 的 SNI
/// - `pbk=` —— REALITY 服务端 X25519 公钥（64 位 hex 或 43 位 base64url；
///   存在即标记 REALITY 节点）
/// - `sid=<0-16hex>` —— REALITY 短 ID（默认全零）
/// - `insecure=1` / `allowInsecure=1` —— 跳过证书校验
/// - `version=v4|v5` —— Snell 版本（默认 v5）
/// - `obfs=http|tls` —— Snell 混淆（默认无）
/// - `obfs-uri=` —— Snell 混淆主机/URI
/// - `type=ws` / `path=/xxx` —— WebSocket 传输（path 存在即标记 WS 节点）
/// - `host=<sni domain>` —— WebSocket Host 头（可选；默认 SNI 或 host）
/// - `fp=` / `fingerprint=` —— uTLS 指纹（需要引擎的 `utls` feature）
pub const NodeOpts = struct {
    /// XTLS 流模式；目前只识别 `xtls-rprx-vision`。
    flow: ?[]const u8 = null,
    /// TLS / REALITY SNI。
    sni: ?[]const u8 = null,
    /// REALITY 公钥（64 hex 或 43 base64url），与 `sid` 配对。
    pbk: ?[]const u8 = null,
    /// REALITY 短 ID（hex，0-16 字符）。
    sid: ?[]const u8 = null,
    /// 跳过 TLS 证书校验。
    insecure: bool = false,
    /// Snell 版本。
    version: ?[]const u8 = null,
    /// Snell 混淆类型。
    obfs: ?[]const u8 = null,
    /// Snell 混淆主机/URI。
    obfs_uri: ?[]const u8 = null,
    /// WebSocket 路径（查询参数键 "path"）。
    ws_path: ?[]const u8 = null,
    /// WebSocket Host 头（查询参数键 "host"）。
    ws_host: ?[]const u8 = null,
    /// uTLS 指纹（`fingerprint=chrome` / `fp=chrome`）；需要引擎的 `utls` feature。
    fingerprint: ?[]const u8 = null,

    pub const initial: NodeOpts = .{};

    pub fn deinit(self: *const NodeOpts, allocator: Allocator) void {
        freeOptional(allocator, self.flow);
        freeOptional(allocator, self.sni);
        freeOptional(allocator, self.pbk);
        freeOptional(allocator, self.sid);
        freeOptional(allocator, self.version);
        freeOptional(allocator, self.obfs);
        freeOptional(allocator, self.obfs_uri);
        freeOptional(allocator, self.ws_path);
        freeOptional(allocator, self.ws_host);
        freeOptional(allocator, self.fingerprint);
    }

    pub fn dupe(self: NodeOpts, allocator: Allocator) Allocator.Error!NodeOpts {
        var out = NodeOpts{ .insecure = self.insecure };
        errdefer out.deinit(allocator);
        out.flow = try dupeOptional(allocator, self.flow);
        out.sni = try dupeOptional(allocator, self.sni);
        out.pbk = try dupeOptional(allocator, self.pbk);
        out.sid = try dupeOptional(allocator, self.sid);
        out.version = try dupeOptional(allocator, self.version);
        out.obfs = try dupeOptional(allocator, self.obfs);
        out.obfs_uri = try dupeOptional(allocator, self.obfs_uri);
        out.ws_path = try dupeOptional(allocator, self.ws_path);
        out.ws_host = try dupeOptional(allocator, self.ws_host);
        out.fingerprint = try dupeOptional(allocator, self.fingerprint);

        return out;
    }
};

fn dupeOptional(allocator: Allocator, text: ?[]const u8) Allocator.Error!?[]const u8 {
    if (text) |value| return try allocator.dupe(u8, value);
    return null;
}

fn freeOptional(allocator: Allocator, text: ?[]const u8) void {
    if (text) |value| allocator.free(value);
}

pub const ProxyNode = struct {
    id: i64,
    scheme: ProxyScheme,
    host: []const u8,
    port: u16,
    auth: ?BasicAuth = null,
    /// 节点传输选项（vless/vmess/hysteria2/anytls/snell 共用）；其他协议为 null。
    opts: ?NodeOpts = null,
    channel_keys: []const []const u8 = &.{},
    priority: i32 = 0,

    pub fn deinit(self: *const ProxyNode, allocator: Allocator) void {
        allocator.free(self.host);
        if (self.auth) |*auth| auth.deinit(allocator);
        if (self.opts) |*opts| opts.deinit(allocator);
        for (self.channel_keys) |key| allocator.free(key);
        allocator.free(self.channel_keys);
    }

    pub fn deepDupe(self: ProxyNode, allocator: Allocator) Allocator.Error!ProxyNode {
        var out = ProxyNode{
            .id = self.id,
            .scheme = self.scheme,
            .host = try allocator.dupe(u8, self.host),
            .port = self.port,
            .auth = null,
            .opts = null,
            .channel_keys = &.{},
            .priority = self.priority,
        };
        errdefer out.deinit(allocator);

        if (self.auth) |auth| out.auth = try auth.dupe(allocator);
        if (self.opts) |opts| out.opts = try opts.dupe(allocator);

        out.channel_keys = try dupeStringList(allocator, self.channel_keys);

        return out;
    }

    /// 解析原始代理 URL 字符串（接受 `http://user:pass@host:port` / `socks5://...` /
    /// `socks5h://...` / `vless://...` / `vmess://...` / `ss://...` / `trojan://...` /
    /// `hysteria2://...` / `anytls://...` / `snell://...`）。
    ///
    /// - scheme 映射：http/https → Http，socks5/socks5h → Socks5，vless:// → Vless，
    ///   vmess:// → Vmess，ss:// → Shadowsocks，trojan:// → Trojan，
    ///   hysteria2:// → Hysteria2，anytls:// → `AnyTls`，snell:// → Snell
    /// - host 必填；缺 host 是错误
    /// - 端口：vless/vmess/trojan/hysteria2/anytls/snell 默认 443，socks5 1080，
    ///   http 8080；ss 没有标准默认（必须显式端口，缺失即错误）
    /// - auth：`username()`/`password()` 非空时填 `auth`；只有 user 时 pass 为空串
    /// - 返回的 id=0、`channel_keys`=[]、priority=0，由调用方稍后填充
    ///
    /// 所有权：成功节点与其字符串归调用方（`ProxyNode.deinit`）；失败携带的
    /// `ParseError` 消息同样归调用方。
    pub fn parseUrl(allocator: Allocator, url: []const u8) Allocator.Error!ParseOutcome {
        const uri = std.Uri.parse(url) catch |err| {
            return invalid(allocator, "url parse failed: {s}", .{@errorName(err)});
        };
        const scheme = schemeFromStr(uri.scheme) orelse
            return invalid(allocator, "unsupported proxy scheme: {s}", .{uri.scheme});

        var host_buffer: [1024]u8 = undefined;
        const host_component = uri.host orelse
            return invalid(allocator, "missing host", .{});
        const host_raw = host_component.toRaw(&host_buffer) catch
            return invalid(allocator, "missing host", .{});
        if (host_raw.len == 0) return invalid(allocator, "missing host", .{});

        const port = switch (scheme) {
            .shadowsocks => uri.port orelse
                return invalid(allocator, "ss scheme requires explicit port", .{}),
            .socks5 => uri.port orelse 1080,
            .vless, .vmess, .trojan, .hysteria2, .any_tls, .snell => uri.port orelse 443,
            // Http（Direct 从不进入解析器）
            else => uri.port orelse 8080,
        };

        const opts = try optsFromQuery(allocator, uri, scheme);
        // `invalid(...)` 是正常返回（不是 error），errdefer 不会触发；用 committed
        // 标记保证所有退出路径（含 invalid）都释放 opts。
        var opts_committed = false;
        defer if (!opts_committed) {
            if (opts) |parsed| parsed.deinit(allocator);
        };

        var auth: ?BasicAuth = null;
        var auth_committed = false;
        defer if (!auth_committed) {
            if (auth) |parsed| parsed.deinit(allocator);
        };

        if (uri.user) |user_component| {
            var user_buffer: [2048]u8 = undefined;
            const user_raw = user_component.toRaw(&user_buffer) catch
                return invalid(allocator, "proxy username too long", .{});
            if (user_raw.len != 0) {
                var password_buffer: [2048]u8 = undefined;
                const password_raw: []const u8 = if (uri.password) |password_component|
                    password_component.toRaw(&password_buffer) catch
                        return invalid(allocator, "proxy password too long", .{})
                else
                    "";
                auth = try BasicAuth.init(allocator, user_raw, password_raw);
            }
        }

        const host = try allocator.dupe(u8, host_raw);
        errdefer allocator.free(host);

        opts_committed = true;
        auth_committed = true;

        return .{ .node = .{
            .id = 0,
            .scheme = scheme,
            .host = host,
            .port = port,
            .auth = auth,
            .opts = opts,
            .channel_keys = &.{},
            .priority = 0,
        } };
    }
};

/// URL scheme → [`ProxyScheme`]；未知 scheme 返回 null（调用方转成错误）。
fn schemeFromStr(scheme: []const u8) ?ProxyScheme {
    if (std.ascii.eqlIgnoreCase(scheme, "http") or std.ascii.eqlIgnoreCase(scheme, "https")) return .http;
    if (std.ascii.eqlIgnoreCase(scheme, "socks5") or std.ascii.eqlIgnoreCase(scheme, "socks5h")) return .socks5;
    if (std.ascii.eqlIgnoreCase(scheme, "vless")) return .vless;
    if (std.ascii.eqlIgnoreCase(scheme, "vmess")) return .vmess;
    if (std.ascii.eqlIgnoreCase(scheme, "ss")) return .shadowsocks;
    if (std.ascii.eqlIgnoreCase(scheme, "trojan")) return .trojan;
    if (std.ascii.eqlIgnoreCase(scheme, "hysteria2")) return .hysteria2;
    if (std.ascii.eqlIgnoreCase(scheme, "anytls")) return .any_tls;
    if (std.ascii.eqlIgnoreCase(scheme, "snell")) return .snell;
    return null;
}

/// 解析查询参数：VLESS / `VMess`（ws 传输）/ Hysteria2 / `AnyTLS` / Snell 共享
/// [`NodeOpts`]；其他协议恒为 null。
fn optsFromQuery(allocator: Allocator, uri: std.Uri, scheme: ProxyScheme) Allocator.Error!?NodeOpts {
    const needs_opts = switch (scheme) {
        .vless, .vmess, .hysteria2, .any_tls, .snell => true,
        else => false,
    };
    if (!needs_opts) return null;

    var opts = NodeOpts{};
    errdefer opts.deinit(allocator);
    const query_component = uri.query orelse return opts;
    var query_buffer: [4096]u8 = undefined;
    const query_raw = query_component.toRaw(&query_buffer) catch return opts;

    var pairs = std.mem.splitScalar(u8, query_raw, '&');
    while (pairs.next()) |pair| {
        if (pair.len == 0) continue;
        const equals = std.mem.indexOfScalar(u8, pair, '=');
        const raw_key = if (equals) |index| pair[0..index] else pair;
        const raw_value = if (equals) |index| pair[index + 1 ..] else "";
        // form-urlencoded：查询串里的 `+` 表示空格。
        var key_buffer: [256]u8 = undefined;
        const key = decodeFormComponent(&key_buffer, raw_key) catch continue;
        var value_buffer: [4096]u8 = undefined;
        const value = decodeFormComponent(&value_buffer, raw_value) catch continue;

        if (std.mem.eql(u8, key, "flow")) {
            try setOpt(allocator, &opts.flow, value);
        } else if (std.mem.eql(u8, key, "sni")) {
            try setOpt(allocator, &opts.sni, value);
        } else if (std.mem.eql(u8, key, "pbk")) {
            try setOpt(allocator, &opts.pbk, value);
        } else if (std.mem.eql(u8, key, "sid")) {
            try setOpt(allocator, &opts.sid, value);
        } else if (std.mem.eql(u8, key, "insecure") or std.mem.eql(u8, key, "allowInsecure")) {
            // 分享链接习惯写 insecure=1，而不是 Rust 布尔字面量。
            opts.insecure = std.mem.eql(u8, value, "1") or std.ascii.eqlIgnoreCase(value, "true");
        } else if (std.mem.eql(u8, key, "version")) {
            try setOpt(allocator, &opts.version, value);
        } else if (std.mem.eql(u8, key, "obfs")) {
            try setOpt(allocator, &opts.obfs, value);
        } else if (std.mem.eql(u8, key, "obfs-uri")) {
            try setOpt(allocator, &opts.obfs_uri, value);
        } else if (std.mem.eql(u8, key, "fp") or std.mem.eql(u8, key, "fingerprint")) {
            try setOpt(allocator, &opts.fingerprint, value);
        } else if (std.mem.eql(u8, key, "path")) {
            try setOpt(allocator, &opts.ws_path, value);
        } else if (std.mem.eql(u8, key, "host")) {
            try setOpt(allocator, &opts.ws_host, value);
        }
    }
    return opts;
}

/// 覆盖式写入一个可选的查询参数。
///
/// 重复键（`?sni=a&sni=b`）必须以最后一个为准；直接覆盖指针会泄漏前一个值，
/// 所以先分配新值再释放旧值。
fn setOpt(allocator: Allocator, slot: *?[]const u8, value: []const u8) Allocator.Error!void {
    const owned = try allocator.dupe(u8, value);

    // 先成功分配再释放旧值，OOM 时保留原值。
    if (slot.*) |old| allocator.free(old);

    slot.* = owned;
}

/// form-urlencoded 分量的解码：`+` → 空格。`std.Uri` 的 `toRaw` 已经解掉
/// 百分号转义，因此这里只剩 `+`。
fn decodeFormComponent(buffer: []u8, text: []const u8) error{NoSpaceLeft}![]const u8 {
    if (text.len > buffer.len) return error.NoSpaceLeft;
    for (text, 0..) |byte, index| {
        buffer[index] = if (byte == '+') ' ' else byte;
    }
    return buffer[0..text.len];
}

fn dupeStringList(allocator: Allocator, items: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try allocator.alloc([]const u8, items.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |item| allocator.free(item);
        allocator.free(out);
    }

    for (items, 0..) |item, index| {
        out[index] = try allocator.dupe(u8, item);
        filled += 1;
    }

    return out;
}

/// 解析错误（Rust 侧 `enum ParseError { Invalid(String) }` 的对应物）。
pub const ParseError = struct {
    message: []u8,

    pub fn deinit(self: *const ParseError, allocator: Allocator) void {
        allocator.free(self.message);
    }

    pub fn text(self: *const ParseError) []const u8 {
        return self.message;
    }
};

/// `Result<ProxyNode, ParseError>` 的 Zig 形状。
pub const ParseOutcome = union(enum) {
    node: ProxyNode,
    invalid: ParseError,

    pub fn deinit(self: *const ParseOutcome, allocator: Allocator) void {
        switch (self.*) {
            .node => |node| node.deinit(allocator),
            .invalid => |parse_error| parse_error.deinit(allocator),
        }
    }
};

fn invalid(allocator: Allocator, comptime fmt: []const u8, args: anytype) Allocator.Error!ParseOutcome {
    return .{ .invalid = .{ .message = try std.fmt.allocPrint(allocator, fmt, args) } };
}

/// 百分号解码（`percent_encoding::percent_decode_str(...).decode_utf8_lossy()` 的
/// 对应物）：先解 `%XX`，再对非法 UTF-8 序列做 U+FFFD 替换。
pub fn percentDecode(allocator: Allocator, text: []const u8) Allocator.Error![]u8 {
    var decoded: std.ArrayListUnmanaged(u8) = .empty;
    defer decoded.deinit(allocator);

    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == '%' and index + 2 < text.len) {
            const high = std.fmt.charToDigit(text[index + 1], 16) catch {
                try decoded.append(allocator, text[index]);
                index += 1;
                continue;
            };
            const low = std.fmt.charToDigit(text[index + 2], 16) catch {
                try decoded.append(allocator, text[index]);
                index += 1;
                continue;
            };
            try decoded.append(allocator, @intCast(high * 16 + low));
            index += 3;
        } else {
            try decoded.append(allocator, text[index]);
            index += 1;
        }
    }

    return lossyUtf8(allocator, decoded.items);
}

/// 把字节串转成合法 UTF-8，非法序列替换为 U+FFFD（`decode_utf8_lossy` 语义）。
fn lossyUtf8(allocator: Allocator, bytes: []const u8) Allocator.Error![]u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return allocator.dupe(u8, bytes);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    var index: usize = 0;
    while (index < bytes.len) {
        const length = std.unicode.utf8ByteSequenceLength(bytes[index]) catch {
            try out.appendSlice(allocator, &std.unicode.replacement_character_utf8);
            index += 1;
            continue;
        };
        if (index + length > bytes.len or !std.unicode.utf8ValidateSlice(bytes[index .. index + length])) {
            try out.appendSlice(allocator, &std.unicode.replacement_character_utf8);
            index += 1;
            continue;
        }
        try out.appendSlice(allocator, bytes[index .. index + length]);
        index += length;
    }

    return out.toOwnedSlice(allocator);
}

test "parseUrl 映射 scheme、port 和 auth" {
    const allocator = std.testing.allocator;
    const result = try ProxyNode.parseUrl(allocator, "socks5://us%40er:p%40ss@proxy.example.com:1080?x=1");
    switch (result) {
        .node => |node| {
            defer node.deinit(allocator);
            try std.testing.expectEqual(ProxyScheme.socks5, node.scheme);
            try std.testing.expectEqualStrings("proxy.example.com", node.host);
            try std.testing.expectEqual(@as(u16, 1080), node.port);
            try std.testing.expectEqualStrings("us@er", node.auth.?.user);
            try std.testing.expectEqualStrings("p@ss", node.auth.?.pass);
            try std.testing.expect(node.opts == null);
        },
        .invalid => return error.UnexpectedParseFailure,
    }
}

test "parseUrl 应用协议默认端口并拒绝未知 scheme" {
    const allocator = std.testing.allocator;
    const result = try ProxyNode.parseUrl(allocator, "vless://uuid@example.com?flow=xtls-rprx-vision&sni=a.example.com&insecure=1");
    switch (result) {
        .node => |node| {
            defer node.deinit(allocator);
            try std.testing.expectEqual(@as(u16, 443), node.port);
            try std.testing.expectEqualStrings("xtls-rprx-vision", node.opts.?.flow.?);
            try std.testing.expectEqualStrings("a.example.com", node.opts.?.sni.?);
            try std.testing.expect(node.opts.?.insecure);
        },
        .invalid => return error.UnexpectedParseFailure,
    }

    const ss_missing_port = try ProxyNode.parseUrl(allocator, "ss://YWVzOnBhc3M@example.com");
    switch (ss_missing_port) {
        .node => return error.UnexpectedParseSuccess,
        .invalid => |parse_error| {
            defer parse_error.deinit(allocator);
            try std.testing.expect(std.mem.indexOf(u8, parse_error.message, "explicit port") != null);
        },
    }

    const unknown = try ProxyNode.parseUrl(allocator, "ftp://example.com:21");
    switch (unknown) {
        .node => return error.UnexpectedParseSuccess,
        .invalid => |parse_error| {
            defer parse_error.deinit(allocator);
            try std.testing.expect(std.mem.indexOf(u8, parse_error.message, "unsupported proxy scheme") != null);
        },
    }
}

test "后续校验失败时 parseUrl 释放查询 opts" {
    const allocator = std.testing.allocator;
    // 百分号编码强制 toRaw 解码进 2048 字节缓冲；2100 个 `%61` 解码后超出缓冲。
    var encoded_user: [2100 * 3]u8 = undefined;
    var index: usize = 0;
    while (index < 2100) : (index += 1) {
        encoded_user[index * 3] = '%';
        encoded_user[index * 3 + 1] = '6';
        encoded_user[index * 3 + 2] = '1';
    }
    const url = try std.fmt.allocPrint(
        allocator,
        "vless://{s}@example.com?flow=xtls-rprx-vision&sni=a.example.com",
        .{encoded_user[0..]},
    );
    defer allocator.free(url);

    const result = try ProxyNode.parseUrl(allocator, url);
    switch (result) {
        .node => |node| {
            node.deinit(allocator);
            return error.UnexpectedParseSuccess;
        },
        .invalid => |parse_error| {
            defer parse_error.deinit(allocator);
            try std.testing.expect(std.mem.indexOf(u8, parse_error.message, "username too long") != null);
        },
    }
}

test "parseUrl 替换重复查询键且不泄漏内存" {
    const allocator = std.testing.allocator;
    const result = try ProxyNode.parseUrl(
        allocator,
        "vless://uuid@example.com?sni=a.example.com&sni=b.example.com&path=/one&path=/two&fp=chrome&fingerprint=safari",
    );
    switch (result) {
        .node => |node| {
            defer node.deinit(allocator);
            try std.testing.expectEqualStrings("b.example.com", node.opts.?.sni.?);
            try std.testing.expectEqualStrings("/two", node.opts.?.ws_path.?);
            try std.testing.expectEqualStrings("safari", node.opts.?.fingerprint.?);
        },
        .invalid => return error.UnexpectedParseFailure,
    }
}
