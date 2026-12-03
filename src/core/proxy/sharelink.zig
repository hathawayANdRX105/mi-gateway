//! `sharelink` —— 分享链接方言解析器
//!
//! [`ProxyNode.parseUrl`] 是标准 URL 解析器，但处理不了两种主流方言：
//!
//! | 方言 | 形状 | `parse_url` 为什么处理不了 |
//! |---|---|---|
//! | `VMess` v2rayN | `vmess://BASE64(JSON)` | 负载整个是 base64；`Url::parse` 会把它当 host |
//! | SS legacy | `ss://BASE64(method:pass@host:port)#remark` | **整个字符串**（含 host:port）都在 base64 里 |
//! | SS SIP002 | `ss://BASE64(method:pass)@host:port#remark` | 只有 userinfo 是 base64；host 是明文 |
//! | SS 明文 | `ss://method:pass@host:port` | 已支持；直接委托 |
//!
//! 把这些方言混进 `parse_url` 会让它从 URL 解析器退化成方言分发器，所以单独成
//! 模块：按 scheme 分发到专用解析器，其他 scheme 原样委托 `parse_url`。
//!
//! 这个模块住在词汇层而不是出站引擎，是因为管理面在 CRUD 校验与批量导入时会解析
//! 已存链接；只为解析一个字符串就把引擎（及其 TLS/协议栈）拖进来，正是注入面
//! 要避免的事。
//!
//! `VMess` JSON 字段到 [`ProxyNode`] 的映射（与引擎适配器装配期望的 auth 语义
//! 一致；错了会在装配后认证失败）：
//!
//! - `id` → `auth.user`（UUID）
//! - `scy` → `auth.pass`（`VMess` security）；`auto` / 空保持空串，让适配器用它
//!   自己的默认
//! - `add` → `host`，`port` → port（数字与字符串两种形式都接受）
//! - `net=ws`：`path` → [`NodeOpts.ws_path`]，`host` → `ws_host`
//! - `sni` → `NodeOpts.sni`；`tls=true` 且无 `sni` 时回退到 `add`（TLS 需要 SNI）
//! - `fp` → `NodeOpts.fingerprint`
//! - `aid`（alterId）：`VMess` AEAD 之后已废弃；适配器忽略这个键，所以丢弃
//! - `net=grpc`/`h2`/`httpupgrade`：[`NodeOpts`] 没有这些传输的字段；**报错而不是
//!   静默降级** —— 降级到 tcp 会拨通但用错传输，让诊断成本远高于导入期失败

const std = @import("std");
const Allocator = std.mem.Allocator;
const node_mod = @import("node.zig");

const ProxyNode = node_mod.ProxyNode;
const ProxyScheme = node_mod.ProxyScheme;
const BasicAuth = node_mod.BasicAuth;
const NodeOpts = node_mod.NodeOpts;
const ParseError = node_mod.ParseError;
const ParseOutcome = node_mod.ParseOutcome;

/// v2rayN `vmess://` base64 负载的 JSON 结构。
///
/// 字段名是 v2rayN 的历史缩写。`port` / `aid` 在不同客户端可能是数字或字符串
/// （v2rayN 写数字，一些 Android 客户端写字符串），所以用 [`JsonNumberOrString`]
/// 本地解析。
pub const VmessShareLink = struct {
    /// 协议版本，固定 `"2"`。只记录；不映射。
    v: []const u8 = "",
    /// 备注 / 标签。
    ps: ?[]const u8 = null,
    /// 服务器地址。
    add: []const u8,
    /// 端口，数字或字符串。
    port: JsonNumberOrString,
    /// 用户 UUID。
    id: []const u8,
    /// alterId，`VMess` AEAD 之后废弃；解析后丢弃。
    aid: ?JsonNumberOrString = null,
    /// 加密方式（security）。
    scy: []const u8 = "",
    /// 传输：`tcp` / `ws` / `grpc` / `h2` / `httpupgrade`。
    net: []const u8 = "",
    /// 伪装类型（`type`）；目前不映射。
    type_: []const u8 = "",
    /// WebSocket Host 头。
    host: ?[]const u8 = null,
    /// WebSocket 路径。
    path: ?[]const u8 = null,
    /// 是否启用 TLS。v2rayN 写 `"tls"` / `""` 字符串；一些客户端写布尔。
    tls: ?JsonBoolOrString = null,
    /// TLS SNI。
    sni: ?[]const u8 = null,
    /// uTLS 指纹。
    fp: ?[]const u8 = null,
    /// ALPN 列表；目前不映射（`NodeOpts` 没有对应字段），保留原始 JSON 文本。
    alpn: ?[]const u8 = null,

    pub fn deinit(self: *const VmessShareLink, allocator: Allocator) void {
        allocator.free(self.v);
        freeOptional(allocator, self.ps);
        allocator.free(self.add);
        self.port.deinit(allocator);
        allocator.free(self.id);
        if (self.aid) |aid| aid.deinit(allocator);
        allocator.free(self.scy);
        allocator.free(self.net);
        allocator.free(self.type_);
        freeOptional(allocator, self.host);
        freeOptional(allocator, self.path);
        if (self.tls) |tls| tls.deinit(allocator);
        freeOptional(allocator, self.sni);
        freeOptional(allocator, self.fp);
        freeOptional(allocator, self.alpn);
    }
};

