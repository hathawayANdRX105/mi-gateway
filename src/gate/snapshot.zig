//! `snapshot` — 数据源：身份 / 额度 / IP 策略 / 计价存储的读取面。
//!
//! 每个闸门的只读快照都来自这里：消费方（目录加载 / reload）构建快照，装配时
//! 交给闸门。
//!
//! 快照容器本身是与管理面共享的词汇，住在注入面 `gateway_core.gate`；本模块重导出
//! 它们，使历史上的 `gateway_gate::snapshot::…` 路径继续可解析，并保留闸门本地
//! 的视图助手：IP 白名单，以及闸门读取的契约记录投影。
//!
//! `TokenEntry` 组合契约的 [`records.TokenRecord`] 并附加闸门私有的
//! `allowed_models` —— 契约记录刻意不携带它。

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const gateway_core = @import("gateway_core");
const records = gateway_core.records;
pub const GroupEntry = gateway_core.gate.GroupEntry;
pub const GroupSnapshot = gateway_core.gate.GroupSnapshot;
pub const PriceRow = gateway_core.gate.PriceRow;
pub const PricingSnapshot = gateway_core.gate.PricingSnapshot;
pub const QuotaSnapshot = gateway_core.gate.QuotaSnapshot;
pub const GroupSnapshotHandle = gateway_core.gate.GroupSnapshotHandle;
pub const GrantSnapshotHandle = gateway_core.gate.GrantSnapshotHandle;
pub const PricingSnapshotHandle = gateway_core.gate.PricingSnapshotHandle;
pub const QuotaSnapshotHandle = gateway_core.gate.QuotaSnapshotHandle;
pub const TokenSnapshotHandle = gateway_core.gate.TokenSnapshotHandle;
pub const UserSnapshotHandle = gateway_core.gate.UserSnapshotHandle;
pub const TokenEntry = gateway_core.gate.TokenEntry;
pub const TokenSnapshot = gateway_core.gate.TokenSnapshot;
pub const UserSnapshot = gateway_core.gate.UserSnapshot;
pub const estimateMaxOutputCost = gateway_core.gate.estimateMaxOutputCost;

/// `Arc<ArcSwap<T>>` 的构造函数（Rust 侧是 `Arc::new(ArcSwap::from_pointee(x))`）。
///
/// `gateway_core.gate` 只导出句柄别名（`SharedTokenSnapshot` 等是指针类型），
/// 构造新句柄需要泛型本身，因此在这里补一个重导出。
pub const SharedSnapshot = gateway_core.gate.SharedSnapshot;

// ============================================================================
// IpPolicy — CIDR 白名单（IPv4 / IPv6 前缀）
// ============================================================================

const IpPolicyJsonView = struct { cidrs: []const []const u8 };

