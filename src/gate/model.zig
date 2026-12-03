//! `model` — 闸门 5：模型白名单（`token.allowed_models`）+ 请求体
//! `model/max_tokens` 解析。
//!
//! 同时承载 [`GroupModelGate`]：组级模型白名单（数据来自
//! [`snapshot.GroupSnapshot`]），与 token 级 [`ModelGate`] 平行的附加闸门。

const std = @import("std");
const Allocator = std.mem.Allocator;

const gateway_core = @import("gateway_core");
const gateway_pipeline = @import("gateway_pipeline");
const records = gateway_core.records;

const chain = @import("chain.zig");
const GateCtx = chain.GateCtx;
const Rejection = @import("error.zig").Rejection;
const snapshot = @import("snapshot.zig");

pub const ModelGate = struct {
    pub fn name(self: *ModelGate) []const u8 {
        _ = self;
        return "model";
    }

    pub fn check(self: *ModelGate, gate_ctx: *GateCtx) anyerror!?Rejection {
        _ = self;
        // 0. 请求体尚未解析时先解析 model + max_tokens，再取 token 与模型名。
        if (try gate_ctx.ensureModelParsed()) |rejection| return rejection;
        const found = switch (gate_ctx.modelAndToken()) {
            .failure => |rejection| return rejection,
            .value => |value| value,
        };

        // 1. 白名单匹配。
        const allowed = found.token.allowed_models orelse return null;
        if (allowed.len == 0) return null;
        for (allowed) |pattern| {
            if (matchModel(pattern, found.model)) return null;
        }
        return .{ .model_forbidden = .{ .model = found.model } };
    }
};

/// 只负责解析模型的闸门：不跑认证的装配（facade 的 `Shape::Open`）仍需在转发前
/// 拿到 `requested_model`，所以解析必须能脱离 token 表达。它只执行
/// `ensureModelParsed` —— 无白名单、无 token 查询。
pub const ModelParseGate = struct {
    pub fn name(self: *ModelParseGate) []const u8 {
        _ = self;
        return "model-parse";
    }

    pub fn check(self: *ModelParseGate, gate_ctx: *GateCtx) anyerror!?Rejection {
        _ = self;
        return gate_ctx.ensureModelParsed();
    }
};

/// 请求体里的 `model` / `max_tokens`（`[OI]` 与 Anthropic 共用的字段名）。
pub const BodyModel = struct {
    model: ?[]const u8 = null,
    max_tokens: ?u32 = null,
    /// Anthropic 使用 `max_completion_tokens` 等变体。
    max_completion_tokens: ?u32 = null,
};

/// 共享的请求体解析入口（quota 与 model 闸门共用）：填充闸门上下文里的
/// `requested_model` / `requested_max_tokens`。
///
/// 不返回拒绝：磁盘上的 body 尚未解析、非 JSON / 解析失败的 body 直接跳过、缺少
/// 目标字段的 body 不改变任何东西 —— 三者都是“放行”。
pub fn parseBodyModelInto(body: *const gateway_pipeline.BodySource, gate_ctx: *GateCtx) Allocator.Error!void {
    const bytes = switch (body.*) {
        .in_memory => |in_memory| in_memory,
        // 磁盘 body 尚未解析（与 Rust 一致）
        .on_disk => return,
    };
    var document = std.json.parseFromSlice(std.json.Value, gate_ctx.allocator, bytes, .{}) catch return;
    defer document.deinit();
    const object = switch (document.value) {
        .object => |inner| inner,
        else => return, // 非 JSON 对象 → 跳过
    };

    // serde 语义：任一目标字段类型不对 → 整个 body 解析失败 → 跳过。
    if (object.get("model")) |value| {
        if (value != .string) return;
    }
    if (object.get("max_tokens")) |value| {
        if (value != .integer) return;
    }
    if (object.get("max_completion_tokens")) |value| {
        if (value != .integer) return;
    }

    // 校验通过后，模型名移交上下文，max_tokens 取两种字段名的首个有效值。
    if (records.jsonGetString(object, "model")) |requested| {
        if (gate_ctx.requested_model) |previous| gate_ctx.allocator.free(previous);
        gate_ctx.requested_model = try gate_ctx.allocator.dupe(u8, requested);
    }

    gate_ctx.requested_max_tokens = records.jsonGetInt(u32, object, "max_tokens") orelse
        records.jsonGetInt(u32, object, "max_completion_tokens");
}

