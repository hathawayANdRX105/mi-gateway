//! `state` — 闸门 2：状态闸门（启用 / 过期 / IP 白名单 / 用户禁用 / `auth_version`）。

const std = @import("std");
const Allocator = std.mem.Allocator;

const chain = @import("chain.zig");
const GateCtx = chain.GateCtx;
const UserInfo = chain.UserInfo;
const Rejection = @import("error.zig").Rejection;
const snapshot = @import("snapshot.zig");

pub const StateGate = struct {
    users: snapshot.UserSnapshotHandle,
    allow_ips: snapshot.IpPolicyHandle,

    pub fn init(users: snapshot.UserSnapshotHandle, allow_ips: snapshot.IpPolicyHandle) StateGate {
        return .{ .users = users, .allow_ips = allow_ips };
    }

    pub fn name(self: *StateGate) []const u8 {
        _ = self;
        return "state";
    }

    pub fn check(self: *StateGate, gate_ctx: *GateCtx) anyerror!?Rejection {
        const token = if (gate_ctx.token) |*value| value else return .auth_skipped;

        // 0. token 自身必须启用
        if (!token.enabled) return .invalid_api_key;

        // 1. 查询用户
        const user_key = gate_ctx.user_key orelse return .auth_skipped;
        // 租约覆盖用户记录读取与后续字符串复制（记录借用快照存储）。
        const users_lease = self.users.acquire();
        defer users_lease.release();
        const user_record = users_lease.value.lookup(user_key) orelse return .user_not_found;

        // 2. 用户状态
        if (!snapshot.UserView.isEnabled(&user_record)) return .user_disabled;

        // 3. auth_version 单调性
        if (snapshot.UserView.authVersion(&user_record) < token.auth_version) {
            return .token_auth_version_mismatch;
        }

        // 4. token 过期
        if (token.expires_at) |expires| {
            if (snapshot.unixSeconds() >= expires) return .token_expired;
        }

        // 5. IP 白名单
        // IP 策略是单值快照；租约在 `allows` 返回后即可释放。
        const ip_lease = self.allow_ips.acquire();
        defer ip_lease.release();
        if (!ip_lease.value.allows(gate_ctx.request_meta.client_ip)) {
            return .ip_not_allowed;
        }

        // 6. 填充 user / group
        const allocator = gate_ctx.allocator;
        const user_group = try allocator.dupe(u8, snapshot.UserView.group(&user_record));
        errdefer allocator.free(user_group);

        const effective_group = if (token.group.len == 0)
            try allocator.dupe(u8, user_group)
        else
            try allocator.dupe(u8, token.group);
        errdefer allocator.free(effective_group);

        // 两份字符串都分配成功后，才替换上下文持有的旧值。
        if (gate_ctx.user) |*previous| previous.deinit(allocator);
        gate_ctx.user = .{
            .id = token.user_id,
            .enabled = snapshot.UserView.isEnabled(&user_record),
            .group = user_group,
            .auth_version = snapshot.UserView.authVersion(&user_record),
        };

        if (gate_ctx.group) |previous| allocator.free(previous);
        gate_ctx.group = effective_group;

        return null;
    }
};

const __colocated_test_namespace = @This();