/// v2rayN 的 port / aid 字段：数字或字符串。
pub const JsonNumberOrString = union(enum) {
    number: u64,
    string: []const u8,

    pub fn deinit(self: *const JsonNumberOrString, allocator: Allocator) void {
        switch (self.*) {
            .number => {},
            .string => |text| allocator.free(text),
        }
    }

    fn fromJson(allocator: Allocator, value: std.json.Value) Allocator.Error!?JsonNumberOrString {
        return switch (value) {
            .integer => |number| .{ .number = @intCast(@max(number, 0)) },
            .float => |number| fromFloat(number),
            .string => |text| .{ .string = try allocator.dupe(u8, text) },
            else => null,
        };
    }

    /// JSON 浮点 → u64：拒绝 NaN / ±Inf 与超出 u64 的值。
    ///
    /// `@trunc` 对非有限值或 >= 2^64 的值会 panic（`1e30` 这类恶意 port
    /// 就能触发），所以必须在转换前判定；非法值按「无法解析」返回 null。
    fn fromFloat(number: f64) ?JsonNumberOrString {
        if (!std.math.isFinite(number)) return null;
        if (number < 0.0 or number >= 0x1p64) return null;

        return .{ .number = @trunc(number) };
    }

    /// 解析成端口号（数字与十进制字符串都接受）；0 不是合法端口。
    pub fn toPort(self: JsonNumberOrString) ?u16 {
        const port: u16 = switch (self) {
            .number => |number| std.math.cast(u16, number) orelse return null,
            .string => |text| std.fmt.parseInt(u16, std.mem.trim(u8, text, " \t"), 10) catch return null,
        };

        return if (port == 0) null else port;
    }
};

/// v2rayN 的 `tls` 字段：字符串或布尔。
pub const JsonBoolOrString = union(enum) {
    boolean: bool,
    string: []const u8,

    pub fn deinit(self: *const JsonBoolOrString, allocator: Allocator) void {
        switch (self.*) {
            .boolean => {},
            .string => |text| allocator.free(text),
        }
    }

    fn fromJson(allocator: Allocator, value: std.json.Value) Allocator.Error!?JsonBoolOrString {
        return switch (value) {
            .bool => |flag| .{ .boolean = flag },
            .string => |text| .{ .string = try allocator.dupe(u8, text) },
            else => null,
        };
    }

    /// 真值语义：v2rayN 写 `"tls"` / `""`；一些客户端写 `true` / `false`。
    pub fn truthy(self: JsonBoolOrString) bool {
        return switch (self) {
            .boolean => |flag| flag,
            .string => |text| blk: {
                const trimmed = std.mem.trim(u8, text, " \t");
                break :blk trimmed.len != 0 and !std.ascii.eqlIgnoreCase(trimmed, "none");
            },
        };
    }
};

/// 一批分享链接的解析结果：成功与失败分开收集。
///
/// 为什么不是 `Vec<Result<..>>`：调用方（订阅 / 批量导入）需要分别计数与展示；
/// 分开省掉一次 partition。`failures` 的第一个元素是**掩码后**的原始行 —— 原文
/// 含密码与 UUID，绝不能进日志或前端。
pub const ShareLinkBatch = struct {
    /// 成功解析的节点（`id` = 0、`channel_keys` 空、`priority` = 0；由调用方填充）。
    nodes: []ProxyNode,
    /// 失败行：`(掩码后的原始行, 失败原因)`。
    failures: []Failure,

    pub const Failure = struct {
        masked_line: []const u8,
        reason: []const u8,
    };

    pub fn deinit(self: *const ShareLinkBatch, allocator: Allocator) void {
        for (self.nodes) |*node| node.deinit(allocator);
        allocator.free(self.nodes);
        for (self.failures) |failure| {
            allocator.free(failure.masked_line);
            allocator.free(failure.reason);
        }
        allocator.free(self.failures);
    }
};

/// 解析单个分享链接 → [`ProxyNode`]。
///
/// `vmess://` 用 base64-JSON 方言；`ss://` 支持 legacy / SIP002 / 明文；其他
/// scheme（vless / trojan / hysteria2 / anytls / snell / http / socks5）原样委托
/// [`ProxyNode.parseUrl`]。
///
/// scheme 检测用字符串前缀而不是先 `Url::parse`：vmess 的 base64 负载不是合法
/// URL，先解析会直接失败。
pub fn parseShareLink(allocator: Allocator, link: []const u8) Allocator.Error!ParseOutcome {
    const trimmed = std.mem.trim(u8, link, " \t\r\n");
    const lower = try std.ascii.allocLowerString(allocator, trimmed);
    defer allocator.free(lower);

    if (std.mem.startsWith(u8, lower, "vmess://")) {
        return parseVmessDialect(allocator, trimmed);
    }
    if (std.mem.startsWith(u8, lower, "ss://")) {
        return parseSsDialect(allocator, trimmed);
    }
    return ProxyNode.parseUrl(allocator, trimmed);
}

