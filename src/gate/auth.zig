//! `auth` — 闸门 1：token 抽取 + 哈希查询 + `auth_version` 检查。

const std = @import("std");
const Allocator = std.mem.Allocator;

const gateway_pipeline = @import("gateway_pipeline");
const gateway_core = @import("gateway_core");
const records = gateway_core.records;

const chain = @import("chain.zig");
const GateCtx = chain.GateCtx;
const TokenInfo = chain.TokenInfo;
const Rejection = @import("error.zig").Rejection;
const snapshot = @import("snapshot.zig");

pub const AuthGate = struct {
    tokens: snapshot.TokenSnapshotHandle,

    pub fn init(tokens: snapshot.TokenSnapshotHandle) AuthGate {
        return .{ .tokens = tokens };
    }

    pub fn name(self: *AuthGate) []const u8 {
        _ = self;
        return "auth";
    }

    pub fn check(self: *AuthGate, gate_ctx: *GateCtx) anyerror!?Rejection {
        // 1. 抽取 key
        const raw = extractKey(&gate_ctx.request_meta) orelse return .invalid_api_key;

        // 2. sha256 查询（先哈希再交出明文 key，省一次拷贝）
        const hash = sha256(raw);
        const allocator = gate_ctx.allocator;

        const owned_raw = try allocator.dupe(u8, raw);
        if (gate_ctx.raw_key) |previous| allocator.free(previous);
        gate_ctx.raw_key = owned_raw;

        // 租约覆盖条目读取与后续字符串复制：条目借用快照存储，release 之后可能被回收。
        const tokens_lease = self.tokens.acquire();
        defer tokens_lease.release();
        const entry = tokens_lease.value.lookup(&hash) orelse return .invalid_api_key;

        // 3. 写 user_key（state 闸门使用）+ token 信息
        const token = try tokenInfoFromEntry(allocator, entry, hash);
        errdefer token.deinit(allocator);

        const owned_user_key = try allocator.dupe(u8, entry.record.user_key);

        // token 与 user_key 均分配完成后，再替换上下文中的旧值。
        if (gate_ctx.user_key) |previous| allocator.free(previous);
        gate_ctx.user_key = owned_user_key;

        if (gate_ctx.token) |*previous| previous.deinit(allocator);
        gate_ctx.token = token;

        return null;
    }
};

/// 由快照条目构造闸门 token 视图（复制所有字符串；Rust `TokenInfo { … }` 的对应物）。
fn tokenInfoFromEntry(
    allocator: Allocator,
    entry: snapshot.TokenEntry,
    hash: [32]u8,
) Allocator.Error!TokenInfo {
    const record = &entry.record;
    var token = TokenInfo{
        .id = try allocator.dupe(u8, record.meta.key),
        .user_key = "",
        .user_id = 0, // 占位：闸门链从不解析真实用户 id
        .id_hash = hash,
        .group = "",
        .enabled = snapshot.TokenView.isEnabled(record),
        .expires_at = snapshot.TokenView.expiresAtUnix(record),
        .allowed_models = null,
        .auth_version = snapshot.TokenView.authVersion(record),
    };
    errdefer token.deinit(allocator);
    token.user_key = try allocator.dupe(u8, record.user_key);
    token.group = try allocator.dupe(u8, snapshot.TokenView.group(record) orelse "");
    if (entry.allowed_models) |allowed| {
        token.allowed_models = try records.dupeList(allocator, allowed);
    }
    return token;
}

/// 从三个标准头抽取 key：`Authorization: Bearer`、`x-api-key`、`x-goog-api-key`。
///
/// 返回借用切片；无可用头 → null（调用方映射为 `invalid_api_key`）。
pub fn extractKey(meta: *const gateway_pipeline.RequestMeta) ?[]const u8 {
    if (headerValue(meta, "authorization")) |value| {
        if (std.mem.startsWith(u8, value, "Bearer ")) return value["Bearer ".len..];
    }
    return headerValue(meta, "x-api-key") orelse headerValue(meta, "x-goog-api-key");
}

