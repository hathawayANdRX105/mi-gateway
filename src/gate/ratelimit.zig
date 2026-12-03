//! `ratelimit` — 闸门 4：限流（per-key / per-group 的 RPM 滑动窗口）。
//!
//! 算法：每个 `(scope, key)` 一个滑动窗口，按秒分桶；窗口内累计计数达到上限即拒绝。
//! ponytail：单进程内存版，不分片；多实例时改用集中式限流。

const std = @import("std");
const Allocator = std.mem.Allocator;

const gateway_core = @import("gateway_core");

const chain = @import("chain.zig");
const GateCtx = chain.GateCtx;
const TokenInfo = chain.TokenInfo;
const Rejection = @import("error.zig").Rejection;
const snapshot = @import("snapshot.zig");

/// 限流维度。
pub const LimitScope = enum {
    /// 按 token id
    per_key,
    /// 按通道 id（派发后使用）
    per_channel,
    /// 按用户分组
    per_group,
};

const WindowKey = struct {
    scope: LimitScope,
    key: []const u8,
};

const WindowKeyContext = struct {
    pub fn hash(_: WindowKeyContext, window_key: WindowKey) u64 {
        return std.hash.Wyhash.hash(@backingInt(window_key.scope), window_key.key);
    }

    pub fn eql(_: WindowKeyContext, a: WindowKey, b: WindowKey) bool {
        return a.scope == b.scope and std.mem.eql(u8, a.key, b.key);
    }
};

/// 限流器（按秒分桶的滑动窗口）。
///
/// 内部为每个 `(scope, key)` 维护一个 [`SecondWindow`]。限额对被原子地作为**一个**
/// 值发布（见 [`setLimits`]），并发读者绝不会看到从未同时存在的 (max, window)
/// 组合。
pub const RateLimiter = struct {
    allocator: Allocator,
    lock: gateway_core.gate.SpinLock = .{},
    windows: std.HashMapUnmanaged(WindowKey, SecondWindow, WindowKeyContext, std.hash_map.default_max_load_percentage) = .empty,
    /// 打包成 `(max << 32) | window` 的限额对，原子读写。
    limit_state: std.atomic.Value(u64),

    pub fn init(allocator: Allocator, max_requests: u32, window_secs: u32) RateLimiter {
        return .{
            .allocator = allocator,
            .limit_state = std.atomic.Value(u64).init(packLimits(max_requests, window_secs)),
        };
    }

    pub fn deinit(self: *RateLimiter) void {
        var iterator = self.windows.iterator();
        while (iterator.next()) |entry| {
            self.allocator.free(entry.key_ptr.key);
            entry.value_ptr.deinit(self.allocator);
        }
        self.windows.deinit(self.allocator);
    }

    /// 当前生效的限额对。
    pub fn limits(self: *const RateLimiter) struct { max_requests: u32, window_secs: u32 } {
        const bits = self.limit_state.load(.monotonic);
        return .{
            .max_requests = @truncate(bits >> 32),
            .window_secs = @truncate(bits),
        };
    }

    /// 运行时替换限额对；已有的每键窗口保留历史。作为单值发布 —— 读者看不到撕裂
    /// 的组合。
    pub fn setLimits(self: *RateLimiter, max_requests: u32, window_secs: u32) void {
        self.limit_state.store(packLimits(max_requests, window_secs), .monotonic);
    }

    /// 尝试取得一个许可：true = 放行，false = 超限。
    pub fn tryAcquire(self: *RateLimiter, scope: LimitScope, key: []const u8) Allocator.Error!bool {
        const now = nowSecs();
        self.lock.lock();
        defer self.lock.unlock();

        const current = self.limits();

        const owned = try self.allocator.dupe(u8, key);
        const gop = self.windows.getOrPut(self.allocator, .{ .scope = scope, .key = owned }) catch |err| {
            self.allocator.free(owned);
            return err;
        };

        if (gop.found_existing) {
            self.allocator.free(owned);
        } else {
            gop.value_ptr.* = .{};
        }

        return gop.value_ptr.tryAcquire(self.allocator, now, current.max_requests, current.window_secs);
    }
};

fn packLimits(max_requests: u32, window_secs: u32) u64 {
    return (@as(u64, max_requests) << 32) | @as(u64, window_secs);
}