/// 模型名匹配：精确匹配，或尾部 `*` 通配（如 `gpt-4*` 匹配 `gpt-4o`）。
pub fn matchModel(pattern: []const u8, model_name: []const u8) bool {
    if (std.mem.eql(u8, pattern, model_name)) return true;
    if (pattern.len > 0 and pattern[pattern.len - 1] == '*') {
        return std.mem.startsWith(u8, model_name, pattern[0 .. pattern.len - 1]);
    }
    return false;
}

/// 组级模型闸门：按 `ctx.group` 匹配组白名单（数据来自
/// [`snapshot.GroupSnapshot`]）。
///
/// 与 token 级 [`ModelGate`] 平行的**附加**闸门（挂载顺序：最好在 `ModelGate`
/// 之后，因为它依赖后者把 `requested_model` 解析进 ctx；本闸门不解析请求体）。
///
/// fail-open 策略 —— “未配置” 从不阻断：
/// - 缺少 `ctx.group` / 组不在快照里 / 白名单为空 → 放行；
/// - 只有组存在且白名单非空、且没有任何模式（含 `gpt-4*` 通配）匹配时，才返回
///   [`Rejection.model_not_allowed_for_group`]。
///
/// 禁用组是 fail-open 的例外：组存在且被管理台禁用（`enabled = false`）时，**整组**
/// 拒绝为 [`Rejection.group_disabled`]（见 migration 0001 中 `api_groups.status`
/// 的注释：禁用组 → 闸门层整组拒绝）。
pub const GroupModelGate = struct {
    groups: snapshot.GroupSnapshotHandle,

    pub fn init(groups: snapshot.GroupSnapshotHandle) GroupModelGate {
        return .{ .groups = groups };
    }

    pub fn name(self: *GroupModelGate) []const u8 {
        _ = self;
        return "group_model";
    }

    pub fn check(self: *GroupModelGate, gate_ctx: *GateCtx) anyerror!?Rejection {
        const requested = gate_ctx.requested_model orelse return .model_not_specified;

        // 无组 / 空组名 = 未配置组级门禁 → fail-open。
        const group = gate_ctx.group orelse return null;
        if (group.len == 0) return null;

        // 白名单切片借用快照存储：租约覆盖整个匹配过程。
        const groups_lease = self.groups.acquire();
        defer groups_lease.release();
        const groups = groups_lease.value;
        // 管理台显式禁用（status≠1）的组整组拒绝，与白名单无关。
        if (groups.isDisabled(group)) return .{ .group_disabled = .{ .group = group } };

        // 组缺失（未配置）→ fail-open；组存在但白名单为空同样不限制。
        const allowed = groups.allowedModels(group) orelse return null;
        if (allowed.len == 0) return null;
        for (allowed) |pattern| {
            if (matchModel(pattern, requested)) return null;
        }
        return .{ .model_not_allowed_for_group = .{ .model = requested, .group = group } };
    }
};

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
    // 5. model —— 白名单 + 通配
    // ---------------------------------------------------------------------------

    test "ModelGate 放行白名单模型并拒绝其他模型" {
        const gpa = std_ct.testing.allocator;
        var model_gate = gate.ModelGate{};

        var arena = std_ct.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const arena_allocator = arena.allocator();

        const allowed = try records_ct.dupeList(gpa, &.{ "gpt-4*", "claude-3-haiku" });

        var ctx = makeCtx(gpa, try makeMeta(arena_allocator, &.{}, "{\"model\":\"gpt-4o\",\"max_tokens\":1024}"));
        defer ctx.deinit();
        ctx.token = .{
            .id = try gpa.dupe(u8, "tok-1"),
            .user_key = try gpa.dupe(u8, "user-test"),
            .user_id = 1,
            .id_hash = @splat(0),
            .group = try gpa.dupe(u8, "g"),
            .enabled = true,
            .expires_at = null,
            .allowed_models = try records_ct.dupeList(gpa, allowed),
            .auth_version = 1,
        };
        try std_ct.testing.expectEqual(@as(?gate.Rejection, null), try model_gate.check(&ctx));

        var exact_ctx = makeCtx(gpa, try makeMeta(arena_allocator, &.{}, "{\"model\":\"claude-3-haiku\",\"max_tokens\":1024}"));
        defer exact_ctx.deinit();
        exact_ctx.token = .{
            .id = try gpa.dupe(u8, "tok-1"),
            .user_key = try gpa.dupe(u8, "user-test"),
            .user_id = 1,
            .id_hash = @splat(0),
            .group = try gpa.dupe(u8, "g"),
            .enabled = true,
            .expires_at = null,
            .allowed_models = try records_ct.dupeList(gpa, allowed),
            .auth_version = 1,
        };
        try std_ct.testing.expectEqual(@as(?gate.Rejection, null), try model_gate.check(&exact_ctx));

        var denied_ctx = makeCtx(gpa, try makeMeta(arena_allocator, &.{}, "{\"model\":\"gemini-1.5\",\"max_tokens\":1024}"));
        defer denied_ctx.deinit();
        denied_ctx.token = .{
            .id = try gpa.dupe(u8, "tok-1"),
            .user_key = try gpa.dupe(u8, "user-test"),
            .user_id = 1,
            .id_hash = @splat(0),
            .group = try gpa.dupe(u8, "g"),
            .enabled = true,
            .expires_at = null,
            .allowed_models = allowed,
            .auth_version = 1,
        };
        const rejection = (try model_gate.check(&denied_ctx)) orelse return error.ExpectedRejection;
        try std_ct.testing.expect(rejection == .model_forbidden);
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

    const gateway_pipeline_ct = @import("gateway_pipeline");

    const records_ct = gateway_core_ct.records;

    const gate = @import("root.zig");

    const GroupEntry = gate.snapshot.GroupEntry;

    const GroupSnapshot = gate.snapshot.GroupSnapshot;

    const GroupSnapshotHandle = gate.snapshot.GroupSnapshotHandle;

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
        const request = try gateway_pipeline_ct.RequestCtx.fromParts(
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
    // GroupModelGate.check（分组模型闸门）
    // ---------------------------------------------------------------------------

    test "vip 组允许通配匹配" {
        const gpa = std_ct.testing.allocator;
        const groups = try groupSnapshot(gpa);
        defer groups.deinit();
        var group_gate = gate.GroupModelGate.init(groups);

        var arena = std_ct.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        // `gpt-4*` 通配匹配 gpt-4o → 放行
        var ctx = try makeCtx(arena.allocator(), gpa, "vip", "gpt-4o");
        defer ctx.deinit();
        try std_ct.testing.expectEqual(@as(?gate.Rejection, null), try group_gate.check(&ctx));
    }

    test "vip 组拒绝不匹配的 model" {
        const gpa = std_ct.testing.allocator;
        const groups = try groupSnapshot(gpa);
        defer groups.deinit();
        var group_gate = gate.GroupModelGate.init(groups);

        var arena = std_ct.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var ctx = try makeCtx(arena.allocator(), gpa, "vip", "claude-x");
        defer ctx.deinit();
        const rejection = (try group_gate.check(&ctx)) orelse return error.ExpectedRejection;
        // 拒绝体应携带具体 model + group 以便排障。
        try std_ct.testing.expect(rejection == .model_not_allowed_for_group);
        try std_ct.testing.expectEqualStrings("claude-x", rejection.model_not_allowed_for_group.model);
        try std_ct.testing.expectEqualStrings("vip", rejection.model_not_allowed_for_group.group);
    }

    test "空白名单组默认放行任意 model" {
        const gpa = std_ct.testing.allocator;
        const groups = try groupSnapshot(gpa);
        defer groups.deinit();
        var group_gate = gate.GroupModelGate.init(groups);

        var arena = std_ct.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        // "public" 空白名单 = 该组不限制模型
        var ctx = try makeCtx(arena.allocator(), gpa, "public", "anything-at-all");
        defer ctx.deinit();
        try std_ct.testing.expectEqual(@as(?gate.Rejection, null), try group_gate.check(&ctx));
    }

    test "未知或缺失 group 时放行" {
        const gpa = std_ct.testing.allocator;
        const groups = try groupSnapshot(gpa);
        defer groups.deinit();
        var group_gate = gate.GroupModelGate.init(groups);

        var arena = std_ct.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();

        // 组不存在（未配置）→ fail-open
        var ctx = try makeCtx(arena.allocator(), gpa, "no-such-group", "claude-x");
        defer ctx.deinit();
        try std_ct.testing.expectEqual(@as(?gate.Rejection, null), try group_gate.check(&ctx));
        ctx.deinit();

        // ctx 没有 group → 同样 fail-open
        var ctx_none = try makeCtx(arena.allocator(), gpa, null, "claude-x");
        defer ctx_none.deinit();
        try std_ct.testing.expectEqual(@as(?gate.Rejection, null), try group_gate.check(&ctx_none));

        // 空字符串组名算未配置（与链的 group 提升语义一致）
        var ctx_empty = try makeCtx(arena.allocator(), gpa, "", "claude-x");
        defer ctx_empty.deinit();
        try std_ct.testing.expectEqual(@as(?gate.Rejection, null), try group_gate.check(&ctx_empty));
    }

    test "禁用组即使白名单为空也拒绝" {
        const gpa = std_ct.testing.allocator;
        // 契约（migration 0001 api_groups.status 注释）：status≠1 的禁用组 → 闸门整组拒绝。
        const shared = blk: {
            var groups = GroupSnapshot.init(gpa);
            errdefer groups.deinit();
            try groups.upsert(try gpa.dupe(u8, "blocked"), .{
                .allowed_models = try records_ct.dupeList(gpa, &.{}),
                .multiplier = 1.0,
                .enabled = false,
            });
            // 前提检查：该组白名单为空 = 单看白名单任何模型都会通过，所以拒绝只能来自
            // 禁用位（而非 model_not_allowed_for_group）。
            try std_ct.testing.expectEqual(@as(usize, 0), groups.allowedModels("blocked").?.len);
            try std_ct.testing.expect(groups.isDisabled("blocked"));
            break :blk try gate.snapshot.SharedSnapshot(GroupSnapshot).init(gpa, groups);
        };
        defer shared.deinit();

        var group_gate = gate.GroupModelGate.init(shared);
        var arena = std_ct.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var ctx = try makeCtx(arena.allocator(), gpa, "blocked", "any-model-at-all");
        defer ctx.deinit();

        const rejection = (try group_gate.check(&ctx)) orelse return error.ExpectedRejection;
        try std_ct.testing.expect(rejection == .group_disabled);
        try std_ct.testing.expectEqualStrings("blocked", rejection.group_disabled.group);
    }

    test "缺失 requested_model 返回 model_not_specified" {
        const gpa = std_ct.testing.allocator;
        const groups = try groupSnapshot(gpa);
        defer groups.deinit();
        var group_gate = gate.GroupModelGate.init(groups);

        var arena = std_ct.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var ctx = try makeCtx(arena.allocator(), gpa, "vip", null);
        defer ctx.deinit();
        const rejection = (try group_gate.check(&ctx)) orelse return error.ExpectedRejection;
        try std_ct.testing.expect(rejection == .model_not_specified);
    }
};
test {
    std.testing.refAllDecls(test_gate_tests_group_model);
}
