//! `chain` — `GateChain`：把多个闸门串成一个 stage。
//!
//! 对外看起来就是一个 stage；内部按顺序执行，遇到第一个失败立即返回。
//!
//! ## 设计要点
//!
//! - 闸门接口是 “context 指针 + vtable”（与 `gateway_pipeline.Stage` 同构）；
//!   数据面每连接一个阻塞 worker，不需要异步。
//! - 闸门检查返回 `anyerror!?Rejection`：`null` = 放行，`Rejection` = 拒绝，
//!   `error` = 内部分配失败。
//! - `TokenInfo` / `UserInfo` 定义在本文件：闸门链需要它们，根模块又要重导出
//!   链类型，放这里可避免循环 import；`gateway_gate.TokenInfo` 等公开路径不变。
//! - 闸门内部字符串由 `GateCtx` 拥有。链通过时把 token
//!   搬进 `RequestCtx`，并把所有权挂到 `RequestCtx.drop_guards`（`RequestCtx.deinit`
//!   不释放 `token` 字段，drop guard 是唯一的无泄漏出口）。

const std = @import("std");
const Allocator = std.mem.Allocator;

const gateway_core = @import("gateway_core");
const gateway_pipeline = @import("gateway_pipeline");
const records = gateway_core.records;

const errors = @import("error.zig");
const Rejection = errors.Rejection;
const rejectionToResponse = errors.rejectionToResponse;
const model = @import("model.zig");

// ============================================================================
// TokenInfo / UserInfo —— auth / state 产出的闸门视图
// ============================================================================

/// auth 产出的 token 元数据（链内填充，通过时提升为 `RequestCtx.token`）。
pub const TokenInfo = struct {
    /// token 身份主键：`TokenRecord.meta.key`（UUID 字符串）；配额与限流桶直接以
    /// 它为键。
    id: []const u8,
    /// 拥有该 token 的用户 UUID 字符串（`TokenRecord.user_key`）。结算按用户键
    /// 扣费 —— 曾经只有 `token.id` 导致扣错键（钱包从未被扣），本字段闭合归属链。
    user_key: []const u8,
    user_id: i64,
    /// raw_key 的 sha256 摘要
    id_hash: [32]u8,
    group: []const u8,
    enabled: bool,
    expires_at: ?i64,
    allowed_models: ?[]const []const u8,
    auth_version: u64,

    pub fn deinit(self: *const TokenInfo, allocator: Allocator) void {
        allocator.free(self.id);
        allocator.free(self.user_key);
        allocator.free(self.group);
        if (self.allowed_models) |allowed| records.freeList(allocator, allowed);
    }

    pub fn deepDupe(self: TokenInfo, allocator: Allocator) Allocator.Error!TokenInfo {
        var out = TokenInfo{
            .id = try allocator.dupe(u8, self.id),
            .user_key = "",
            .user_id = self.user_id,
            .id_hash = self.id_hash,
            .group = "",
            .enabled = self.enabled,
            .expires_at = self.expires_at,
            .allowed_models = null,
            .auth_version = self.auth_version,
        };
        errdefer out.deinit(allocator);

        out.user_key = try allocator.dupe(u8, self.user_key);
        out.group = try allocator.dupe(u8, self.group);
        if (self.allowed_models) |allowed| out.allowed_models = try records.dupeList(allocator, allowed);

        return out;
    }
};

/// auth 产出的用户元数据。
pub const UserInfo = struct {
    id: i64,
    enabled: bool,
    group: []const u8,
    auth_version: u64,

    pub fn deinit(self: *const UserInfo, allocator: Allocator) void {
        allocator.free(self.group);
    }

    pub fn dupe(self: UserInfo, allocator: Allocator) Allocator.Error!UserInfo {
        return .{
            .id = self.id,
            .enabled = self.enabled,
            .group = try allocator.dupe(u8, self.group),
            .auth_version = self.auth_version,
        };
    }
};

// ============================================================================
// GateCtx —— 闸门之间共享的请求级中间态
// ============================================================================