fn headerValue(meta: *const gateway_pipeline.RequestMeta, name: []const u8) ?[]const u8 {
    for (meta.headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
    }
    return null;
}

/// SHA-256 → 32 字节。单轮 `Sha256`，无堆分配。
pub fn sha256(input: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(input, &out, .{});
    return out;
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

    const gateway_pipeline_ct = @import("gateway_pipeline");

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
    fn makeMeta(arena: Allocator, headers: []const gateway_pipeline_ct.Header, body: []const u8) !gateway_pipeline_ct.RequestMeta {
        const request = try gateway_pipeline_ct.RequestCtx.fromParts(
            arena,
            "POST",
            "/v1/chat/completions",
            headers,
            body,
            "10.0.0.5",
        );
        return request.request;
    }

    fn makeCtx(gpa: Allocator, request_meta: gateway_pipeline_ct.RequestMeta) gate.GateCtx {
        return gate.GateCtx.init(gpa, request_meta);
    }

    fn bearerHeader(arena: Allocator, key: []const u8) ![]const gateway_pipeline_ct.Header {
        const headers = try arena.alloc(gateway_pipeline_ct.Header, 1);
        headers[0] = .{
            .name = "authorization",
            .value = try std_ct.fmt.allocPrint(arena, "Bearer {s}", .{key}),
        };
        return headers;
    }

    fn singleHeader(arena: Allocator, name: []const u8, value: []const u8) ![]const gateway_pipeline_ct.Header {
        const headers = try arena.alloc(gateway_pipeline_ct.Header, 1);
        headers[0] = .{ .name = name, .value = value };
        return headers;
    }

    // 复刻 auth 闸门的 token 视图构造（测试需要独立于闸门内部助手）。
    fn tokenInfoFromEntryForTest(gpa: Allocator, entry: gate.TokenEntry, hash: [32]u8) !gate.TokenInfo {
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
        snapshot_ct: *gate.TokenSnapshot,
    ) !gate.GateCtx {
        const hash = gate.sha256(raw);
        const entry = snapshot_ct.lookup(&hash) orelse return error.TokenMissing;
        var ctx = makeCtx(gpa, try makeMeta(arena, try bearerHeader(arena, raw), "{}"));
        ctx.raw_key = try gpa.dupe(u8, raw);
        ctx.user_key = try gpa.dupe(u8, user_key);
        ctx.token = try tokenInfoFromEntryForTest(gpa, entry, hash);
        return ctx;
    }

    fn expectStageError(result: gateway_pipeline_ct.StageRunOutcome, comptime expected_tag: std_ct.meta.Tag(gateway_pipeline_ct.StageError)) !void {
        switch (result) {
            .failure => |stage_error| try std_ct.testing.expectEqual(expected_tag, std_ct.meta.activeTag(stage_error)),
            .outcome => return error.ExpectedStageError,
        }
    }

    fn freeResponse(gpa: Allocator, response: *gateway_pipeline_ct.Response) void {
        gpa.free(response.body.bytes);
        gpa.free(response.headers);
    }

    // ---------------------------------------------------------------------------
    // 7. concurrency —— RAII 槽：ctx 析构时归还 / 满槽 RateLimited / 未注册放行
    // ---------------------------------------------------------------------------

    // 构造带 `SelectedRoute` 的 `RequestCtx`（concurrency 是派发后闸门；handle 需要
    // ctx.route 才知道取哪个通道的槽）。
    fn ctxWithChannel(gpa: Allocator, channel_key: []const u8) !gateway_pipeline_ct.RequestCtx {
        var ctx = try gateway_pipeline_ct.RequestCtx.fromParts(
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

    // ---------------------------------------------------------------------------
    // 1. auth —— Bearer / x-api-key / x-goog-api-key + sha256 查询 + 非法 key
    // ---------------------------------------------------------------------------

    test "AuthGate 提取 Bearer 并以 SHA-256 查询 token" {
        const gpa = std_ct.testing.allocator;
        const raw_key = "sk-test-auth-1";
        const hash = gate.sha256(raw_key);

        const tokens = try gate.snapshot.SharedSnapshot(gate.TokenSnapshot).init(gpa, gate.TokenSnapshot.init(gpa));
        defer tokens.deinit();
        const tokens_lease = tokens.acquire();
        defer tokens_lease.release();
        try tokens_lease.value.upsert(
            hash,
            gate.TokenEntry.init(try tokenRecord(gpa, "tok-1", "user-1", "vip"), null),
        );

        var auth_gate = gate.AuthGate.init(tokens);
        var arena = std_ct.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var ctx = makeCtx(gpa, try makeMeta(arena.allocator(), try bearerHeader(arena.allocator(), raw_key), "{}"));
        defer ctx.deinit();

        try std_ct.testing.expectEqual(@as(?gate.Rejection, null), try auth_gate.check(&ctx));
        try std_ct.testing.expect(ctx.token != null);
        try std_ct.testing.expectEqualStrings(raw_key, ctx.raw_key.?);
        try std_ct.testing.expectEqualStrings("user-1", ctx.user_key.?);
    }

    test "AuthGate 提取 x-api-key 请求头" {
        const gpa = std_ct.testing.allocator;
        const raw = "sk-xapi";
        const hash = gate.sha256(raw);

        const tokens = try gate.snapshot.SharedSnapshot(gate.TokenSnapshot).init(gpa, gate.TokenSnapshot.init(gpa));
        defer tokens.deinit();
        const tokens_lease = tokens.acquire();
        defer tokens_lease.release();
        try tokens_lease.value.upsert(hash, gate.TokenEntry.init(try tokenRecord(gpa, "k1", "u1", null), null));

        var auth_gate = gate.AuthGate.init(tokens);
        var arena = std_ct.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var ctx = makeCtx(gpa, try makeMeta(arena.allocator(), try singleHeader(arena.allocator(), "x-api-key", raw), "{}"));
        defer ctx.deinit();

        try std_ct.testing.expectEqual(@as(?gate.Rejection, null), try auth_gate.check(&ctx));
        try std_ct.testing.expect(ctx.token != null);
    }

    test "AuthGate 提取 x-goog-api-key 请求头" {
        const gpa = std_ct.testing.allocator;
        const raw = "goog-key-1";
        const hash = gate.sha256(raw);

        const tokens = try gate.snapshot.SharedSnapshot(gate.TokenSnapshot).init(gpa, gate.TokenSnapshot.init(gpa));
        defer tokens.deinit();
        const tokens_lease = tokens.acquire();
        defer tokens_lease.release();
        try tokens_lease.value.upsert(hash, gate.TokenEntry.init(try tokenRecord(gpa, "k2", "u2", null), null));

        var auth_gate = gate.AuthGate.init(tokens);
        var arena = std_ct.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var ctx = makeCtx(gpa, try makeMeta(arena.allocator(), try singleHeader(arena.allocator(), "x-goog-api-key", raw), "{}"));
        defer ctx.deinit();

        try std_ct.testing.expectEqual(@as(?gate.Rejection, null), try auth_gate.check(&ctx));
        try std_ct.testing.expect(ctx.token != null);
    }

    test "AuthGate 拒绝无效 key 并返回 invalid_api_key" {
        const gpa = std_ct.testing.allocator;
        const tokens = try gate.snapshot.SharedSnapshot(gate.TokenSnapshot).init(gpa, gate.TokenSnapshot.init(gpa));
        defer tokens.deinit();

        var auth_gate = gate.AuthGate.init(tokens);
        var arena = std_ct.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var ctx = makeCtx(gpa, try makeMeta(arena.allocator(), try bearerHeader(arena.allocator(), "nope"), "{}"));
        defer ctx.deinit();

        const rejection = (try auth_gate.check(&ctx)) orelse return error.ExpectedRejection;
        try std_ct.testing.expect(rejection == .invalid_api_key);
    }
};
test {
    std.testing.refAllDecls(test_gate_tests_gate);
}
