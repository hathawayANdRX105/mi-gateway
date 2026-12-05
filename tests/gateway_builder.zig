const std = @import("std");
const assembly = @import("gateway_assembly");
const gateway_core = @import("gateway_core");
const gateway_forward = @import("gateway_forward");
const gateway_pipeline = @import("gateway_pipeline");

const StubEgress = struct {
    pub fn execute(
        _: *StubEgress,
        _: std.mem.Allocator,
        _: []const u8,
        _: []const u8,
        _: []const gateway_pipeline.Header,
        _: []const u8,
        _: *const gateway_core.Timeouts,
    ) anyerror!gateway_forward.egress.ForwardedResponse {
        return error.Unused;
    }
};

test "builder 安装全局 TPM 并让运行时旋钮更新同一预算" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const snapshot = try a.create(assembly.Snapshot);
    snapshot.* = assembly.Snapshot.init(a);
    const proxies = try a.create(assembly.ProxyPool);
    proxies.* = try assembly.ProxyPool.init(a, std.testing.io);
    var egress_stub = StubEgress{};

    const gateway = try a.create(assembly.Gateway);
    gateway.* = try assembly.GatewayBuilder.noBilling(a, .{
        .config = .{ .token_tpm_default = 123 },
        .components = .{
            .io = std.testing.io,
            .proxies = proxies,
            .state = .{
                .dispatch = snapshot,
                .token_snapshot = try assembly.SharedSnapshot(assembly.TokenSnapshot).init(a, assembly.TokenSnapshot.init(a)),
                .user_snapshot = try assembly.SharedSnapshot(assembly.UserSnapshot).init(a, assembly.UserSnapshot.init(a)),
                .grant_snapshot = try assembly.SharedSnapshot(assembly.GrantSnapshot).init(a, assembly.GrantSnapshot.init(a)),
            },
            .egress = assembly.Egress.from(StubEgress, &egress_stub),
        },
    }).build();

    try std.testing.expectEqual(@as(u64, 123), gateway.knobs.tokenTpmDefault());
    try std.testing.expectEqual(@as(u64, 123), gateway.knobs.token_budget.globalDefault());
    gateway.knobs.setTokenTpmDefault(456);
    try std.testing.expectEqual(@as(u64, 456), gateway.knobs.tokenTpmDefault());
    try std.testing.expectEqual(@as(u64, 456), gateway.knobs.token_budget.globalDefault());
}

test "builder 默认链只保留门禁、转发和协议桥" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const snapshot = try a.create(assembly.Snapshot);
    snapshot.* = assembly.Snapshot.init(a);
    const proxies = try a.create(assembly.ProxyPool);
    proxies.* = try assembly.ProxyPool.init(a, std.testing.io);
    var egress_stub = StubEgress{};

    const gateway = try a.create(assembly.Gateway);
    gateway.* = try assembly.GatewayBuilder.noBilling(a, .{
        .config = .{},
        .components = .{
            .io = std.testing.io,
            .proxies = proxies,
            .state = .{
                .dispatch = snapshot,
                .token_snapshot = try assembly.SharedSnapshot(assembly.TokenSnapshot).init(a, assembly.TokenSnapshot.init(a)),
                .user_snapshot = try assembly.SharedSnapshot(assembly.UserSnapshot).init(a, assembly.UserSnapshot.init(a)),
                .grant_snapshot = try assembly.SharedSnapshot(assembly.GrantSnapshot).init(a, assembly.GrantSnapshot.init(a)),
            },
            .egress = assembly.Egress.from(StubEgress, &egress_stub),
        },
    }).build();

    try std.testing.expectEqual(@as(usize, 3), gateway.pipeline.len());
    try std.testing.expectEqualStrings("forward", gateway.pipeline.stages.items[1].name());
    try std.testing.expectEqualStrings("protocol-bridge", gateway.pipeline.stages.items[2].name());
}