/// 闸门检查上下文。
pub const GateCtx = struct {
    allocator: Allocator,
    /// 不可变请求输入。
    request_meta: gateway_pipeline.RequestMeta,
    /// auth 阶段抽取的明文 key。
    raw_key: ?[]const u8 = null,
    /// auth 阶段写入：契约 `UserRecord.meta.key`（state 闸门使用）。
    user_key: ?[]const u8 = null,
    /// auth 通过后填充。
    token: ?TokenInfo = null,
    /// state 通过后填充。
    user: ?UserInfo = null,
    /// 生效分组（token.group 优先，user.group 兜底）。
    group: ?[]const u8 = null,
    /// quota 阶段计算出的成本。
    estimated_cost: ?i64 = null,
    /// model 阶段从请求体解析出的模型名。
    requested_model: ?[]const u8 = null,
    /// model 阶段从请求体解析出的 `max_tokens`。
    requested_max_tokens: ?u32 = null,
    /// quota 闸门在准入时取得的预扣；整链通过时提升进 `RequestCtx.hold`，
    /// 后续闸门拒绝时由链释放。
    hold: ?gateway_core.Hold = null,
    /// grant 闸门命中的权益键；非空时结算事件携带它并写回预算。
    grant_key: ?[]const u8 = null,
    /// 命中权益的商品价目行；quota 闸门优先用它估算成本。
    grant_price: ?gateway_core.gate.PriceRow = null,
    /// 命中权益的倍率。
    grant_multiplier: f64 = 1.0,

    pub fn init(allocator: Allocator, request_meta: gateway_pipeline.RequestMeta) GateCtx {
        return .{ .allocator = allocator, .request_meta = request_meta };
    }

    /// 释放本上下文拥有的字符串 / 预扣。调用后不可再用。
    pub fn deinit(self: *GateCtx) void {
        const allocator = self.allocator;
        if (self.raw_key) |value| allocator.free(value);
        if (self.user_key) |value| allocator.free(value);
        if (self.token) |*token| token.deinit(allocator);
        if (self.user) |*user| user.deinit(allocator);
        if (self.group) |value| allocator.free(value);
        if (self.grant_key) |value| allocator.free(value);
        if (self.requested_model) |value| allocator.free(value);
        if (self.hold) |*hold| hold.deinit(allocator);
        self.* = .{ .allocator = allocator, .request_meta = self.request_meta };
    }

    /// 确保请求体已解析出 `model` / `max_tokens`；`requested_model` 已设置时跳过。
    ///
    /// 返回值：`null` = 成功，`Rejection` = 请求体解析拒绝（当前实现从不拒绝，
    /// 保留形状以便未来加体积校验）。
    pub fn ensureModelParsed(self: *GateCtx) Allocator.Error!?Rejection {
        if (self.requested_model == null) {
            try model.parseBodyModelInto(&self.request_meta.body, self);
        }
        return null;
    }

    /// 取本请求的公共模型名与 token（`model` / `quota` 闸门共用）。
    ///
    /// 需先调用 [`ensureModelParsed`]。
    pub fn modelAndToken(self: *GateCtx) ModelLookup {
        const token = if (self.token) |*value| value else return .{ .failure = .auth_skipped };
        const requested = self.requested_model orelse return .{ .failure = .model_not_specified };
        return .{ .value = .{ .model = requested, .token = token } };
    }
};

pub const ModelLookup = union(enum) {
    value: struct { model: []const u8, token: *const TokenInfo },
    failure: Rejection,
};

/// 闸门全部通过后的最终产物（保留；链目前只把 token 与模型名提升进 `RequestCtx`）。
pub const Gated = struct {
    token: TokenInfo,
    user: UserInfo,
    group: []const u8,
};

// ============================================================================
// 闸门接口
// ============================================================================

fn GateImpl(comptime T: type) type {
    return struct {
        fn name(context: *anyopaque) []const u8 {
            const self: *T = @ptrCast(@alignCast(context));
            return self.name();
        }
        fn check(context: *anyopaque, gate_ctx: *GateCtx) anyerror!?Rejection {
            const self: *T = @ptrCast(@alignCast(context));
            return self.check(gate_ctx);
        }
    };
}