/// IP 白名单（CIDR 前缀集合）。空集合 = 全部放行。
///
/// 内部保存原始 CIDR 文本并在查询时解析（与 Rust 侧一致：列表短，解析成本可忽略）。
pub const IpPolicy = struct {
    /// 拥有 `cidrs` 的分配器；`allowsEveryone()` 不拥有任何东西，故为 null。
    allocator: ?Allocator = null,
    entries: []const []const u8 = &.{},

    /// 空策略：全部放行。
    pub fn allowsEveryone() IpPolicy {
        return .{};
    }

    /// 复制 `cidrs` 构造策略（Rust `from_cidrs` 的对应物）。
    pub fn fromCidrs(allocator: Allocator, prefixes: []const []const u8) Allocator.Error!IpPolicy {
        return .{ .allocator = allocator, .entries = try records.dupeList(allocator, prefixes) };
    }

    pub fn deinit(self: *const IpPolicy) void {
        if (self.allocator) |allocator| records.freeList(allocator, self.entries);
    }

    pub fn cidrs(self: *const IpPolicy) []const []const u8 {
        return self.entries;
    }

    /// 从 JSON 对象读取（Rust `#[derive(Deserialize)]` 的对应物，形状
    /// `{"cidrs": ["10.0.0.0/24", ...]}`）。
    pub fn fromJsonValue(allocator: Allocator, value: std.json.Value) Allocator.Error!records.ParseOutcome(IpPolicy) {
        const object = switch (value) {
            .object => |inner| inner,
            else => return records.failOutcome(IpPolicy, allocator, "ip policy: expected a JSON object", .{}),
        };
        const items = records.jsonGetArray(object, "cidrs") orelse
            return records.failOutcome(IpPolicy, allocator, "field `cidrs`: expected an array", .{});
        const prefixes = try allocator.alloc([]const u8, items.items.len);
        var filled: usize = 0;
        errdefer {
            for (prefixes[0..filled]) |prefix| allocator.free(prefix);
            allocator.free(prefixes);
        }

        for (items.items, 0..) |item, index| {
            const text = switch (item) {
                .string => |inner| inner,
                else => return records.failOutcome(IpPolicy, allocator, "field `cidrs`: expected strings", .{}),
            };
            prefixes[index] = try allocator.dupe(u8, text);
            filled += 1;
        }

        return .{ .value = .{ .allocator = allocator, .entries = prefixes } };
    }

    /// 序列化为 `{"cidrs": [...]}`（Rust `#[derive(Serialize)]` 的对应物）。
    pub fn toJson(self: *const IpPolicy, allocator: Allocator) Allocator.Error![]u8 {
        return std.json.Stringify.valueAlloc(allocator, IpPolicyJsonView{ .cidrs = self.entries }, .{});
    }

    /// 文本 IP 是否落在任一前缀内；空集合放行一切。
    ///
    /// Rust 侧入参是已解析的 `IpAddr`；Zig 侧请求元数据里是文本地址，因此在这里
    /// 解析。文本非法 → 拒绝（白名单语义下“无法确认”不放行）。
    pub fn allows(self: *const IpPolicy, ip_text: []const u8) bool {
        if (self.entries.len == 0) return true;
        const ip = std.Io.net.IpAddress.parse(ip_text, 0) catch return false;
        for (self.entries) |cidr| {
            const range = parseCidr(cidr) catch continue;
            if (range.contains(ip)) return true;
        }
        return false;
    }
};

/// CIDR 前缀：IPv4 / IPv6 通用的按位前缀匹配。
const CidrRange = struct {
    bytes: [16]u8,
    /// 0..=128
    prefix_len: u8,
    is_v4: bool,

    fn contains(self: CidrRange, ip: std.Io.net.IpAddress) bool {
        return switch (ip) {
            .ip4 => |v4| blk: {
                var bytes: [16]u8 = @splat(0);
                @memcpy(bytes[0..4], &v4.bytes);
                break :blk self.containsBytes(&bytes, true);
            },
            .ip6 => |v6| self.containsBytes(&v6.bytes, false),
        };
    }

    fn containsBytes(self: CidrRange, other: *const [16]u8, other_is_v4: bool) bool {
        if (self.is_v4 != other_is_v4) return false;
        const full_bytes = @as(usize, self.prefix_len / 8);
        const rem_bits = self.prefix_len % 8;
        if (full_bytes > 0 and !std.mem.eql(u8, self.bytes[0..full_bytes], other[0..full_bytes])) {
            return false;
        }
        if (rem_bits == 0) return true;
        const mask: u8 = ~((@as(u8, 1) << @intCast(8 - rem_bits)) - 1);
        return (self.bytes[full_bytes] & mask) == (other[full_bytes] & mask);
    }
};