// ---- 同文件测试，来源于 gate/tests/gate.zig ----
const test_gate_tests_gate = struct {
    // `gateway_gate` 集成测试 —— 七个闸门 + 链顺序。
    //
    // （`tests/gate.rs` 的逐项平移。）

    const std_ct = @import("std");

    const gateway_core = @import("gateway_core");

    const gateway_metering = @import("gateway_metering");

    const gateway_pipeline = @import("gateway_pipeline");

    const records = gateway_core.records;

    const gate = @import("root.zig");

    // ---------------------------------------------------------------------------
    // 辅助函数
    // ---------------------------------------------------------------------------

    fn meta(gpa: Allocator, key: []const u8) !records.SyncMeta {
        return .{
            .key = try gpa.dupe(u8, key),
            .schema_version = 1,
            .logical_version = 1,
            .origin = try gpa.dupe(u8, "test"),
            .updated_at = records.DateTime.fromUnixSeconds(0),
        };
    }

    fn userRecord(gpa: Allocator, key: []const u8, group: []const u8, enabled: bool) !records.UserRecord {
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
            .created_at = records.DateTime.fromUnixSeconds(0),
        };
    }

    fn tokenRecord(gpa: Allocator, key: []const u8, user_key: []const u8, group: ?[]const u8) !records.TokenRecord {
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
        if (entry.allowed_models) |allowed| token.allowed_models = try records.dupeList(gpa, allowed);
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

    // ---------------------------------------------------------------------------
    // 2. state —— 过期 / 禁用 / IP 白名单
    // ---------------------------------------------------------------------------

    test "StateGate 拒绝禁用用户、过期 token 和白名单外 IP" {
        const gpa = std_ct.testing.allocator;
        const raw = "sk-state-1";
        const hash = gate.sha256(raw);

        var token_snapshot = gate.TokenSnapshot.init(gpa);
        try token_snapshot.upsert(
            hash,
            gate.TokenEntry.init(try tokenRecord(gpa, "tok-state", "user-state", null), null),
        );

        const users = try gate.snapshot.SharedSnapshot(gate.UserSnapshot).init(gpa, gate.UserSnapshot.init(gpa));
        defer users.deinit();
        const users_lease = users.acquire();
        defer users_lease.release();
        try users_lease.value.upsert(try userRecord(gpa, "user-state", "default", true));

        const policy = try gate.snapshot.SharedSnapshot(gate.IpPolicy).init(
            gpa,
            try gate.IpPolicy.fromCidrs(gpa, &.{"10.0.0.0/24"}),
        );
        defer policy.deinit();

        var state_gate = gate.StateGate.init(users, policy);

        var arena = std_ct.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const arena_allocator = arena.allocator();

        // a) 禁用用户 → user_disabled
        try users_lease.value.upsert(try userRecord(gpa, "user-state", "default", false));
        var ctx = try ctxWithToken(gpa, arena_allocator, raw, "user-state", &token_snapshot);
        defer ctx.deinit();
        const rejection = (try state_gate.check(&ctx)) orelse return error.ExpectedRejection;
        try std_ct.testing.expect(rejection == .user_disabled);

        // b) token 过期 → token_expired
        try users_lease.value.upsert(try userRecord(gpa, "user-state", "default", true));
        var expired_ctx = try ctxWithToken(gpa, arena_allocator, raw, "user-state", &token_snapshot);
        defer expired_ctx.deinit();
        expired_ctx.token.?.expires_at = gate.snapshot.unixSeconds() - 10;
        const expired = (try state_gate.check(&expired_ctx)) orelse return error.ExpectedRejection;
        try std_ct.testing.expect(expired == .token_expired);

        // c) IP 不在白名单
        var ip_ctx = try ctxWithToken(gpa, arena_allocator, raw, "user-state", &token_snapshot);
        defer ip_ctx.deinit();
        ip_ctx.request_meta.client_ip = "8.8.8.8";
        const blocked = (try state_gate.check(&ip_ctx)) orelse return error.ExpectedRejection;
        try std_ct.testing.expect(blocked == .ip_not_allowed);

        // d) 正常路径
        var happy_ctx = try ctxWithToken(gpa, arena_allocator, raw, "user-state", &token_snapshot);
        defer happy_ctx.deinit();
        try std_ct.testing.expectEqual(@as(?gate.Rejection, null), try state_gate.check(&happy_ctx));
        try std_ct.testing.expectEqualStrings("default", happy_ctx.group.?);

        token_snapshot.deinit();
    }
};
test {
    std.testing.refAllDecls(test_gate_tests_gate);
}