/// 类型擦除的闸门接口（context 指针 + vtable，可跨线程并发调用）。
pub const Gate = struct {
    context: *anyopaque,
    vtable: *const Vtable,

    pub const Vtable = struct {
        name: *const fn (context: *anyopaque) []const u8,
        check: *const fn (context: *anyopaque, gate_ctx: *GateCtx) anyerror!?Rejection,
    };

    pub fn name(self: Gate) []const u8 {
        return self.vtable.name(self.context);
    }

    pub fn check(self: Gate, gate_ctx: *GateCtx) anyerror!?Rejection {
        return self.vtable.check(self.context, gate_ctx);
    }

    pub fn from(comptime T: type, instance: *T) Gate {
        const Impl = GateImpl(T);
        return .{ .context = instance, .vtable = &.{ .name = Impl.name, .check = Impl.check } };
    }
};

// ============================================================================
// GateChain —— 闸门串行编排
// ============================================================================

/// 多个闸门的串行编排。
pub const GateChain = struct {
    allocator: Allocator,
    gates: std.ArrayListUnmanaged(Gate) = .empty,
    /// 后续闸门拒绝时释放 quota 闸门预扣用的账本句柄；未挂载时为 null（不存在
    /// 预扣）。
    ledger: ?gateway_core.Ledger = null,

    pub fn init(allocator: Allocator) GateChain {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *GateChain) void {
        self.gates.deinit(self.allocator);
    }

    /// 追加一个具体闸门。
    pub fn push(self: *GateChain, comptime T: type, instance: *T) Allocator.Error!*GateChain {
        try self.gates.append(self.allocator, Gate.from(T, instance));
        return self;
    }

    /// 追加一个已类型擦除的闸门。
    pub fn pushGate(self: *GateChain, gate: Gate) Allocator.Error!*GateChain {
        try self.gates.append(self.allocator, gate);
        return self;
    }

    /// 挂载账本，使先前闸门（quota）的预扣能在后续闸门拒绝时释放。
    pub fn withLedger(self: *GateChain, ledger: gateway_core.Ledger) *GateChain {
        self.ledger = ledger;
        return self;
    }

    /// 移除名为 `name` 的闸门；返回是否移除了一个。
    pub fn remove(self: *GateChain, gate_name: []const u8) bool {
        var index: usize = 0;
        while (index < self.gates.items.len) : (index += 1) {
            if (std.mem.eql(u8, self.gates.items[index].name(), gate_name)) {
                _ = self.gates.orderedRemove(index);
                return true;
            }
        }
        return false;
    }

    /// 当前是否挂载了名为 `name` 的闸门。
    pub fn contains(self: *const GateChain, gate_name: []const u8) bool {
        for (self.gates.items) |gate| {
            if (std.mem.eql(u8, gate.name(), gate_name)) return true;
        }
        return false;
    }

    pub fn len(self: *const GateChain) usize {
        return self.gates.items.len;
    }

    pub fn isEmpty(self: *const GateChain) bool {
        return self.gates.items.len == 0;
    }

    /// 作为 `gateway_pipeline.Stage` 挂载。
    pub fn stage(self: *GateChain) gateway_pipeline.Stage {
        return gateway_pipeline.Stage.from(GateChain, self);
    }

    pub fn name(self: *GateChain) []const u8 {
        _ = self;
        return "gate";
    }

    pub fn handle(self: *GateChain, request: *gateway_pipeline.RequestCtx) anyerror!gateway_pipeline.StageRunOutcome {
        var gate_ctx = GateCtx.init(request.allocator, request.request);
        defer gate_ctx.deinit();

        for (self.gates.items) |gate| {
            const rejection = gate.check(&gate_ctx) catch |err| {
                self.releaseHold(&gate_ctx, request.allocator);
                return err;
            };

            if (rejection) |reason| {
                std.log.scoped(.gateway_gate).warn("gate chain rejected request: {s}", .{reason.code()});
                // 后续闸门拒绝（例如 quota 之后的限流）：释放先前闸门取得的预扣，
                // 避免预留一直挂到下一次 reload 重建账本。
                self.releaseHold(&gate_ctx, request.allocator);

                const response = try rejectionToResponse(request.allocator, reason);
                return .{ .outcome = .{ .short_circuit = response } };
            }
        }

        // 全部通过：把 token 与模型名提升进 `RequestCtx`。
        if (gate_ctx.requested_model) |_| {
            try promoteRequestedModel(&gate_ctx, request);
        }

        if (gate_ctx.requested_max_tokens) |max_tokens| {
            request.requested_max_tokens = max_tokens;
        }

        try promoteToken(&gate_ctx, request);

        if (gate_ctx.grant_key) |key| {
            gate_ctx.grant_key = null;
            try promoteGrantKey(&gate_ctx, request, key);
        }

        if (gate_ctx.hold) |hold| {
            request.hold = hold;
            gate_ctx.hold = null;
        }

        return .{ .outcome = .proceed };
    }

    fn releaseHold(self: *GateChain, gate_ctx: *GateCtx, allocator: Allocator) void {
        const hold = gate_ctx.hold orelse return;
        gate_ctx.hold = null;
        if (self.ledger) |ledger| ledger.release(&hold);
        hold.deinit(allocator);
    }
};