/// 多行批量解析：每行一个链接；跳过空行与以 `#` 开头的注释行。
///
/// 单行失败只进 `failures`，不影响整批 —— 订阅里有一个坏链接是正常的。
pub fn parseShareLinks(allocator: Allocator, text: []const u8) Allocator.Error!ShareLinkBatch {
    var nodes: std.ArrayListUnmanaged(ProxyNode) = .empty;
    var committed_nodes = false;
    defer if (!committed_nodes) {
        for (nodes.items) |*node| node.deinit(allocator);
        nodes.deinit(allocator);
    };

    var failures: std.ArrayListUnmanaged(ShareLinkBatch.Failure) = .empty;
    var committed_failures = false;
    defer if (!committed_failures) {
        for (failures.items) |failure| {
            allocator.free(failure.masked_line);
            allocator.free(failure.reason);
        }
        failures.deinit(allocator);
    };

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const result = try parseShareLink(allocator, line);
        switch (result) {
            .node => |node| {
                errdefer {
                    var copy = node;
                    copy.deinit(allocator);
                }
                try nodes.append(allocator, node);
            },
            .invalid => |parse_error| {
                var owned_error = parse_error;
                defer owned_error.deinit(allocator);
                const masked = try maskLink(allocator, line);
                errdefer allocator.free(masked);
                const reason = try allocator.dupe(u8, owned_error.message);
                errdefer allocator.free(reason);
                try failures.append(allocator, .{ .masked_line = masked, .reason = reason });
            },
        }
    }

    const node_slice = try nodes.toOwnedSlice(allocator);
    committed_nodes = true;

    const failure_slice = try failures.toOwnedSlice(allocator);
    committed_failures = true;

    return .{ .nodes = node_slice, .failures = failure_slice };
}

/// 为日志与错误展示掩码一条分享链接：只保留 scheme 与主机骨架。
///
/// **vmess 需要特例**：`vmess://BASE64` 负载全是字母数字，`Url::parse` 会把它当
/// 合法 host 并保留 —— 掩码结果会携带整个可解码负载，掩码形同虚设。vmess 的
/// authority 就是负载本身，所以不解析它，直接返回 `vmess://***`。
///
/// 其他 scheme 按 URL 掩码：丢掉 userinfo、path、query（userinfo 与 query 可能
/// 含凭据）；保留 host 与 port 便于定位。必须能处理**非法**原始行（缺 host、过长、
/// 怪字符）—— 兜底只有 `<scheme>://***`，绝不返回原文。
pub fn maskLink(allocator: Allocator, link: []const u8) Allocator.Error![]u8 {
    const trimmed = std.mem.trim(u8, link, " \t\r\n");
    const separator = std.mem.indexOf(u8, trimmed, "://");
    const scheme_raw = if (separator) |index| trimmed[0..index] else "?";
    const scheme_lower = try std.ascii.allocLowerString(allocator, scheme_raw);
    defer allocator.free(scheme_lower);

    if (std.mem.eql(u8, scheme_lower, "vmess")) {
        return allocator.dupe(u8, "vmess://***");
    }

    if (std.mem.eql(u8, scheme_lower, "ss")) {
        // legacy `ss://BASE64(method:pass@host:port)`：整个负载都是 base64，
        // 明文里没有 `@`。URL 解析会把 base64 当 host 保留，等于把凭据原样
        // 泄漏；直接返回 `ss://***`。SIP002 / 明文形式有 `@`，继续走 host:port
        // 掩码。
        const after_scheme = if (separator) |index| trimmed[index + "://".len ..] else "";
        const fragment_end = std.mem.indexOfScalar(u8, after_scheme, '#') orelse after_scheme.len;
        if (std.mem.indexOfScalar(u8, after_scheme[0..fragment_end], '@') == null) {
            return allocator.dupe(u8, "ss://***");
        }
    }

    const uri = std.Uri.parse(trimmed) catch return std.fmt.allocPrint(allocator, "{s}://***", .{scheme_lower});
    const host_component = uri.host orelse return std.fmt.allocPrint(allocator, "{s}://***", .{scheme_lower});
    var host_buffer: [1024]u8 = undefined;
    const host = host_component.toRaw(&host_buffer) catch
        return std.fmt.allocPrint(allocator, "{s}://***", .{scheme_lower});
    if (uri.port) |port| {
        return std.fmt.allocPrint(allocator, "{s}://***@{s}:{d}", .{ scheme_lower, host, port });
    }
    return std.fmt.allocPrint(allocator, "{s}://***@{s}", .{ scheme_lower, host });
}

