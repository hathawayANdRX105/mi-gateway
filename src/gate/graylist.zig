//! `graylist` — 闸门 6：连续失败封禁（暴力破解防护）。
//!
//! Rust 用 `DashMap` + `Instant`；Zig 侧用 [`gateway_core.gate.SpinLock`] 保护两张
//! 表，单调时钟纳秒表达 `Instant`。

const std = @import("std");
const Allocator = std.mem.Allocator;

const gateway_core = @import("gateway_core");

const auth = @import("auth.zig");
const chain = @import("chain.zig");
const GateCtx = chain.GateCtx;
const Rejection = @import("error.zig").Rejection;
const snapshot = @import("snapshot.zig");

/// 连续失败计入封禁的阈值。
pub const fail_streak_threshold: u32 = 5;
/// 单次封禁时长（纳秒；Rust `Duration::from_secs(60)`）。
pub const block_duration: i128 = 60 * std.time.ns_per_s;
/// 失败计数窗口（窗口内没有新失败则 streak 重置；Rust `Duration::from_secs(300)`）。
pub const streak_window: i128 = 300 * std.time.ns_per_s;

/// 每个 key 一条失败计数 + 一个临时封禁截止时间。
pub const FailEntry = struct {
    streak: u32,
    /// streak 的起点；窗口内没有失败则重置。
    window_start_ns: i128,
};

/// 灰名单状态：两张表的内部可变性由自旋锁提供（`DashMap` 的对应物）。
pub const GrayListState = struct {
    allocator: Allocator,
    fail_lock: gateway_core.gate.SpinLock = .{},
    blocked_lock: gateway_core.gate.SpinLock = .{},
    /// 失败计数 + 首个失败时间
    fail_count: std.AutoHashMapUnmanaged([32]u8, FailEntry) = .empty,
    /// key 当前是否被封禁
    blocked_until: std.AutoHashMapUnmanaged([32]u8, i128) = .empty,

    pub fn init(allocator: Allocator) GrayListState {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *GrayListState) void {
        self.fail_count.deinit(self.allocator);
        self.blocked_until.deinit(self.allocator);
        self.fail_count = .empty;
        self.blocked_until = .empty;
    }

    /// key 的封禁截止时间（单调时钟纳秒）；未封禁 → null。
    pub fn blockedUntil(self: *GrayListState, hash: [32]u8) ?i128 {
        self.blocked_lock.lock();
        defer self.blocked_lock.unlock();
        return self.blocked_until.get(hash);
    }

    /// key 当前是否处于封禁期。
    pub fn isBlocked(self: *GrayListState, hash: [32]u8) bool {
        const until = self.blockedUntil(hash) orelse return false;
        return snapshot.monotonicNanos() < until;
    }

    /// 当前失败 streak（未记录 → null）。
    pub fn failStreak(self: *GrayListState, hash: [32]u8) ?u32 {
        self.fail_lock.lock();
        defer self.fail_lock.unlock();
        const entry = self.fail_count.get(hash) orelse return null;
        return entry.streak;
    }

    /// 记录一次尝试结果。
    ///
    /// 成功：重置 streak（并解除封禁）。
    /// 失败：streak +1；达到阈值则把 key 封禁 `BLOCK_DURATION`。
    pub fn record(self: *GrayListState, hash: [32]u8, success: bool) Allocator.Error!void {
        if (success) {
            self.fail_lock.lock();
            _ = self.fail_count.remove(hash);
            self.fail_lock.unlock();

            self.blocked_lock.lock();
            _ = self.blocked_until.remove(hash);
            self.blocked_lock.unlock();
            return;
        }

        const now = snapshot.monotonicNanos();
        var banned = false;

        {
            self.fail_lock.lock();
            defer self.fail_lock.unlock();

            const gop = try self.fail_count.getOrPut(self.allocator, hash);
            if (!gop.found_existing) {
                gop.value_ptr.* = .{ .streak = 0, .window_start_ns = now };
            }

            if (now - gop.value_ptr.window_start_ns > streak_window) {
                gop.value_ptr.streak = 0;
                gop.value_ptr.window_start_ns = now;
            }

            gop.value_ptr.streak = gop.value_ptr.streak +| 1;
            if (gop.value_ptr.streak >= fail_streak_threshold) {
                gop.value_ptr.streak = 0;
                banned = true;
            }
        }

        if (banned) {
            std.log.scoped(.gateway_gate).warn(
                "graylist: key banned after {d} failures",
                .{fail_streak_threshold},
            );
            self.blocked_lock.lock();
            defer self.blocked_lock.unlock();
            try self.blocked_until.put(self.allocator, hash, now + block_duration);
        }
    }
};