// ============================================================================
// token 提升 —— 所有权移交给 RequestCtx（经 drop guard 释放）
// ============================================================================

/// `RequestCtx.requested_model` 的字符串所有权租约（与 token 同一手法）。
const ModelLease = struct {
    allocator: Allocator,
    model: []const u8,
};

fn releaseModelLease(context: *anyopaque) void {
    const lease: *ModelLease = @ptrCast(@alignCast(context));
    lease.allocator.free(lease.model);
    lease.allocator.destroy(lease);
}

/// 把解析出的模型名搬进 `RequestCtx.requested_model`，所有权交给 drop guard。
/// `RequestCtx.grant_key` 的所有权租约：链把 GrantGate 取得的权益键
/// 移到请求上下文，由 drop guard 在请求析构时释放。
const GrantKeyLease = struct {
    allocator: Allocator,
    key: []const u8,
};

fn releaseGrantKeyLease(context: *anyopaque) void {
    const lease: *GrantKeyLease = @ptrCast(@alignCast(context));
    lease.allocator.free(lease.key);
    lease.allocator.destroy(lease);
}

fn promoteGrantKey(gate_ctx: *GateCtx, request: *gateway_pipeline.RequestCtx, key: []const u8) Allocator.Error!void {
    const lease = try request.allocator.create(GrantKeyLease);
    lease.* = .{ .allocator = request.allocator, .key = key };
    errdefer {
        request.allocator.free(key);
        request.allocator.destroy(lease);
    }
    try request.drop_guards.append(request.allocator, .{
        .context = lease,
        .deinit_fn = releaseGrantKeyLease,
    });
    request.grant_key = key;
    _ = gate_ctx;
}

fn promoteRequestedModel(gate_ctx: *GateCtx, request: *gateway_pipeline.RequestCtx) Allocator.Error!void {
    const requested = gate_ctx.requested_model orelse return;
    gate_ctx.requested_model = null;

    const lease = try request.allocator.create(ModelLease);
    lease.* = .{ .allocator = request.allocator, .model = requested };
    errdefer {
        request.allocator.free(requested);
        request.allocator.destroy(lease);
    }

    try request.drop_guards.append(request.allocator, .{
        .context = lease,
        .deinit_fn = releaseModelLease,
    });

    request.requested_model = requested;
}

/// `RequestCtx.token` 的字符串所有权租约。
///
/// `RequestCtx.deinit` 不释放 `token` 字段（它是不持有所有权的引用视图），因此链把 token 字符串
/// 的所有权放在 drop guard 里：ctx 析构时一次性释放，不会漏也不会二次释放。
const TokenLease = struct {
    allocator: Allocator,
    id: []const u8,
    user_key: []const u8,
    group: []const u8,
    allowed_models: ?[]const []const u8,
};