/// `vmess://BASE64(JSON)` → [`ProxyNode`]（映射约定见模块头）。
fn parseVmessDialect(allocator: Allocator, link: []const u8) Allocator.Error!ParseOutcome {
    const share = switch (try decodeVmessShareLink(allocator, link)) {
        .value => |value| value,
        .failure => |failure| return .{ .invalid = failure },
    };
    var owned = share;
    defer owned.deinit(allocator);

    if (std.mem.trim(u8, owned.add, " \t").len == 0) {
        return invalidParseOutcome(allocator, "vmess payload missing add (server address)", .{});
    }
    if (std.mem.trim(u8, owned.id, " \t").len == 0) {
        return invalidParseOutcome(allocator, "vmess payload missing id (UUID)", .{});
    }
    const port = owned.port.toPort() orelse
        return invalidParseOutcome(allocator, "vmess payload has invalid port", .{});

    // 注意：vmessOpts 在失败时返回带消息的 ParseError；成功则移交 NodeOpts 所有权。
    var opts = switch (try vmessOpts(allocator, &owned)) {
        .value => |value| value,
        .failure => |failure| return .{ .invalid = failure },
    };
    var opts_committed = false;
    defer if (!opts_committed) opts.deinit(allocator);

    // scy=auto / 空时保持空串，让适配器用自己的默认。
    const scy = std.mem.trim(u8, owned.scy, " \t");
    const cipher = if (scy.len == 0 or std.ascii.eqlIgnoreCase(scy, "auto")) "" else scy;

    const host = try allocator.dupe(u8, std.mem.trim(u8, owned.add, " \t"));
    errdefer allocator.free(host);
    const auth = try BasicAuth.init(allocator, std.mem.trim(u8, owned.id, " \t"), cipher);
    errdefer auth.deinit(allocator);

    opts_committed = true;

    return .{ .node = .{
        .id = 0,
        .scheme = .vmess,
        .host = host,
        .port = port,
        .auth = auth,
        .opts = opts,
        .channel_keys = &.{},
        .priority = 0,
    } };
}

/// 解码 `vmess://` base64(JSON) 负载；`#remark` 只剥一次。
fn decodeVmessShareLink(allocator: Allocator, link: []const u8) Allocator.Error!DecodeOutcome {
    if (link.len < "vmess://".len) {
        return .{ .failure = try makeParseError(allocator, "vmess link missing payload", .{}) };
    }
    const payload_with_remark = link["vmess://".len..];
    const payload = if (std.mem.indexOfScalar(u8, payload_with_remark, '#')) |index|
        payload_with_remark[0..index]
    else
        payload_with_remark;

    const json = decodeBase64(allocator, payload) catch |err| {
        return .{ .failure = try makeParseError(allocator, "vmess payload {s}", .{errorText(err)}) };
    };
    defer allocator.free(json);

    const document = std.json.parseFromSlice(std.json.Value, allocator, json, .{}) catch |err| {
        return .{ .failure = try makeParseError(allocator, "vmess payload is not valid JSON: {s}", .{@errorName(err)}) };
    };
    defer document.deinit();

    const object = switch (document.value) {
        .object => |inner| inner,
        else => return .{ .failure = try makeParseError(allocator, "vmess payload is not a JSON object", .{}) },
    };

    var out = VmessShareLink{
        .v = try allocator.dupe(u8, jsonString(object, "v") orelse ""),
        .ps = null,
        .add = try allocator.dupe(u8, jsonString(object, "add") orelse ""),
        .port = .{ .number = 0 },
        .id = try allocator.dupe(u8, jsonString(object, "id") orelse ""),
        .aid = null,
        .scy = try allocator.dupe(u8, jsonString(object, "scy") orelse ""),
        .net = try allocator.dupe(u8, jsonString(object, "net") orelse ""),
        .type_ = try allocator.dupe(u8, jsonString(object, "type") orelse ""),
        .host = null,
        .path = null,
        .tls = null,
        .sni = null,
        .fp = null,
        .alpn = null,
    };
    var committed = false;
    defer if (!committed) out.deinit(allocator);

    out.ps = try dupeOptional(allocator, jsonString(object, "ps"));
    if (object.get("port")) |value| {
        out.port = (try JsonNumberOrString.fromJson(allocator, value)) orelse .{ .number = 0 };
    }
    if (object.get("aid")) |value| out.aid = try JsonNumberOrString.fromJson(allocator, value);
    out.host = try dupeOptional(allocator, jsonString(object, "host"));
    out.path = try dupeOptional(allocator, jsonString(object, "path"));
    if (object.get("tls")) |value| out.tls = try JsonBoolOrString.fromJson(allocator, value);
    out.sni = try dupeOptional(allocator, jsonString(object, "sni"));
    out.fp = try dupeOptional(allocator, jsonString(object, "fp"));
    if (object.get("alpn")) |value| out.alpn = try std.json.Stringify.valueAlloc(allocator, value, .{});

    committed = true;

    return .{ .value = out };
}

const DecodeOutcome = union(enum) {
    value: VmessShareLink,
    failure: ParseError,
};

