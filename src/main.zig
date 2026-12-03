const std = @import("std");
const http_serve = @import("http_serve");

const gateway_host = @import("gateway_host");

/// gateway —— 独立数据面进程入口。
///
/// 管理面目录与结算通过控制面 HTTP API 获取；本入口只加载配置、装配
/// gateway runtime 并绑定数据面 listener。
///
/// 启动顺序：配置 → 控制面目录快照 → 装配 → 重载线程 → 监听。
/// 初次目录读取失败会阻止启动，避免空目录网关静默服务。
pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const cfg = gateway_host.Config.load(a, init.minimal.environ, args);

    var buf: [8192]u8 = undefined;
    var w: std.Io.File.Writer = .init(.stdout(), init.io, &buf);
    const out = &w.interface;

    switch (cfg.command()) {
        .serve => try serve(init.io, cfg, out),
        .check => {
            try gateway_host.check(init.io, cfg, out);
            try out.print("check ok\n", .{});
        },
        .routes => {
            // 数据面只服务一个范围；`gateway_pipeline.router` 中的
            // 守卫决定哪些请求进入准入流程。
            try out.print("GET  /healthz\n", .{});
            try out.print("ANY  /v1\n", .{});
            try out.print("ANY  /v1/*\n", .{});
            try out.print("ANY  /v1beta*\n", .{});
        },
    }

    try out.flush();
}

fn serve(
    io: std.Io,
    cfg: gateway_host.Config,
    out: *std.Io.Writer,
) !void {
    var runtime = try gateway_host.Runtime.init(io, cfg, out);
    defer runtime.deinit();

    const gateway = runtime.gateway;
    var handler = gateway_host.GatewayHandler{ .gateway = gateway };

    {
        const snapshot_lease = gateway.dispatcher.acquireSnapshot() orelse return error.SnapshotNotReady;
        defer snapshot_lease.release();
        try out.print("gateway serve {s} (catalog channels={d})\n", .{
            cfg.listen,
            snapshot_lease.value.channelCount(),
        });
    }
    try out.flush();

    try runtime.startReload();
    try http_serve.run(cfg.arena, io, .{
        .listen = cfg.listen,
        // LLM 提示词可能很大；这是进程的内存防护，不是策略旋钮。
        .max_body_bytes = cfg.max_request_bytes,
        .handler = http_serve.Handler.from(gateway_host.GatewayHandler, &handler),
    });
}
