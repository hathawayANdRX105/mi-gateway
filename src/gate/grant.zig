//! `grant` — 权益闸门：在组模型闸门之后做覆盖判定。
//!
//! 候选 = 未过期权益（目录只投影存活行）且 Access 命中本次模型 →
//! priority 最高、平级最近发放；命中后若预算耗尽直接返回 402
//! （insufficient_quota），不降级到下一条。
//!
//! 未命中任何候选 = 不拦截，请求继续走原有 Group 路径（新旧双读）。

const std = @import("std");

const gateway_core = @import("gateway_core");

const chain = @import("chain.zig");
const GateCtx = chain.GateCtx;
const Rejection = @import("error.zig").Rejection;
const snapshot = @import("snapshot.zig");

pub const GrantGate = struct {
    grants: snapshot.GrantSnapshotHandle,

    pub fn init(grants: snapshot.GrantSnapshotHandle) GrantGate {
        return .{ .grants = grants };
    }

    pub fn name(self: *GrantGate) []const u8 {
        _ = self;
        return "grant";
    }

    pub fn check(self: *GrantGate, gate_ctx: *GateCtx) anyerror!?Rejection {
        if (try gate_ctx.ensureModelParsed()) |rejection| return rejection;
        const found = switch (gate_ctx.modelAndToken()) {
            .failure => |rejection| return rejection,
            .value => |value| value,
        };

        const user_key = found.token.user_key;
        const lease = self.grants.acquire();
        defer lease.release();

        switch (lease.value.resolve(user_key, found.model)) {
            .found => |grant| {
                // 快照租约释放后 grant.key 可能失效，取得一份所有权。
                gate_ctx.grant_key = try gate_ctx.allocator.dupe(u8, grant.key);
                gate_ctx.grant_price = grant.price;
                gate_ctx.grant_multiplier = grant.multiplier;
                return null;
            },
            // 命中权益但预算耗尽：直接 402，不降级到下一优先级（组合降级属于业务层）。
            .exhausted => return .{ .insufficient_quota = .{ .remaining = 0, .cost = 0 } },
            // 没有任何候选：回落到原有分组路径。
            .none => return null,
        }
    }
};

test "权益闸门命中最高优先级并在预算耗尽时拒绝" {
    const allocator = std.testing.allocator;

    var grants = gateway_core.gate.GrantSnapshot.init(allocator);
    defer grants.deinit();

    const access = try allocator.alloc([]const u8, 1);
    access[0] = try allocator.dupe(u8, "model:claude-*");
    const prices = try allocator.alloc(gateway_core.gate.GrantPrice, 1);
    prices[0] = .{
        .model_pattern = try allocator.dupe(u8, "claude-*"),
        .price = .{ .input_per_m = 100, .output_per_m = 200, .cache_per_m = 0 },
        .multiplier = 1.0,
    };
    const budgets = try allocator.alloc(gateway_core.gate.GrantBudget, 1);
    budgets[0] = .{
        .target = try allocator.dupe(u8, "model:claude-*"),
        .unit = try allocator.dupe(u8, "requests"),
        .period = try allocator.dupe(u8, "monthly"),
        .limit_value = 2,
        .used_value = 0,
    };

    try grants.upsert(try allocator.dupe(u8, "u-1"), .{
        .key = try allocator.dupe(u8, "g-1"),
        .user_key = try allocator.dupe(u8, "u-1"),
        .product_key = try allocator.dupe(u8, "p-1"),
        .priority = 5,
        .granted_at = try allocator.dupe(u8, "2026-12-01T00:00:00Z"),
        .access = access,
        .prices = prices,
        .budgets = budgets,
    });

    const found = grants.resolve("u-1", "claude-3.5");
    switch (found) {
        .found => |grant| {
            try std.testing.expectEqualStrings("g-1", grant.key);
            try std.testing.expect(grant.price != null);
        },
        else => return error.ExpectedFound,
    }

    // 预算耗尽：同一 Access 命中但 used >= limit → exhausted（网关回 402）。
    {
        const lease_items = grants.by_user.getPtr("u-1").?;
        lease_items.items[0].budgets[0].used_value = 2;
        try std.testing.expect(grants.resolve("u-1", "claude-3.5") == .exhausted);
        lease_items.items[0].budgets[0].used_value = 0;
    }

    // 不降级：把这条权益的预算打满，即使存在更低优先级候选也返回 exhausted。
    {
        const items = grants.by_user.getPtr("u-1").?;
        items.items[0].budgets[0].used_value = 2;
        try std.testing.expect(grants.resolve("u-1", "claude-3.5") == .exhausted);

        // 加一条低优先级、无预算的候选：仍然不得被选中（一对一，不降级）。
        const access2 = try allocator.alloc([]const u8, 1);
        access2[0] = try allocator.dupe(u8, "model:claude-*");
        try grants.upsert(try allocator.dupe(u8, "u-1"), .{
            .key = try allocator.dupe(u8, "g-2"),
            .user_key = try allocator.dupe(u8, "u-1"),
            .product_key = try allocator.dupe(u8, "p-2"),
            .priority = 1,
            .granted_at = try allocator.dupe(u8, "2026-12-02T00:00:00Z"),
            .access = access2,
        });
        try std.testing.expect(grants.resolve("u-1", "claude-3.5") == .exhausted);
        items.items[0].budgets[0].used_value = 0;
    }

    // 非 Access 命中的模型 → none（回落分组路径）。
    try std.testing.expect(grants.resolve("u-1", "gpt-4o") == .none);
    // 未知用户 → none。
    try std.testing.expect(grants.resolve("nobody", "claude-3.5") == .none);
}