fn parseCidr(text: []const u8) !CidrRange {
    var address_text = text;
    var prefix_text: ?[]const u8 = null;
    if (std.mem.findScalar(u8, text, '/')) |slash| {
        address_text = text[0..slash];
        prefix_text = text[slash + 1 ..];
    }

    const ip = try std.Io.net.IpAddress.parse(address_text, 0);

    var bytes: [16]u8 = @splat(0);
    const is_v4 = switch (ip) {
        .ip4 => |v4| blk: {
            @memcpy(bytes[0..4], &v4.bytes);
            break :blk true;
        },
        .ip6 => |v6| blk: {
            bytes = v6.bytes;
            break :blk false;
        },
    };

    const max_prefix: u8 = if (is_v4) 32 else 128;
    const prefix_len: u8 = if (prefix_text) |p|
        try std.fmt.parseInt(u8, p, 10)
    else
        max_prefix;

    if (prefix_len > max_prefix) return error.InvalidPrefix;

    return .{ .bytes = bytes, .prefix_len = prefix_len, .is_v4 = is_v4 };
}

// ============================================================================
// ArcSwap 句柄别名（闸门本地）
// ============================================================================

pub const IpPolicyHandle = *SharedSnapshot(IpPolicy);

// ============================================================================
// 视图扩展 —— 契约记录 → 闸门视图
// ============================================================================
//
// Rust 用 `impl UserView for UserRecord` 给记录加方法；Zig 不能在外部类型上挂
// 方法，因此同名 trait 变成一组自由函数，调用点写作 `UserView.isEnabled(&rec)`。

/// `UserRecord` → 闸门视图字段。
pub const UserView = struct {
    /// 用户是否启用（`status == 1`）。
    pub fn isEnabled(record: *const records.UserRecord) bool {
        return record.status == 1;
    }

    /// `auth_version` 单调性 —— 用于“改密 / 二次验证后旧 token 立即失效”。
    /// 这里与 Rust 一致，用 `meta.schema_version` 作粗粒度代理；真实
    /// `auth_version` 由同步层维护。
    pub fn authVersion(record: *const records.UserRecord) u64 {
        return record.meta.schema_version;
    }

    /// 用户分组字符串。
    pub fn group(record: *const records.UserRecord) []const u8 {
        return record.group;
    }
};

/// `TokenRecord` → 闸门视图字段。
pub const TokenView = struct {
    pub fn isEnabled(record: *const records.TokenRecord) bool {
        return record.status == 1;
    }

    pub fn authVersion(record: *const records.TokenRecord) u64 {
        return record.meta.schema_version;
    }

    pub fn group(record: *const records.TokenRecord) ?[]const u8 {
        return record.group;
    }

    /// unix 时间戳；null = 永不过期。
    pub fn expiresAtUnix(record: *const records.TokenRecord) ?i64 {
        return if (record.expires_at) |expires| expires.toUnixSeconds() else null;
    }

    pub fn userKey(record: *const records.TokenRecord) []const u8 {
        return record.user_key;
    }

    /// token 自身的剩余额度（`unlimited_quota` 时为 `i64` 上限）。
    pub fn quotaRemaining(record: *const records.TokenRecord) i64 {
        if (record.unlimited_quota) return std.math.maxInt(i64);
        return record.quota - record.used_quota;
    }
};

// ============================================================================
// 时间
// ============================================================================

/// 当前 unix 时间戳（秒）。
pub fn unixSeconds() i64 {
    return @intCast(@divFloor(realtimeNanos(), std.time.ns_per_s));
}

/// 单调时钟纳秒（Rust `Instant` 的对应物，用于灰名单窗口）。
pub fn monotonicNanos() i128 {
    return clockNanos(.MONOTONIC);
}

/// 实时时钟纳秒（Rust `SystemTime` 的对应物）。
pub fn realtimeNanos() i128 {
    return clockNanos(.REALTIME);
}

/// Zig 0.17 把阻塞/时钟原语移进 `std.Io`（需要 `Io` 参数）；闸门端口不带 `Io`，
/// 因此与 `pipeline/ctx.zig` 的 `nowMs` 一致，直接走 `std.os.linux.clock_gettime`。
/// 非 Linux 目标退化为 0（本移植只服务 Linux 数据面）。
fn clockNanos(clock_id: std.os.linux.CLOCK) i128 {
    if (comptime builtin.os.tag != .linux) return 0;
    var timestamp: std.os.linux.timespec = undefined;
    if (std.os.linux.clock_gettime(clock_id, &timestamp) != 0) return 0;
    return @as(i128, timestamp.sec) * std.time.ns_per_s + @as(i128, timestamp.nsec);
}