fn releaseTokenLease(context: *anyopaque) void {
    const lease: *TokenLease = @ptrCast(@alignCast(context));
    const allocator = lease.allocator;
    allocator.free(lease.id);
    allocator.free(lease.user_key);
    allocator.free(lease.group);
    if (lease.allowed_models) |allowed| records.freeList(allocator, allowed);
    allocator.destroy(lease);
}

fn destroyTokenLease(lease: *TokenLease) void {
    releaseTokenLease(lease);
}

/// 把闸门 token 搬进 `RequestCtx.token`。
///
/// 生效分组 = `StateGate` 计算出的 `gate_ctx.group`（非空时），否则 token 自己的
/// 分组。直接用 `token.group` 会让没有显式分组的 token 带空分组进入派发，无法匹配
/// `route_unit` 的 group → 永远 404。
fn promoteToken(gate_ctx: *GateCtx, request: *gateway_pipeline.RequestCtx) Allocator.Error!void {
    const token_value = gate_ctx.token orelse return;
    const token = token_value;
    gate_ctx.token = null;

    // 生效分组可能改用 StateGate 的副本；只有指针不同时才释放 token 原分组。
    var group = token.group;
    if (gate_ctx.group) |effective| {
        if (effective.len != 0) {
            if (effective.ptr != token.group.ptr) request.allocator.free(token.group);
            group = effective;
            gate_ctx.group = null;
        }
    }

    var transferred = true;
    errdefer if (transferred) freeLeaseFields(request.allocator, token.id, token.user_key, group, token.allowed_models);

    const lease = try request.allocator.create(TokenLease);
    lease.* = .{
        .allocator = request.allocator,
        .id = token.id,
        .user_key = token.user_key,
        .group = group,
        .allowed_models = token.allowed_models,
    };
    transferred = false;
    errdefer destroyTokenLease(lease);

    try request.drop_guards.append(request.allocator, .{
        .context = lease,
        .deinit_fn = releaseTokenLease,
    });

    request.token = .{
        .id = lease.id,
        .user_key = lease.user_key,
        .group = lease.group,
        .enabled = token.enabled,
        .allowed_models = lease.allowed_models,
        .auth_version = token.auth_version,
    };
}