/// 把 vmess 传输 / TLS / 指纹字段映射进 [`NodeOpts`]。
fn vmessOpts(allocator: Allocator, share: *const VmessShareLink) Allocator.Error!OptsOutcome {
    // v2rayN 约定：空 net 串视为 tcp。
    const net_lower = try std.ascii.allocLowerString(allocator, std.mem.trim(u8, share.net, " \t"));
    defer allocator.free(net_lower);
    const net = if (net_lower.len == 0) "tcp" else net_lower;
    const tls_enabled = if (share.tls) |tls| tls.truthy() else false;

    var opts = NodeOpts{};
    var committed = false;
    defer if (!committed) opts.deinit(allocator);

    if (std.mem.eql(u8, net, "tcp")) {
        // 无传输选项
    } else if (std.mem.eql(u8, net, "ws")) {
        // path 默认 `/`：clash 的 ws-opts 需要 path，但分享链接经常省略。
        const path = if (share.path) |value| std.mem.trim(u8, value, " \t") else "";
        opts.ws_path = try allocator.dupe(u8, if (path.len == 0) "/" else path);
        if (share.host) |value| {
            const host = std.mem.trim(u8, value, " \t");
            if (host.len != 0) opts.ws_host = try allocator.dupe(u8, host);
        }
    } else {
        return .{ .failure = try makeParseError(
            allocator,
            "vmess transport `{s}` is not supported (NodeOpts has no corresponding field; silent degradation would use the wrong transport)",
            .{net},
        ) };
    }

    if (share.sni) |value| {
        const sni = std.mem.trim(u8, value, " \t");
        if (sni.len != 0) opts.sni = try allocator.dupe(u8, sni);
    }
    if (tls_enabled and opts.sni == null) {
        // TLS 需要 SNI；分享链接省略时回退到服务器地址（与主流客户端一致）。
        opts.sni = try allocator.dupe(u8, std.mem.trim(u8, share.add, " \t"));
    }
    if (share.fp) |value| {
        const fingerprint = std.mem.trim(u8, value, " \t");
        if (fingerprint.len != 0) opts.fingerprint = try allocator.dupe(u8, fingerprint);
    }

    committed = true;

    return .{ .value = opts };
}

const OptsOutcome = union(enum) {
    value: NodeOpts,
    failure: ParseError,
};

/// `ss://` 三种形式 → [`ProxyNode`]。
///
/// 检测顺序：先把链接当 SIP002 / 明文。base64 之外的 `@` 分隔 userinfo 与 host，
/// 按最后一个 `@` 切得到 hostpart。只有在没有这样的 `@` 时才把整个字符串当
/// 旧式 base64 解码再解析。反过来做会把 SIP002 的 base64 userinfo 当整串解码，
/// 产出垃圾。
fn parseSsDialect(allocator: Allocator, link: []const u8) Allocator.Error!ParseOutcome {
    if (link.len < "ss://".len) return invalidParseOutcome(allocator, "ss link missing payload", .{});
    const body_with_remark = link["ss://".len..];
    const body = if (std.mem.indexOfScalar(u8, body_with_remark, '#')) |index|
        body_with_remark[0..index]
    else
        body_with_remark;

    if (std.mem.lastIndexOfScalar(u8, body, '@')) |at_index| {
        // SIP002：userinfo 是 base64(method:password)；明文形式直接是 method:password。
        const userinfo = body[0..at_index];
        const hostpart_with_query = body[at_index + 1 ..];

        const decoded_owned: ?[]u8 = decodeBase64(allocator, userinfo) catch null;
        defer if (decoded_owned) |value| allocator.free(value);
        var percent_owned: ?[]u8 = null;
        defer if (percent_owned) |value| allocator.free(value);

        const creds: []const u8 = blk: {
            if (decoded_owned) |decoded| {
                if (std.mem.indexOfScalar(u8, decoded, ':') != null) break :blk decoded;
            }
            // 解码失败或解出来没有 `:`：原本就是明文 userinfo。
            const plain = try node_mod.percentDecode(allocator, userinfo);
            percent_owned = plain;
            break :blk plain;
        };

        const split = switch (try splitCreds(allocator, creds)) {
            .value => |value| value,
            .invalid => |message| return invalidParseOutcome(allocator, "{s}", .{message}),
        };
        defer {
            allocator.free(split.cipher);
            allocator.free(split.password);
        }

        // 查询串（plugin= 等）跟在 host 后面；切 host:port 前剥掉。
        const hostpart = if (std.mem.indexOfScalar(u8, hostpart_with_query, '?')) |index|
            hostpart_with_query[0..index]
        else
            hostpart_with_query;

        const host_port = switch (try splitHostPort(allocator, hostpart)) {
            .value => |value| value,
            .missing_port => return invalidParseOutcome(allocator, "ss missing explicit port", .{}),
            .missing_host => return invalidParseOutcome(allocator, "ss missing server address", .{}),
            .invalid_port => |text| return invalidParseOutcome(allocator, "ss port `{s}` invalid", .{text}),
        };
        defer allocator.free(host_port.host);
        return .{ .node = try ssNode(allocator, split.cipher, split.password, host_port.host, host_port.port) };
    }

    // 旧式：整个字符串是 base64(method:password@host:port)。
    const decoded = decodeBase64(allocator, body) catch |err| {
        return invalidParseOutcome(allocator, "ss payload {s}", .{errorText(err)});
    };
    defer allocator.free(decoded);

    const at_index = std.mem.lastIndexOfScalar(u8, decoded, '@') orelse
        return invalidParseOutcome(allocator, "ss legacy payload missing `@host:port`", .{});
    const creds = decoded[0..at_index];
    const hostpart = decoded[at_index + 1 ..];

    const split = switch (try splitCreds(allocator, creds)) {
        .value => |value| value,
        .invalid => |message| return invalidParseOutcome(allocator, "{s}", .{message}),
    };
    defer {
        allocator.free(split.cipher);
        allocator.free(split.password);
    }
    const host_port = switch (try splitHostPort(allocator, hostpart)) {
        .value => |value| value,
        .missing_port => return invalidParseOutcome(allocator, "ss missing explicit port", .{}),
        .missing_host => return invalidParseOutcome(allocator, "ss missing server address", .{}),
        .invalid_port => |text| return invalidParseOutcome(allocator, "ss port `{s}` invalid", .{text}),
    };
    defer allocator.free(host_port.host);
    return .{ .node = try ssNode(allocator, split.cipher, split.password, host_port.host, host_port.port) };
}