const __colocated_test_namespace = @This();

// ---- 同文件测试，来源于 gate/tests/gate.zig ----
const test_gate_tests_gate = struct {
    // `gateway_gate` 集成测试 —— 七个闸门 + 链顺序。
    //
    // （`tests/gate.rs` 的逐项平移。）

    const std_ct = @import("std");

    const gateway_core_ct = @import("gateway_core");

    const gateway_metering = @import("gateway_metering");

    const gateway_pipeline = @import("gateway_pipeline");

    const records_ct = gateway_core_ct.records;

    const gate = @import("root.zig");

    // ---------------------------------------------------------------------------
    // 辅助函数
    // ---------------------------------------------------------------------------

    fn meta(gpa: Allocator, key: []const u8) !records_ct.SyncMeta {
        return .{
            .key = try gpa.dupe(u8, key),
            .schema_version = 1,
            .logical_version = 1,
            .origin = try gpa.dupe(u8, "test"),
            .updated_at = records_ct.DateTime.fromUnixSeconds(0),
        };
    }

    fn userRecord(gpa: Allocator, key: []const u8, group: []const u8, enabled: bool) !records_ct.UserRecord {
        return .{
            .meta = try meta(gpa, key),
            .username = try std_ct.fmt.allocPrint(gpa, "u-{s}", .{key}),
            .display_name = try std_ct.fmt.allocPrint(gpa, "User {s}", .{key}),
            .email = try std_ct.fmt.allocPrint(gpa, "{s}@test.io", .{key}),
            .quota = 100_000_000,
            .used_quota = 0,
            .request_count = 0,
            .group = try gpa.dupe(u8, group),
            .status = if (enabled) 1 else 2,
            .role = 1,
            .created_at = records_ct.DateTime.fromUnixSeconds(0),
        };
    }

    fn tokenRecord(gpa: Allocator, key: []const u8, user_key: []const u8, group: ?[]const u8) !records_ct.TokenRecord {
        return .{
            .meta = try meta(gpa, key),
            .user_key = try gpa.dupe(u8, user_key),
            .name = try std_ct.fmt.allocPrint(gpa, "tok-{s}", .{key}),
            .key_hash = try gpa.dupe(u8, "abcd"),
            .key_preview = try gpa.dupe(u8, "sk-ab****cd"),
            .group = if (group) |value| try gpa.dupe(u8, value) else null,
            .quota = 10_000_000,
            .unlimited_quota = false,
            .used_quota = 0,
            .expires_at = null,
            .status = 1,
        };
    }

    // 由 arena 拥有请求元数据（headers / body / 地址）。
    fn makeMeta(arena: Allocator, headers: []const gateway_pipeline.Header, body: []const u8) !gateway_pipeline.RequestMeta {
        const request = try gateway_pipeline.RequestCtx.fromParts(
            arena,
            "POST",
            "/v1/chat/completions",
            headers,
            body,
            "10.0.0.5",
        );
        return request.request;
    }

    fn makeCtx(gpa: Allocator, request_meta: gateway_pipeline.RequestMeta) gate.GateCtx {
        return gate.GateCtx.init(gpa, request_meta);
    }

    fn bearerHeader(arena: Allocator, key: []const u8) ![]const gateway_pipeline.Header {
        const headers = try arena.alloc(gateway_pipeline.Header, 1);
        headers[0] = .{
            .name = "authorization",
            .value = try std_ct.fmt.allocPrint(arena, "Bearer {s}", .{key}),
        };
        return headers;
    }

    fn singleHeader(arena: Allocator, name: []const u8, value: []const u8) ![]const gateway_pipeline.Header {
        const headers = try arena.alloc(gateway_pipeline.Header, 1);
        headers[0] = .{ .name = name, .value = value };
        return headers;
    }

    // 复刻 auth 闸门的 token 视图构造（测试需要独立于闸门内部助手）。
    fn tokenInfoFromEntry(gpa: Allocator, entry: gate.TokenEntry, hash: [32]u8) !gate.TokenInfo {
        const record = &entry.record;
        var token = gate.TokenInfo{
            .id = try gpa.dupe(u8, record.meta.key),
            .user_key = try gpa.dupe(u8, record.user_key),
            .user_id = 0,
            .id_hash = hash,
            .group = try gpa.dupe(u8, gate.snapshot.TokenView.group(record) orelse ""),
            .enabled = gate.snapshot.TokenView.isEnabled(record),
            .expires_at = gate.snapshot.TokenView.expiresAtUnix(record),
            .allowed_models = null,
            .auth_version = gate.snapshot.TokenView.authVersion(record),
        };
        errdefer token.deinit(gpa);
        if (entry.allowed_models) |allowed| token.allowed_models = try records_ct.dupeList(gpa, allowed);
        return token;
    }

    fn ctxWithToken(
        gpa: Allocator,
        arena: Allocator,
        raw: []const u8,
        user_key: []const u8,
        snapshot: *gate.TokenSnapshot,
    ) !gate.GateCtx {
        const hash = gate.sha256(raw);
        const entry = snapshot.lookup(&hash) orelse return error.TokenMissing;
        var ctx = makeCtx(gpa, try makeMeta(arena, try bearerHeader(arena, raw), "{}"));
        ctx.raw_key = try gpa.dupe(u8, raw);
        ctx.user_key = try gpa.dupe(u8, user_key);
        ctx.token = try tokenInfoFromEntry(gpa, entry, hash);
        return ctx;
    }

    fn expectStageError(result: gateway_pipeline.StageRunOutcome, comptime expected_tag: std_ct.meta.Tag(gateway_pipeline.StageError)) !void {
        switch (result) {
            .failure => |stage_error| try std_ct.testing.expectEqual(expected_tag, std_ct.meta.activeTag(stage_error)),
            .outcome => return error.ExpectedStageError,
        }
    }

    fn freeResponse(gpa: Allocator, response: *gateway_pipeline.Response) void {
        gpa.free(response.body.bytes);
        gpa.free(response.headers);
    }

    // ---------------------------------------------------------------------------
    // 7. concurrency —— RAII 槽：ctx 析构时归还 / 满槽 RateLimited / 未注册放行
    // ---------------------------------------------------------------------------

    // 构造带 `SelectedRoute` 的 `RequestCtx`（concurrency 是派发后闸门；handle 需要
    // ctx.route 才知道取哪个通道的槽）。
    fn ctxWithChannel(gpa: Allocator, channel_key: []const u8) !gateway_pipeline.RequestCtx {
        var ctx = try gateway_pipeline.RequestCtx.fromParts(
            gpa,
            "POST",
            "/v1/chat/completions",
            &.{},
            "{}",
            "10.0.0.5",
        );
        ctx.route = .{
            .unit = .{
                .meta = try meta(gpa, channel_key),
                .group = try gpa.dupe(u8, "default"),
                .public_model = try gpa.dupe(u8, "gpt-4o"),
                .channel_key = try gpa.dupe(u8, channel_key),
                .key_index = 0,
                .upstream_model = try gpa.dupe(u8, "gpt-4o"),
                .weight = 1,
                .status = 1,
            },
            .secret = try gpa.dupe(u8, "sk-upstream"),
            .base_url = try gpa.dupe(u8, "http://127.0.0.1:9999"),
            .upstream_model = try gpa.dupe(u8, "gpt-4o"),
            .provider_type = try gpa.dupe(u8, "openai"),
            .settings = .{},
        };
        return ctx;
    }

    test "定价查询回退到 default 组" {
        const gpa = std_ct.testing.allocator;
        var pricing = gate.PricingSnapshot.init(gpa);
        defer pricing.deinit();
        try pricing.upsert(
            try gpa.dupe(u8, "gpt-4o"),
            try gpa.dupe(u8, "default"),
            .{ .input_per_m = 1.0, .output_per_m = 1.0, .cache_per_m = 1.0 },
        );
        try std_ct.testing.expect(pricing.lookup("gpt-4o", "vip") != null);
        try std_ct.testing.expect(pricing.lookup("unknown-model", "default") == null);
    }

    // ---------------------------------------------------------------------------
    // 9. IpPolicy —— IPv4 / IPv6 CIDR（IP 策略）
    // ---------------------------------------------------------------------------

    test "IpPolicy 支持 IPv4 与 IPv6 CIDR" {
        const gpa = std_ct.testing.allocator;
        const policy = try gate.IpPolicy.fromCidrs(gpa, &.{ "10.0.0.0/24", "2001:db8::/32" });
        defer policy.deinit();

        try std_ct.testing.expect(policy.allows("10.0.0.5"));
        try std_ct.testing.expect(!policy.allows("10.0.1.5"));
        try std_ct.testing.expect(policy.allows("2001:db8::1"));
        try std_ct.testing.expect(!policy.allows("2001:dead::1"));

        const any = gate.IpPolicy.allowsEveryone();
        try std_ct.testing.expect(any.allows("10.0.0.5"));
        try std_ct.testing.expect(any.allows("2001:dead::1"));
    }
};
test {
    std.testing.refAllDecls(test_gate_tests_gate);
}