fn freeLeaseFields(
    allocator: Allocator,
    id: []const u8,
    user_key: []const u8,
    group: []const u8,
    allowed_models: ?[]const []const u8,
) void {
    allocator.free(id);
    allocator.free(user_key);
    allocator.free(group);
    if (allowed_models) |allowed| records.freeList(allocator, allowed);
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
    // 8. chain —— 顺序短路 + 正常路径提升 token
    // ---------------------------------------------------------------------------

    test "GateChain 在首个闸门失败时短路" {
        const gpa = std_ct.testing.allocator;
        const tokens = try gate.snapshot.SharedSnapshot(gate.TokenSnapshot).init(gpa, gate.TokenSnapshot.init(gpa));
        defer tokens.deinit();
        var auth_gate = gate.AuthGate.init(tokens);

        var chain = gate.GateChain.init(gpa);
        defer chain.deinit();
        _ = try chain.push(gate.AuthGate, &auth_gate);

        var ctx = try gateway_pipeline_ct.RequestCtx.fromParts(
            gpa,
            "POST",
            "/v1/chat/completions",
            &.{},
            "{}",
            "10.0.0.5",
        );
        defer ctx.deinit();

        const result = try chain.handle(&ctx);
        switch (result) {
            .outcome => |outcome| switch (outcome) {
                .short_circuit => |response| {
                    var mutable = response;
                    defer freeResponse(gpa, &mutable);
                    try std_ct.testing.expectEqual(@as(u16, 401), response.status);
                },
                else => return error.ExpectedShortCircuit,
            },
            .failure => return error.ExpectedShortCircuit,
        }
        try std_ct.testing.expect(ctx.token == null);
    }

    test "GateChain 正常路径将 token 提升到 ctx" {
        const gpa = std_ct.testing.allocator;
        const raw = "sk-chain-1";
        const hash = gate.sha256(raw);

        // token 表（quota 按 token.id == meta.key 查）
        const tokens = try gate.snapshot.SharedSnapshot(gate.TokenSnapshot).init(gpa, gate.TokenSnapshot.init(gpa));
        defer tokens.deinit();
        const tokens_lease = tokens.acquire();
        defer tokens_lease.release();
        try tokens_lease.value.upsert(
            hash,
            gate.TokenEntry.init(
                try tokenRecord(gpa, "1", "u1", "vip"),
                try records_ct.dupeList(gpa, &.{"gpt-4*"}),
            ),
        );

        const users = try gate.snapshot.SharedSnapshot(gate.UserSnapshot).init(gpa, gate.UserSnapshot.init(gpa));
        defer users.deinit();
        const users_lease = users.acquire();
        defer users_lease.release();
        try users_lease.value.upsert(try userRecord(gpa, "u1", "default", true));

        const pricing = try gate.snapshot.SharedSnapshot(gate.PricingSnapshot).init(gpa, gate.PricingSnapshot.init(gpa));
        defer pricing.deinit();
        const pricing_lease = pricing.acquire();
        defer pricing_lease.release();
        try pricing_lease.value.upsert(
            try gpa.dupe(u8, "gpt-4o"),
            try gpa.dupe(u8, "default"),
            .{ .input_per_m = 5.0, .output_per_m = 15.0, .cache_per_m = 1.0 },
        );

        // quota 键必须等于 token.id（== token 的 meta.key）== "1"
        const quotas = try gate.snapshot.SharedSnapshot(gate.QuotaSnapshot).init(gpa, gate.QuotaSnapshot.init(gpa));
        defer quotas.deinit();
        const quotas_lease = quotas.acquire();
        defer quotas_lease.release();
        try quotas_lease.value.upsert(try gpa.dupe(u8, "1"), 100_000_000);

        const ip_policy = try gate.snapshot.SharedSnapshot(gate.IpPolicy).init(gpa, gate.IpPolicy.allowsEveryone());
        defer ip_policy.deinit();

        var limiter = gate.RateLimiter.init(gpa, 1000, 60);
        defer limiter.deinit();

        var ledger = gateway_metering.ledger.MemoryLedger.init(gpa);
        defer ledger.deinit();
        ledger.setBalance("u1", "1", 100_000_000);

        var auth_gate = gate.AuthGate.init(tokens);
        var state_gate = gate.StateGate.init(users, ip_policy);
        var quota_gate = gate.QuotaGate.init(quotas, pricing, gateway_core_ct.Ledger.from(gateway_metering.ledger.MemoryLedger, &ledger));
        var rate_gate = gate.RateLimitGate.init(&limiter);
        var model_gate = gate.ModelGate{};

        var chain = gate.GateChain.init(gpa);
        defer chain.deinit();
        _ = try chain.push(gate.AuthGate, &auth_gate);
        _ = try chain.push(gate.StateGate, &state_gate);
        _ = try chain.push(gate.QuotaGate, &quota_gate);
        _ = try chain.push(gate.RateLimitGate, &rate_gate);
        _ = try chain.push(gate.ModelGate, &model_gate);

        var arena = std_ct.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const headers = try bearerHeader(arena.allocator(), raw);
        var ctx = try gateway_pipeline_ct.RequestCtx.fromParts(
            gpa,
            "POST",
            "/v1/chat/completions",
            headers,
            "{\"model\":\"gpt-4o\",\"max_tokens\":256}",
            "10.0.0.5",
        );
        defer ctx.deinit();

        const result = try chain.handle(&ctx);
        switch (result) {
            .outcome => |outcome| switch (outcome) {
                .proceed => {},
                .short_circuit => |response| {
                    var mutable = response;
                    defer freeResponse(gpa, &mutable);
                    return error.UnexpectedShortCircuit;
                },
                else => return error.UnexpectedOutcome,
            },
            .failure => return error.UnexpectedStageError,
        }

        const promoted = ctx.token orelse return error.TokenNotPromoted;
        try std_ct.testing.expectEqualStrings("vip", promoted.group);
        const allowed = promoted.allowed_models orelse return error.MissingAllowedModels;
        try std_ct.testing.expectEqualStrings("gpt-4*", allowed[0]);
    }
};
test {
    std.testing.refAllDecls(test_gate_tests_gate);
}