const Credentials = struct {
    cipher: []const u8,
    password: []const u8,
};

const SplitCredsOutcome = union(enum) {
    value: Credentials,
    invalid: []const u8,
};

/// 拆分 `method:password`。密码可能含 `:`，所以只在第一个冒号切。
fn splitCreds(allocator: Allocator, creds: []const u8) Allocator.Error!SplitCredsOutcome {
    const colon = std.mem.indexOfScalar(u8, creds, ':') orelse
        return .{ .invalid = "ss credentials are not in `method:password` form" };
    const cipher = creds[0..colon];
    if (cipher.len == 0) return .{ .invalid = "ss missing cipher method" };
    const owned_cipher = try allocator.dupe(u8, cipher);
    errdefer allocator.free(owned_cipher);

    return .{ .value = .{
        .cipher = owned_cipher,
        .password = try allocator.dupe(u8, creds[colon + 1 ..]),
    } };
}

const HostPort = struct {
    host: []const u8,
    port: u16,
};

const SplitHostPortOutcome = union(enum) {
    value: HostPort,
    missing_port,
    missing_host,
    invalid_port: []const u8,
};

/// 拆分 `host:port`，兼容 IPv6 字面量。ss 没有标准默认端口，缺端口即错误。
fn splitHostPort(allocator: Allocator, hostpart: []const u8) Allocator.Error!SplitHostPortOutcome {
    const colon = std.mem.lastIndexOfScalar(u8, hostpart, ':') orelse return .missing_port;
    var host = hostpart[0..colon];
    const port_text = hostpart[colon + 1 ..];
    if (std.mem.startsWith(u8, host, "[")) host = host[1..];
    if (std.mem.endsWith(u8, host, "]")) host = host[0 .. host.len - 1];
    if (host.len == 0) return .missing_host;

    const port = std.fmt.parseInt(u16, port_text, 10) catch return .{ .invalid_port = port_text };

    return .{ .value = .{ .host = try allocator.dupe(u8, host), .port = port } };
}

/// 组装 ss 节点：`auth.user` = cipher，`auth.pass` = password（引擎适配器按此顺序读）。
fn ssNode(
    allocator: Allocator,
    cipher: []const u8,
    password: []const u8,
    host: []const u8,
    port: u16,
) Allocator.Error!ProxyNode {
    const owned_host = try allocator.dupe(u8, host);
    errdefer allocator.free(owned_host);

    return .{
        .id = 0,
        .scheme = .shadowsocks,
        .host = owned_host,
        .port = port,
        .auth = try BasicAuth.init(allocator, cipher, password),
        .opts = null,
        .channel_keys = &.{},
        .priority = 0,
    };
}

/// base64 解码：容忍缺失 padding，标准与 URL-safe 字母表都试。
///
/// 分享链接经常省略 padding（`=` 在 URL 里必须转义），客户端也各用不同字母表，
/// 所以两种都要试。解码出的字节必须是合法 UTF-8（负载是 JSON 或 ASCII 凭据）。
const Base64Error = error{ InvalidBase64, InvalidUtf8 };

fn decodeBase64(allocator: Allocator, text: []const u8) (Allocator.Error || Base64Error)![]u8 {
    const trimmed = std.mem.trimEnd(u8, std.mem.trim(u8, text, " \t\r\n"), "=");
    const standard = std.base64.standard_no_pad;
    const url_safe = std.base64.url_safe_no_pad;

    const decoded = decodeWith(allocator, standard, trimmed) catch
        try decodeWith(allocator, url_safe, trimmed);

    errdefer allocator.free(decoded);
    if (!std.unicode.utf8ValidateSlice(decoded)) return error.InvalidUtf8;

    return decoded;
}