/// 一个 `(scope, key)` 的按秒滑动窗口（不是令牌桶：只计请求数，没有令牌补充速率）。
///
/// 算法：把“当前秒”当作最新桶，回看最近 `window_secs` 秒的桶；累计计数达到
/// `max_requests` 即拒绝。
/// ponytail：`HashMap<秒, 计数>`；每次取用顺带清理过期桶，`O(window_secs)`。
const SecondWindow = struct {
    /// 秒 → 该秒的请求数
    buckets: std.AutoHashMapUnmanaged(u64, u32) = .empty,

    fn deinit(self: *SecondWindow, allocator: Allocator) void {
        self.buckets.deinit(allocator);
    }

    fn tryAcquire(self: *SecondWindow, allocator: Allocator, now: u64, max_requests: u32, window_secs: u32) Allocator.Error!bool {
        // 丢掉早于 `now - window` 的桶（截止那一秒保留）。
        const cutoff = now -| @as(u64, window_secs);
        while (true) {
            var expired: ?u64 = null;
            var iterator = self.buckets.iterator();
            while (iterator.next()) |entry| {
                if (entry.key_ptr.* < cutoff) {
                    expired = entry.key_ptr.*;
                    break;
                }
            }
            const key = expired orelse break;
            _ = self.buckets.remove(key);
        }

        var count: u32 = 0;
        var iterator = self.buckets.iterator();
        while (iterator.next()) |entry| count += entry.value_ptr.*;
        if (count >= max_requests) return false;

        const gop = try self.buckets.getOrPut(allocator, now);
        if (!gop.found_existing) gop.value_ptr.* = 0;
        gop.value_ptr.* += 1;
        return true;
    }
};

fn nowSecs() u64 {
    return @intCast(@divFloor(snapshot.realtimeNanos(), std.time.ns_per_s));
}

pub const RateLimitGate = struct {
    limiter: *RateLimiter,

    pub fn init(limiter: *RateLimiter) RateLimitGate {
        return .{ .limiter = limiter };
    }

    pub fn name(self: *RateLimitGate) []const u8 {
        _ = self;
        return "ratelimit";
    }

    pub fn check(self: *RateLimitGate, gate_ctx: *GateCtx) anyerror!?Rejection {
        const token: *const TokenInfo = if (gate_ctx.token) |*value| value else return .auth_skipped;

        // per-key 限流
        if (!try self.limiter.tryAcquire(.per_key, token.id)) return .rate_limited;

        // 可选：per-group（`user.group` 字符串直接作为键）
        if (gate_ctx.user) |user| {
            if (!try self.limiter.tryAcquire(.per_group, user.group)) return .rate_limited;
        }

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
    // 4. ratelimit —— 滑动窗口
    // ---------------------------------------------------------------------------

    test "滑动窗口达到限额后拒绝请求" {
        const gpa = std_ct.testing.allocator;
        var limiter = gate.RateLimiter.init(gpa, 2, 1); // 2 个请求 / 1 秒
        defer limiter.deinit();

        try std_ct.testing.expect(try limiter.tryAcquire(.per_key, "1"));
        try std_ct.testing.expect(try limiter.tryAcquire(.per_key, "1"));
        try std_ct.testing.expect(!try limiter.tryAcquire(.per_key, "1"));
        try std_ct.testing.expect(try limiter.tryAcquire(.per_key, "2"));
    }

    test "RateLimitGate 超限返回 rate_limited" {
        const gpa = std_ct.testing.allocator;
        var limiter = gate.RateLimiter.init(gpa, 1, 60);
        defer limiter.deinit();
        var rate_gate = gate.RateLimitGate.init(&limiter);

        var arena = std_ct.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var ctx = makeCtx(gpa, try makeMeta(arena.allocator(), &.{}, "{}"));
        defer ctx.deinit();
        ctx.token = .{
            .id = try gpa.dupe(u8, "tok-1"),
            .user_key = try gpa.dupe(u8, "user-test"),
            .user_id = 1,
            .id_hash = @splat(0),
            .group = try gpa.dupe(u8, "g"),
            .enabled = true,
            .expires_at = null,
            .allowed_models = null,
            .auth_version = 1,
        };

        try std_ct.testing.expectEqual(@as(?gate.Rejection, null), try rate_gate.check(&ctx));
        const rejection = (try rate_gate.check(&ctx)) orelse return error.ExpectedRejection;
        try std_ct.testing.expect(rejection == .rate_limited);
    }
};
test {
    std.testing.refAllDecls(test_gate_tests_gate);
}