// ---- 同文件测试，来源于 gate/tests/quota_prehold.zig ----
const test_gate_tests_quota_prehold = struct {
    // `gateway_gate` 预扣回归测试 —— 账本支撑的 `QuotaGate`。
    //
    // 钉住预扣接线（`QuotaGate` + ledger + 后续闸门拒绝时 `GateChain` 释放）：
    //
    // 1. `quota_concurrent_overdraft_only_one_passes` —— 同一 token 上 N 个请求，余额
    //    只够一个请求的估算成本：恰好一个通过 `QuotaGate`，其余得到
    //    `Rejection.insufficient_quota` 并观察到已被抽干的账本余额。检查顺序执行
    //    （原子性在账本锁内，顺序重读账本是对并发情形的忠实代理）。
    // 2. `quota_hold_released_when_later_gate_rejects` —— `QuotaGate` 后面跟一个永远
    //    拒绝的闸门：拒绝后账本余额必须完全恢复（available == 原始值），即预扣不滞留。
    //
    // （`tests/quota_prehold.rs` 的逐项平移。）

    const std_ct = @import("std");

    const gateway_core_ct = @import("gateway_core");

    const gateway_metering = @import("gateway_metering");

    const gateway_pipeline_ct = @import("gateway_pipeline");

    const records_ct = gateway_core_ct.records;

    const gate = @import("root.zig");

    // ---------------------------------------------------------------------------
    // 辅助函数（与 tests/gate.zig 的惯用法一致）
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

    fn bearerHeader(arena: Allocator, key: []const u8) ![]const gateway_pipeline_ct.Header {
        const headers = try arena.alloc(gateway_pipeline_ct.Header, 1);
        headers[0] = .{
            .name = "authorization",
            .value = try std_ct.fmt.allocPrint(arena, "Bearer {s}", .{key}),
        };
        return headers;
    }

    fn makeCtx(gpa: Allocator, request_meta: gateway_pipeline_ct.RequestMeta) gate.GateCtx {
        return gate.GateCtx.init(gpa, request_meta);
    }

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

    fn quotaCtx(gpa: Allocator, arena: Allocator, raw: []const u8, user_key: []const u8) !gate.GateCtx {
        var snapshot = gate.TokenSnapshot.init(gpa);
        defer snapshot.deinit();
        const hash = gate.sha256(raw);
        try snapshot.upsert(hash, gate.TokenEntry.init(try tokenRecord(gpa, "tok-1", user_key, null), null));
        return ctxWithToken(gpa, arena, raw, user_key, &snapshot);
    }

    // ---------------------------------------------------------------------------
    // 2. 后续闸门拒绝时释放预扣
    // ---------------------------------------------------------------------------

    // 永远拒绝的闸门，用来做链里的后续闸门。
    const AlwaysReject = struct {
        pub fn name(_: *AlwaysReject) []const u8 {
            return "always_reject";
        }

        pub fn check(_: *AlwaysReject, _: *gate.GateCtx) anyerror!?gate.Rejection {
            return .rate_limited;
        }
    };

    // `QuotaGate` 预扣估算成本，随后 `AlwaysReject` 拒绝：链必须通过共享账本释放预扣，
    // 使余额完全恢复。
    test "后续闸门拒绝时释放 QuotaGate 预扣" {
        const gpa = std_ct.testing.allocator;
        const raw = "sk-chain-1";
        const hash = gate.sha256(raw);
        const cost: i64 = 3840; // 向上取整(15_000_000 * 256 / 1_000_000)

        const tokens = try gate.snapshot.SharedSnapshot(gate.TokenSnapshot).init(gpa, gate.TokenSnapshot.init(gpa));
        defer tokens.deinit();
        const tokens_lease = tokens.acquire();
        defer tokens_lease.release();
        try tokens_lease.value.upsert(
            hash,
            gate.TokenEntry.init(try tokenRecord(gpa, "1", "u1", "default"), null),
        );

        const users = try gate.snapshot.SharedSnapshot(gate.UserSnapshot).init(gpa, gate.UserSnapshot.init(gpa));
        defer users.deinit();
        const users_lease = users.acquire();
        defer users_lease.release();
        try users_lease.value.upsert(try userRecord(gpa, "u1", "default", true));

        const pricing = try gate.snapshot.SharedSnapshot(gate.PricingSnapshot).init(gpa, gate.PricingSnapshot.init(gpa));
        defer pricing.deinit();
        const pricing_lease = pricing.acquire();
        defer pricing_lease.release();
        try pricing_lease.value.upsert(
            try gpa.dupe(u8, "gpt-4o"),
            try gpa.dupe(u8, "default"),
            .{ .input_per_m = 0.0, .output_per_m = 15_000_000.0, .cache_per_m = 0.0 },
        );

        const quotas = try gate.snapshot.SharedSnapshot(gate.QuotaSnapshot).init(gpa, gate.QuotaSnapshot.init(gpa));
        defer quotas.deinit();
        const quotas_lease = quotas.acquire();
        defer quotas_lease.release();
        try quotas_lease.value.upsert(try gpa.dupe(u8, "1"), cost);

        const ip_policy = try gate.snapshot.SharedSnapshot(gate.IpPolicy).init(gpa, gate.IpPolicy.allowsEveryone());
        defer ip_policy.deinit();

        // 一个账本，`QuotaGate`（取预扣）与链（后续闸门拒绝时释放）共用。
        var ledger = gateway_metering.ledger.MemoryLedger.init(gpa);
        defer ledger.deinit();
        ledger.setBalance("u1", "1", cost);
        const ledger_port = gateway_core_ct.Ledger.from(gateway_metering.ledger.MemoryLedger, &ledger);

        var auth_gate = gate.AuthGate.init(tokens);
        var state_gate = gate.StateGate.init(users, ip_policy);
        var quota_gate = gate.QuotaGate.init(quotas, pricing, ledger_port);
        var reject_gate = AlwaysReject{};

        var chain = gate.GateChain.init(gpa);
        defer chain.deinit();
        _ = try chain.push(gate.AuthGate, &auth_gate);
        _ = try chain.push(gate.StateGate, &state_gate);
        _ = try chain.push(gate.QuotaGate, &quota_gate);
        _ = try chain.push(AlwaysReject, &reject_gate);
        _ = chain.withLedger(ledger_port);

        var arena = std_ct.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var ctx = try gateway_pipeline_ct.RequestCtx.fromParts(
            gpa,
            "POST",
            "/v1/chat/completions",
            try bearerHeader(arena.allocator(), raw),
            "{\"model\":\"gpt-4o\",\"max_tokens\":256}",
            "10.0.0.5",
        );
        defer ctx.deinit();

        const result = try chain.handle(&ctx);
        switch (result) {
            .outcome => |outcome| switch (outcome) {
                .short_circuit => |response| {
                    const mutable = response;
                    defer {
                        gpa.free(mutable.body.bytes);
                        gpa.free(mutable.headers);
                    }
                    try std_ct.testing.expectEqual(@as(u16, 429), response.status);
                },
                else => return error.ExpectedShortCircuit,
            },
            .failure => return error.ExpectedShortCircuit,
        }

        try std_ct.testing.expectEqual(cost, ledger.available("u1", "1"));
    }
};
test {
    std.testing.refAllDecls(test_gate_tests_quota_prehold);
}