fn decodeWith(allocator: Allocator, codec: std.base64.Codecs, text: []const u8) (Allocator.Error || error{InvalidBase64})![]u8 {
    const size = codec.Decoder.calcSizeForSlice(text) catch return error.InvalidBase64;
    const buffer = try allocator.alloc(u8, size);
    errdefer allocator.free(buffer);

    codec.Decoder.decode(buffer, text) catch return error.InvalidBase64;

    return buffer;
}

fn errorText(err: anyerror) []const u8 {
    return switch (err) {
        error.InvalidBase64 => "not valid base64",
        error.InvalidUtf8 => "base64-decoded content is not valid UTF-8",
        else => @errorName(err),
    };
}

fn makeParseError(allocator: Allocator, comptime fmt: []const u8, args: anytype) Allocator.Error!ParseError {
    return .{ .message = try std.fmt.allocPrint(allocator, fmt, args) };
}

fn invalidParseOutcome(allocator: Allocator, comptime fmt: []const u8, args: anytype) Allocator.Error!ParseOutcome {
    return .{ .invalid = try makeParseError(allocator, fmt, args) };
}

fn jsonString(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

fn dupeOptional(allocator: Allocator, text: ?[]const u8) Allocator.Error!?[]const u8 {
    if (text) |value| return try allocator.dupe(u8, value);
    return null;
}

fn freeOptional(allocator: Allocator, text: ?[]const u8) void {
    if (text) |value| allocator.free(value);
}

test "vmess 分享链接解码 base64 json" {
    const allocator = std.testing.allocator;
    const json = "{\"v\":\"2\",\"ps\":\"demo\",\"add\":\"server.example.com\",\"port\":\"443\",\"id\":\"uuid-1\",\"scy\":\"auto\",\"net\":\"ws\",\"path\":\"/ws\",\"host\":\"cdn.example.com\",\"tls\":\"tls\",\"sni\":\"sni.example.com\"}";
    const encoder = std.base64.standard_no_pad.Encoder;
    const encoded_len = encoder.calcSize(json.len);
    const encoded = try allocator.alloc(u8, encoded_len);
    defer allocator.free(encoded);
    _ = encoder.encode(encoded, json);
    const link = try std.fmt.allocPrint(allocator, "vmess://{s}#remark", .{encoded});
    defer allocator.free(link);

    const result = try parseShareLink(allocator, link);
    switch (result) {
        .node => |node| {
            defer node.deinit(allocator);
            try std.testing.expectEqual(ProxyScheme.vmess, node.scheme);
            try std.testing.expectEqualStrings("server.example.com", node.host);
            try std.testing.expectEqual(@as(u16, 443), node.port);
            try std.testing.expectEqualStrings("uuid-1", node.auth.?.user);
            try std.testing.expectEqualStrings("", node.auth.?.pass);
            try std.testing.expectEqualStrings("/ws", node.opts.?.ws_path.?);
            try std.testing.expectEqualStrings("cdn.example.com", node.opts.?.ws_host.?);
            try std.testing.expectEqualStrings("sni.example.com", node.opts.?.sni.?);
        },
        .invalid => return error.UnexpectedParseFailure,
    }
}

test "解析 ss 的 sip002 与旧式格式" {
    const allocator = std.testing.allocator;
    // SIP002: base64("aes-128-gcm:pass")
    const result = try parseShareLink(allocator, "ss://YWVzLTEyOC1nY206cGFzcw@example.com:8388#node");
    switch (result) {
        .node => |node| {
            defer node.deinit(allocator);
            try std.testing.expectEqual(ProxyScheme.shadowsocks, node.scheme);
            try std.testing.expectEqualStrings("example.com", node.host);
            try std.testing.expectEqual(@as(u16, 8388), node.port);
            try std.testing.expectEqualStrings("aes-128-gcm", node.auth.?.user);
            try std.testing.expectEqualStrings("pass", node.auth.?.pass);
        },
        .invalid => return error.UnexpectedParseFailure,
    }

    // 旧式：base64("aes-256-gcm:secret@legacy.example.com:443")
    const legacy_json = "aes-256-gcm:secret@legacy.example.com:443";
    const encoder = std.base64.standard_no_pad.Encoder;
    const encoded_len = encoder.calcSize(legacy_json.len);
    const encoded = try allocator.alloc(u8, encoded_len);
    defer allocator.free(encoded);
    _ = encoder.encode(encoded, legacy_json);
    const link = try std.fmt.allocPrint(allocator, "ss://{s}", .{encoded});
    defer allocator.free(link);

    const legacy = try parseShareLink(allocator, link);
    switch (legacy) {
        .node => |node| {
            defer node.deinit(allocator);
            try std.testing.expectEqualStrings("legacy.example.com", node.host);
            try std.testing.expectEqualStrings("aes-256-gcm", node.auth.?.user);
            try std.testing.expectEqualStrings("secret", node.auth.?.pass);
        },
        .invalid => return error.UnexpectedParseFailure,
    }
}

test "链接脱敏隐藏凭据" {
    const allocator = std.testing.allocator;
    const masked = try maskLink(allocator, "vmess://YWJjZGVm");
    defer allocator.free(masked);
    try std.testing.expectEqualStrings("vmess://***", masked);

    const masked_http = try maskLink(allocator, "http://user:pass@proxy.example.com:8080/path?token=1");
    defer allocator.free(masked_http);
    try std.testing.expectEqualStrings("http://***@proxy.example.com:8080", masked_http);

    const masked_bad = try maskLink(allocator, "not a url");
    defer allocator.free(masked_bad);
    try std.testing.expectEqualStrings("?://***", masked_bad);
}

test "链接脱敏隐藏旧式 ss base64 负载" {
    const allocator = std.testing.allocator;

    // legacy：base64("aes-256-gcm:secret@legacy.example.com:443")，负载里没有 `@`。
    const legacy = try maskLink(
        allocator,
        "ss://YWVzLTI1Ni1nY206c2VjcmV0QGxlZ2FjeS5leGFtcGxlLmNvbTo0NDM",
    );
    defer allocator.free(legacy);
    try std.testing.expectEqualStrings("ss://***", legacy);

    // remark 里的 `@` 不能把 legacy 误判成 SIP002。
    const legacy_remark = try maskLink(allocator, "ss://YWJjZGVm#note@host");
    defer allocator.free(legacy_remark);
    try std.testing.expectEqualStrings("ss://***", legacy_remark);

    // SIP002 保留 host:port 骨架。
    const sip002 = try maskLink(allocator, "ss://YWVzLTEyOC1nY206cGFzcw@example.com:8388#node");
    defer allocator.free(sip002);
    try std.testing.expectEqualStrings("ss://***@example.com:8388", sip002);
}

test "json 数字或字符串拒绝非有限及越界浮点数" {
    const allocator = std.testing.allocator;
    const invalid = [_]std.json.Value{
        .{ .float = 1e30 },
        .{ .float = 1e300 },
        .{ .float = 0x1p64 },
        .{ .float = -1.0 },
        .{ .float = std.math.nan(f64) },
        .{ .float = std.math.inf(f64) },
        .{ .float = -std.math.inf(f64) },
    };
    for (invalid) |value| {
        try std.testing.expect((try JsonNumberOrString.fromJson(allocator, value)) == null);
    }

    // 合法浮点（含 JSON 的 443.0）仍接受。
    const parsed = (try JsonNumberOrString.fromJson(allocator, .{ .float = 443.9 })) orelse
        return error.UnexpectedParseFailure;
    defer parsed.deinit(allocator);
    try std.testing.expectEqual(@as(u64, 443), parsed.number);
}

test "toPort 拒绝 0 和非 u16 值" {
    try std.testing.expectEqual(@as(?u16, null), (JsonNumberOrString{ .number = 0 }).toPort());
    try std.testing.expectEqual(@as(?u16, null), (JsonNumberOrString{ .number = 65_536 }).toPort());
    try std.testing.expectEqual(@as(?u16, null), (JsonNumberOrString{ .string = "0" }).toPort());
    try std.testing.expectEqual(@as(?u16, null), (JsonNumberOrString{ .string = "70000" }).toPort());
    try std.testing.expectEqual(@as(?u16, 443), (JsonNumberOrString{ .number = 443 }).toPort());
    try std.testing.expectEqual(@as(?u16, 65_535), (JsonNumberOrString{ .string = " 65535 " }).toPort());
}

test "vmess 端口为 0 或浮点溢出时无效" {
    const allocator = std.testing.allocator;
    const payloads = [_][]const u8{
        "{\"v\":\"2\",\"add\":\"server.example.com\",\"port\":0,\"id\":\"uuid-1\"}",
        "{\"v\":\"2\",\"add\":\"server.example.com\",\"port\":1e30,\"id\":\"uuid-1\"}",
        "{\"v\":\"2\",\"add\":\"server.example.com\",\"port\":\"0\",\"id\":\"uuid-1\"}",
    };
    const encoder = std.base64.standard_no_pad.Encoder;
    for (payloads) |json| {
        const encoded = try allocator.alloc(u8, encoder.calcSize(json.len));
        defer allocator.free(encoded);
        _ = encoder.encode(encoded, json);
        const link = try std.fmt.allocPrint(allocator, "vmess://{s}", .{encoded});
        defer allocator.free(link);

        const result = try parseShareLink(allocator, link);
        switch (result) {
            .node => |node| {
                node.deinit(allocator);
                return error.UnexpectedParseSuccess;
            },
            .invalid => |parse_error| {
                defer parse_error.deinit(allocator);
                try std.testing.expect(std.mem.indexOf(u8, parse_error.message, "invalid port") != null);
            },
        }
    }
}
