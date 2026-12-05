//! `quota` — 闸门 3：账户余额与估算成本（预扣语义）。

const std = @import("std");

const gateway_core = @import("gateway_core");

const chain = @import("chain.zig");
const GateCtx = chain.GateCtx;
const Rejection = @import("error.zig").Rejection;
const snapshot = @import("snapshot.zig");

/// 由输出 token 上限估算成本 —— 定义在注入面 [`gateway_core.gate`] 的 `PriceRow`
/// 旁边，这里重导出，使 `gateway_gate.quota.estimate_cost` 路径继续可解析。
pub const estimateMaxOutputCost = gateway_core.gate.estimateMaxOutputCost;

pub const QuotaGate = struct {
    quotas: snapshot.QuotaSnapshotHandle,
    pricing: snapshot.PricingSnapshotHandle,
    /// 准入账本：准入时预扣估算成本，使并发请求不能都看到同一个 `remaining` 而透
    /// 支余额。
    ledger: gateway_core.Ledger,
    groups: ?snapshot.GroupSnapshotHandle = null,

    pub fn init(
        quotas: snapshot.QuotaSnapshotHandle,
        pricing: snapshot.PricingSnapshotHandle,
        ledger: gateway_core.Ledger,
    ) QuotaGate {
        return .{ .quotas = quotas, .pricing = pricing, .ledger = ledger };
    }
    pub fn withGroups(self: *QuotaGate, groups: snapshot.GroupSnapshotHandle) *QuotaGate {
        self.groups = groups;
        return self;
    }

    pub fn name(self: *QuotaGate) []const u8 {
        _ = self;
        return "quota";
    }

    pub fn check(self: *QuotaGate, gate_ctx: *GateCtx) anyerror!?Rejection {
        // 0. 请求体尚未解析时先解析 model + max_tokens，再取 token 与模型名。
        if (try gate_ctx.ensureModelParsed()) |rejection| return rejection;
        const found = switch (gate_ctx.modelAndToken()) {
            .failure => |rejection| return rejection,
            .value => |value| value,
        };
        const token = found.token;

        // 1. 按 token 身份键查余额；键是 TokenInfo.id == meta.key 的 UUID 字符串。
        const quotas_lease = self.quotas.acquire();
        defer quotas_lease.release();
        const remaining = quotas_lease.value.remaining(token.id);
        if (remaining <= 0) {
            return .{ .insufficient_quota = .{ .remaining = remaining, .cost = 0 } };
        }

        // 2. 估算成本。
        // 注意：这里的回退桶名是**计价回退桶**，不是“默认分组”：
        // `PricingSnapshot.lookup` 在 `(model, group)` 行缺失时依次回退到
        // `pricing_baseline_group` 与 `pricing_wildcard_group`，所以重命名默认分组
        // 不影响这次查询。
        const max_tokens = gate_ctx.requested_max_tokens orelse 4096;
        const group = gate_ctx.group orelse gateway_core.gate.pricing_baseline_group;
        const pricing_lease = self.pricing.acquire();
        defer pricing_lease.release();
        // 命中权益时用商品价目行与它自己的倍率；否则走分组价目 + 组倍率。
        var cost: i64 = if (gate_ctx.grant_price) |price|
            estimateMaxOutputCost(&price, max_tokens)
        else if (pricing_lease.value.lookup(found.model, group)) |price|
            estimateMaxOutputCost(&price, max_tokens)
        else
            0;
        if (gate_ctx.grant_key != null) {
            const ratio = gate_ctx.grant_multiplier;
            if (ratio != 1.0) cost = @intFromFloat(@ceil(@as(f64, @floatFromInt(cost)) * ratio));
        } else if (self.groups) |groups| {
            const lease = groups.acquire();
            defer lease.release();
            const ratio = lease.value.multiplier(token.group);
            if (ratio != 1.0) cost = @intFromFloat(@ceil(@as(f64, @floatFromInt(cost)) * ratio));
        }

        // 余额 < 成本 → 拒绝（快速过滤；下面的预扣才是权威判定）。
        if (remaining < cost) {
            return .{ .insufficient_quota = .{ .remaining = remaining, .cost = cost } };
        }

        // 原子地预留估算成本：上面的快照读取只是快速过滤 —— 并发请求可以都看到
        // 同一个 `remaining`。prehold 在账本锁内扣减，因此第一个预扣成功、其余请求
        // 看到已被抽干的余额（这正是并发透支漏洞的封口）。
        const hold = switch (self.ledger.prehold(token.user_key, token.id, cost)) {
            .hold => |value| value,
            .insufficient => |insufficient| return .{
                .insufficient_quota = .{ .remaining = insufficient.have, .cost = insufficient.need },
            },
        };

        // 只有预扣成功才替换 ctx；后续闸门拒绝时由 GateChain 归还。
        if (gate_ctx.hold) |*previous| {
            self.ledger.release(previous);
            previous.deinit(gate_ctx.allocator);
        }
        gate_ctx.estimated_cost = cost;
        gate_ctx.hold = hold;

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

    const Allocator = std_ct.mem.Allocator;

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
    // 3. quota —— 余额不足拒绝 + 计价回退
    // ---------------------------------------------------------------------------

    test "QuotaGate 余额不足时返回 insufficient_quota" {
        const gpa = std_ct.testing.allocator;

        const pricing = try gate.snapshot.SharedSnapshot(gate.PricingSnapshot).init(gpa, gate.PricingSnapshot.init(gpa));
        defer pricing.deinit();
        const pricing_lease = pricing.acquire();
        defer pricing_lease.release();
        try pricing_lease.value.upsert(
            try gpa.dupe(u8, "gpt-4o"),
            try gpa.dupe(u8, "default"),
            .{ .input_per_m = 5_000_000.0, .output_per_m = 15_000_000.0, .cache_per_m = 0.0 },
        );

        const quotas = try gate.snapshot.SharedSnapshot(gate.QuotaSnapshot).init(gpa, gate.QuotaSnapshot.init(gpa));
        defer quotas.deinit();
        // 键必须是 token.id（"tok-1"）：历史上写成 "tok-q"，导致 remaining 恒为 0，
        // 第 1 步就以 cost:0 短路，永远到不了估算路径。这里给 5_000：>0 通过第 1 步，
        // < 估算 15_360 触发第 3 步，真正钉住 estimate_cost 的值。
        const quotas_lease = quotas.acquire();
        defer quotas_lease.release();
        try quotas_lease.value.upsert(try gpa.dupe(u8, "tok-1"), 5_000);

        var ledger = gateway_metering.ledger.MemoryLedger.init(gpa);
        defer ledger.deinit();
        ledger.setBalance("user-test", "tok-1", 5_000);

        var quota_gate = gate.QuotaGate.init(quotas, pricing, gateway_core_ct.Ledger.from(gateway_metering.ledger.MemoryLedger, &ledger));

        var arena = std_ct.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var ctx = makeCtx(gpa, try makeMeta(arena.allocator(), &.{}, "{}"));
        defer ctx.deinit();
        ctx.token = .{
            .id = try gpa.dupe(u8, "tok-1"),
            .user_key = try gpa.dupe(u8, "user-test"),
            .user_id = 1,
            .id_hash = @splat(0),
            .group = try gpa.dupe(u8, "default"),
            .enabled = true,
            .expires_at = null,
            .allowed_models = null,
            .auth_version = 1,
        };
        ctx.user_key = try gpa.dupe(u8, "u");
        ctx.user = .{
            .id = 1,
            .enabled = true,
            .group = try gpa.dupe(u8, "default"),
            .auth_version = 1,
        };
        ctx.requested_model = try gpa.dupe(u8, "gpt-4o");
        ctx.requested_max_tokens = 1024;

        // 15_000_000 * 1024 / 1_000_000 = 15_360 → 向上取整 = 15_360
        const rejection = (try quota_gate.check(&ctx)) orelse return error.ExpectedRejection;
        try std_ct.testing.expect(rejection == .insufficient_quota);
        try std_ct.testing.expectEqual(@as(i64, 15_360), rejection.insufficient_quota.cost);
    }
};
test {
    std.testing.refAllDecls(test_gate_tests_gate);
}

// ---- 同文件测试，来源于 gate/tests/quota_estimate_unit.zig ----
const test_gate_tests_quota_estimate_unit = struct {
    // 单位契约回归测试：`estimate_cost_ct` 必须与 `gateway_metering.pricing.price_of`
    // 记同一本账（1 内部单位 = $`1/500_000`）。缺陷复现：旧代码的 `as i64` 截断与
    // `* 1_000_000` 缩放让估算恒为 0，生产里 “balance < estimate → 402” 从未生效。
    //
    // （`tests/quota_estimate_unit.rs` 的逐项平移。）

    const std_ct = @import("std");

    const gate = @import("root.zig");

    const PriceRow = gate.snapshot.PriceRow;

    test "gpt-4o 在 4096 max_tokens 下的成本估算符合单位契约" {
        // gpt-4o 输出 $15/M -> 15 * 500_000 = 7_500_000 内部单位/M
        // max_tokens=4096 -> 7_500_000 * 4096 / 1_000_000 = 30_720 内部单位
        const price = PriceRow{
            .input_per_m = 0.0,
            .output_per_m = 7_500_000.0,
            .cache_per_m = 0.0,
        };
        const cost = estimateMaxOutputCost(&price, 4096);
        try std_ct.testing.expectEqual(
            @as(i64, 30_720),
            cost,
        );
    }

    test "小 max_tokens 的成本估算不为零" {
        // 小的 max_tokens 不能被截断为 0（旧 `as i64` 把 1 token 变成 0）
        const price = PriceRow{
            .input_per_m = 0.0,
            .output_per_m = 7_500_000.0,
            .cache_per_m = 0.0,
        };
        // 1 token → 7_500_000 * 1 / 1_000_000 = 7.5 → 向上取整 = 8
        const cost = estimateMaxOutputCost(&price, 1);
        try std_ct.testing.expect(cost >= 1);
    }
};
test {
    std.testing.refAllDecls(test_gate_tests_quota_estimate_unit);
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

    const Allocator = std_ct.mem.Allocator;

    const gateway_core_ct = @import("gateway_core");

    const gateway_metering = @import("gateway_metering");

    const gateway_pipeline = @import("gateway_pipeline");

    const records = gateway_core_ct.records;

    const gate = @import("root.zig");

    // ---------------------------------------------------------------------------
    // 辅助函数（与 tests/gate.zig 的惯用法一致）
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

    fn bearerHeader(arena: Allocator, key: []const u8) ![]const gateway_pipeline.Header {
        const headers = try arena.alloc(gateway_pipeline.Header, 1);
        headers[0] = .{
            .name = "authorization",
            .value = try std_ct.fmt.allocPrint(arena, "Bearer {s}", .{key}),
        };
        return headers;
    }

    fn makeCtx(gpa: Allocator, request_meta: gateway_pipeline.RequestMeta) gate.GateCtx {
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

    fn quotaCtx(gpa: Allocator, arena: Allocator, raw: []const u8, user_key: []const u8) !gate.GateCtx {
        var snapshot_ct = gate.TokenSnapshot.init(gpa);
        defer snapshot_ct.deinit();
        const hash = gate.sha256(raw);
        try snapshot_ct.upsert(hash, gate.TokenEntry.init(try tokenRecord(gpa, "tok-1", user_key, null), null));
        return ctxWithToken(gpa, arena, raw, user_key, &snapshot_ct);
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

    // ---------------------------------------------------------------------------
    // 1. 并发透支回归
    // ---------------------------------------------------------------------------

    // 一个 token，余额恰好够一个请求的估算成本（15_360 =
    // ceil(15_000_000 * 1024 / 1e6)）。对共享账本做五次顺序准入检查：恰好一个通过，
    // 四个以 `Rejection.insufficient_quota` 被拒且 remaining 为已被抽干的余额（0）——
    // 接线前的缺陷让每个请求都看到同样的快照 remaining 并透支。
    test "同一 token 的并发透支仅放行一个请求" {
        const gpa = std_ct.testing.allocator;

        const pricing = try gate.snapshot.SharedSnapshot(gate.PricingSnapshot).init(gpa, gate.PricingSnapshot.init(gpa));
        defer pricing.deinit();
        const pricing_lease = pricing.acquire();
        defer pricing_lease.release();
        try pricing_lease.value.upsert(
            try gpa.dupe(u8, "gpt-4o"),
            try gpa.dupe(u8, "default"),
            .{ .input_per_m = 0.0, .output_per_m = 15_000_000.0, .cache_per_m = 0.0 },
        );

        const cost: i64 = 15_360; // 向上取整(15_000_000 * 1024 / 1_000_000)
        const quotas = try gate.snapshot.SharedSnapshot(gate.QuotaSnapshot).init(gpa, gate.QuotaSnapshot.init(gpa));
        defer quotas.deinit();
        // 快照 remaining 仍然覆盖每个请求（过期的快速过滤）；账本才是权威 —— 只有第一次
        // 预扣能成功。
        const quotas_lease = quotas.acquire();
        defer quotas_lease.release();
        try quotas_lease.value.upsert(try gpa.dupe(u8, "tok-1"), cost);

        var ledger = gateway_metering.ledger.MemoryLedger.init(gpa);
        defer ledger.deinit();
        ledger.setBalance("user-test", "tok-1", cost);
        var quota_gate = gate.QuotaGate.init(quotas, pricing, gateway_core_ct.Ledger.from(gateway_metering.ledger.MemoryLedger, &ledger));

        var arena = std_ct.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();

        var passes: usize = 0;
        var failures: usize = 0;
        var attempt: usize = 0;
        while (attempt < 5) : (attempt += 1) {
            var ctx = try quotaCtx(gpa, arena.allocator(), "sk-tok-1", "user-test");
            defer ctx.deinit();
            ctx.requested_model = try gpa.dupe(u8, "gpt-4o");
            ctx.requested_max_tokens = 1024;

            const rejection = try quota_gate.check(&ctx);
            if (rejection) |reason| {
                if (reason != .insufficient_quota) return error.UnexpectedRejection;
                try std_ct.testing.expectEqual(@as(i64, 0), reason.insufficient_quota.remaining);
                try std_ct.testing.expectEqual(cost, reason.insufficient_quota.cost);
                failures += 1;
            } else {
                passes += 1;
                try std_ct.testing.expectEqual(@as(?i64, cost), ctx.estimated_cost);
                try std_ct.testing.expectEqual(cost, ctx.hold.?.amount);
            }
        }

        try std_ct.testing.expectEqual(@as(usize, 1), passes);
        try std_ct.testing.expectEqual(@as(usize, 4), failures);
        try std_ct.testing.expectEqual(@as(i64, 0), ledger.available("user-test", "tok-1"));
    }
};
test {
    std.testing.refAllDecls(test_gate_tests_quota_prehold);
}