pub const GrayListStateHandle = *snapshot.SharedSnapshot(GrayListState);

pub const GrayListGate = struct {
    state: GrayListStateHandle,

    pub fn init(state: GrayListStateHandle) GrayListGate {
        return .{ .state = state };
    }

    pub fn name(self: *GrayListGate) []const u8 {
        _ = self;
        return "graylist";
    }

    /// 记录一次尝试结果。当前工作区没有调用点：闸门自身只读封禁集合（见
    /// [`check`]），想做 streak 追踪的消费方从自己的完成路径驱动它（状态可通过
    /// `Gateway.graylist` 触达）。
    pub fn record(self: *GrayListGate, hash: [32]u8, success: bool) Allocator.Error!void {
        const lease = self.state.acquire();
        defer lease.release();
        try lease.value.record(hash, success);
    }

    /// 当前封禁集合查询（测试 / 观测用）。
    pub fn blockedUntil(self: *GrayListGate, hash: [32]u8) ?i128 {
        const lease = self.state.acquire();
        defer lease.release();
        return lease.value.blockedUntil(hash);
    }

    pub fn check(self: *GrayListGate, gate_ctx: *GateCtx) anyerror!?Rejection {
        // token 已过 auth 闸门时用它的哈希；否则现算明文 key；两者都没有 = 放行。
        const hash = if (gate_ctx.token) |token|
            token.id_hash
        else if (gate_ctx.raw_key) |raw|
            auth.sha256(raw)
        else
            return null;

        const lease = self.state.acquire();
        defer lease.release();
        if (lease.value.isBlocked(hash)) return .graylisted;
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

    const gateway_core_ct = @import("gateway_core");

    const gateway_metering = @import("gateway_metering");

    const gateway_pipeline = @import("gateway_pipeline");

    const records = gateway_core_ct.records;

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
    // 6. graylist —— 连续失败后封禁
    // ---------------------------------------------------------------------------

    test "GrayListGate 连续失败达到阈值后封禁" {
        const gpa = std_ct.testing.allocator;
        const state = try gate.snapshot.SharedSnapshot(gate.GrayListState).init(gpa, gate.GrayListState.init(gpa));
        defer state.deinit();
        var gray_gate = gate.GrayListGate.init(state);
        const hash: [32]u8 = @splat(7);

        var attempt: u32 = 0;
        while (attempt < gate.fail_streak_threshold) : (attempt += 1) {
            try gray_gate.record(hash, false);
        }
        try std_ct.testing.expect(gray_gate.blockedUntil(hash) != null);

        var arena = std_ct.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var ctx = makeCtx(gpa, try makeMeta(arena.allocator(), &.{}, "{}"));
        defer ctx.deinit();
        ctx.token = .{
            .id = try gpa.dupe(u8, "tok-1"),
            .user_key = try gpa.dupe(u8, "user-test"),
            .user_id = 1,
            .id_hash = hash,
            .group = try gpa.dupe(u8, "g"),
            .enabled = true,
            .expires_at = null,
            .allowed_models = null,
            .auth_version = 1,
        };
        const rejection = (try gray_gate.check(&ctx)) orelse return error.ExpectedRejection;
        try std_ct.testing.expect(rejection == .graylisted);

        try gray_gate.record(hash, true);
        try std_ct.testing.expect(gray_gate.blockedUntil(hash) == null);
    }
};
test {
    std.testing.refAllDecls(test_gate_tests_gate);
}