// ---- 同文件测试，来源于 gate/tests/group_model.zig ----
const test_gate_tests_group_model = struct {
    // `gateway_gate` 组级模型闸门集成测试 —— `GroupSnapshot` 查询 + `GroupModelGate`
    // 判定。
    //
    // 覆盖：组白名单命中 / 通配命中、未命中拒绝、未配置时 fail-open、禁用组整组拒绝、
    // 缺模型、快照查询回退，以及新 Rejection 变体的 HTTP 映射（403 + 错误码）。
    //
    // （`tests/group_model.rs` 的逐项平移。）

    const std_ct = @import("std");

    const gateway_core_ct = @import("gateway_core");

    const gateway_pipeline = @import("gateway_pipeline");

    const records_ct = gateway_core_ct.records;

    const gate = @import("root.zig");

    // ---------------------------------------------------------------------------
    // 辅助函数
    // ---------------------------------------------------------------------------

    /// 测试快照："vip" 只允许 `gpt-4*`（倍率 2.5）；"public" 白名单为空（不限模型）。
    fn groupSnapshot(gpa: Allocator) !GroupSnapshotHandle {
        var groups = GroupSnapshot.init(gpa);
        errdefer groups.deinit();
        try groups.upsert(try gpa.dupe(u8, "vip"), .{
            .allowed_models = try records_ct.dupeList(gpa, &.{"gpt-4*"}),
            .multiplier = 2.5,
            .enabled = true,
        });
        try groups.upsert(try gpa.dupe(u8, "public"), .{
            .allowed_models = try records_ct.dupeList(gpa, &.{}),
            .multiplier = 1.0,
            .enabled = true,
        });
        return try gate.snapshot.SharedSnapshot(GroupSnapshot).init(gpa, groups);
    }

    /// 最小 `GateCtx`：只有 group / `requested_model` 输入字段有意义。
    ///
    /// `arena` 拥有请求元数据；`gpa` 拥有闸门上下文里的字符串（`deinit` 释放）。
    fn makeCtx(arena: Allocator, gpa: Allocator, group: ?[]const u8, requested_model: ?[]const u8) !gate.GateCtx {
        const request = try gateway_pipeline.RequestCtx.fromParts(
            arena,
            "POST",
            "/v1/chat/completions",
            &.{},
            "{}",
            "10.0.0.5",
        );
        var ctx = gate.GateCtx.init(gpa, request.request);
        if (group) |value| ctx.group = try gpa.dupe(u8, value);
        if (requested_model) |value| ctx.requested_model = try gpa.dupe(u8, value);
        return ctx;
    }

    // ---------------------------------------------------------------------------
    // Rejection → HTTP 映射
    // ---------------------------------------------------------------------------

    fn expectRejectionResponse(rejection: gate.Rejection, expected_code: []const u8, needle: []const u8) !void {
        const gpa = std_ct.testing.allocator;
        const response = try gate.rejectionToResponse(gpa, rejection);
        defer {
            gpa.free(response.body.bytes);
            gpa.free(response.headers);
        }
        try std_ct.testing.expectEqual(@as(u16, 403), response.status);

        var parsed = try std_ct.json.parseFromSlice(std_ct.json.Value, gpa, response.body.bytes, .{});
        defer parsed.deinit();
        const error_object = parsed.value.object.get("error").?.object;
        try std_ct.testing.expectEqualStrings(expected_code, error_object.get("code").?.string);
        // 消息应携带 model / group 上下文，供客户端排障。
        const message = error_object.get("message").?.string;
        try std_ct.testing.expect(std_ct.mem.find(u8, message, needle) != null);
    }

    // ---------------------------------------------------------------------------
    // GroupSnapshot 查询
    // ---------------------------------------------------------------------------

    test "GroupSnapshot 查询、覆盖、回退与禁用状态" {
        const gpa = std_ct.testing.allocator;
        var groups = GroupSnapshot.init(gpa);
        defer groups.deinit();
        try groups.upsert(try gpa.dupe(u8, "vip"), .{
            .allowed_models = try records_ct.dupeList(gpa, &.{"gpt-4*"}),
            .multiplier = 2.5,
            .enabled = true,
        });

        // 命中：白名单原样返回（零拷贝借用）
        const allowed = groups.allowedModels("vip").?;
        try std_ct.testing.expectEqual(@as(usize, 1), allowed.len);
        try std_ct.testing.expectEqualStrings("gpt-4*", allowed[0]);
        try std_ct.testing.expectEqual(@as(f64, 2.5), groups.multiplier("vip"));
        // 缺失回退：null / 1.0（中性倍率）
        try std_ct.testing.expect(groups.allowedModels("missing") == null);
        try std_ct.testing.expectEqual(@as(f64, 1.0), groups.multiplier("missing"));
        // is_disabled：启用组 false，未知组 false（fail-open 语义不变）
        try std_ct.testing.expect(!groups.isDisabled("vip"));
        try std_ct.testing.expect(!groups.isDisabled("missing"));

        // upsert 覆盖同名组
        try groups.upsert(try gpa.dupe(u8, "vip"), .{});
        try std_ct.testing.expectEqual(@as(usize, 0), groups.allowedModels("vip").?.len);
        try std_ct.testing.expectEqual(@as(f64, 1.0), groups.multiplier("vip"));
        // 确认默认值本身（enabled=true：默认组种子 / 未显式禁用的组走启用路径）
        const initial = GroupEntry.initial;
        try std_ct.testing.expectEqual(@as(usize, 0), initial.allowed_models.len);
        try std_ct.testing.expectEqual(@as(f64, 1.0), initial.multiplier);
        try std_ct.testing.expect(initial.enabled);
        try std_ct.testing.expect(!groups.isDisabled("vip"));

        // 显式禁用组：is_disabled 命中；白名单 / 倍率查询不受影响
        try groups.upsert(try gpa.dupe(u8, "vip"), .{
            .allowed_models = try records_ct.dupeList(gpa, &.{"gpt-4*"}),
            .multiplier = 2.5,
            .enabled = false,
        });
        try std_ct.testing.expect(groups.isDisabled("vip"));
        try std_ct.testing.expectEqual(@as(f64, 2.5), groups.multiplier("vip"));
    }
};
test {
    std.testing.refAllDecls(test_gate_tests_group_model);
}
