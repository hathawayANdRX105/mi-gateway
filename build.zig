const std = @import("std");

// mi-gateway —— 独立 LLM 中继数据面。
//
// 无数据库、无管理面：目录经控制面 HTTP 拉取（GATEWAY_CONTROL_URL），
// 用量经同一通道回传。import 图即分层策略：
//
//   main -> gateway_host, http_serve
//   gateway_host -> gateway_assembly, gateway_control_wire, http_serve
//   gateway_assembly -> core, cache, security, metering, pipeline,
//                       gate, dispatch, protocol_bridge, forward, proxy
//   gateway_forward  -> core, pipeline, dispatch, gate, metering,
//                       protocol_bridge
//   gateway_dispatch -> core, pipeline, gate, cache, metering
//   gateway_gate     -> core, pipeline, metering
//   gateway_protocol_bridge -> core, pipeline
//   gateway_metering / gateway_pipeline / gateway_cache
//                     / gateway_security / gateway_proxy -> core 或 std
//   gateway_control_wire -> core
//   core -> std only
//
// `imports` 是某层引用另一层的唯一途径，因此非法边是编译错误。
// 管理面仓不得被本仓任何模块 import：两端只通过
// /api/gateway/catalog + /api/gateway/usage 的 HTTP 契约相连。

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // 纯传输 HTTP 栈由 mi-http 提供；本仓不再持有 src/http。
    const mi_http_dep = b.dependency("mi_http", .{ .target = target, .optimize = optimize });
    const http_serve = mi_http_dep.module("http_serve");

    const gateway_core = b.addModule("gateway_core", .{
        .root_source_file = b.path("src/core/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    // 进程间控制面契约：管理面导出目录、数据面回传用量。
    const gateway_control_wire = b.addModule("gateway_control_wire", .{
        .root_source_file = b.path("src/host/control_wire.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "gateway_core", .module = gateway_core }},
    });
    const gateway_cache = b.addModule("gateway_cache", .{
        .root_source_file = b.path("src/cache/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const gateway_security = b.addModule("gateway_security", .{
        .root_source_file = b.path("src/security/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const gateway_proxy = b.addModule("gateway_proxy", .{
        .root_source_file = b.path("src/proxy/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gateway_core", .module = gateway_core },
        },
    });
    const gateway_metering = b.addModule("gateway_metering", .{
        .root_source_file = b.path("src/metering/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "gateway_core", .module = gateway_core }},
    });
    const gateway_pipeline = b.addModule("gateway_pipeline", .{
        .root_source_file = b.path("src/pipeline/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "gateway_core", .module = gateway_core }},
    });
    const gateway_gate = b.addModule("gateway_gate", .{
        .root_source_file = b.path("src/gate/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gateway_core", .module = gateway_core },
            .{ .name = "gateway_pipeline", .module = gateway_pipeline },
            .{ .name = "gateway_metering", .module = gateway_metering },
        },
    });
    const gateway_dispatch = b.addModule("gateway_dispatch", .{
        .root_source_file = b.path("src/dispatch/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gateway_core", .module = gateway_core },
            .{ .name = "gateway_pipeline", .module = gateway_pipeline },
            .{ .name = "gateway_gate", .module = gateway_gate },
            .{ .name = "gateway_cache", .module = gateway_cache },
            .{ .name = "gateway_metering", .module = gateway_metering },
        },
    });
    const gateway_protocol_bridge = b.addModule("gateway_protocol_bridge", .{
        .root_source_file = b.path("src/protocol-bridge/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gateway_core", .module = gateway_core },
            .{ .name = "gateway_pipeline", .module = gateway_pipeline },
        },
    });
    const gateway_forward = b.addModule("gateway_forward", .{
        .root_source_file = b.path("src/forward/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gateway_core", .module = gateway_core },
            .{ .name = "gateway_pipeline", .module = gateway_pipeline },
            .{ .name = "gateway_dispatch", .module = gateway_dispatch },
            .{ .name = "gateway_gate", .module = gateway_gate },
            .{ .name = "gateway_metering", .module = gateway_metering },
            .{ .name = "gateway_protocol_bridge", .module = gateway_protocol_bridge },
        },
    });

    // 装配层：进程使用的聚合模块。它引用所有引擎；
    // 没有任何模块反向引用它。
    const gateway_assembly = b.addModule("gateway_assembly", .{
        .root_source_file = b.path("src/assembly/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gateway_core", .module = gateway_core },
            .{ .name = "gateway_cache", .module = gateway_cache },
            .{ .name = "gateway_security", .module = gateway_security },
            .{ .name = "gateway_metering", .module = gateway_metering },
            .{ .name = "gateway_pipeline", .module = gateway_pipeline },
            .{ .name = "gateway_gate", .module = gateway_gate },
            .{ .name = "gateway_dispatch", .module = gateway_dispatch },
            .{ .name = "gateway_protocol_bridge", .module = gateway_protocol_bridge },
            .{ .name = "gateway_forward", .module = gateway_forward },
            .{ .name = "gateway_proxy", .module = gateway_proxy },
        },
    });

    const gateway_host = b.addModule("gateway_host", .{
        .root_source_file = b.path("src/host/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gateway_assembly", .module = gateway_assembly },
            .{ .name = "gateway_control_wire", .module = gateway_control_wire },
            .{ .name = "http_serve", .module = http_serve },
        },
    });

    // ── 进程形态：独立数据面 ──────────────────────────────────────────
    const root_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gateway_host", .module = gateway_host },
            .{ .name = "http_serve", .module = http_serve },
        },
    });
    const exe = b.addExecutable(.{ .name = "mi-gateway", .root_module = root_mod });
    b.installArtifact(exe);

    const run_exe = b.addRunArtifact(exe);
    run_exe.addPassthruArgs();
    const run_step = b.step("run", "Run mi-gateway (standalone data plane)");
    run_step.dependOn(&run_exe.step);

    // ── 测试 ────────────────────────────────────────────────────────
    var test_step = b.step("test", "Run unit tests");

    const forward_stage_tests = b.createModule(.{
        .root_source_file = b.path("tests/forward_stage.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "gateway_core", .module = gateway_core },
            .{ .name = "gateway_dispatch", .module = gateway_dispatch },
            .{ .name = "gateway_gate", .module = gateway_gate },
            .{ .name = "gateway_pipeline", .module = gateway_pipeline },
            .{ .name = "gateway_protocol_bridge", .module = gateway_protocol_bridge },
            .{ .name = "gateway_forward", .module = gateway_forward },
        },
    });
    const forward_stage_test = b.addTest(.{ .root_module = forward_stage_tests });
    test_step.dependOn(&b.addRunArtifact(forward_stage_test).step);

    const gateway_builder_tests = b.createModule(.{
        .root_source_file = b.path("tests/gateway_builder.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "gateway_assembly", .module = gateway_assembly },
            .{ .name = "gateway_core", .module = gateway_core },
            .{ .name = "gateway_pipeline", .module = gateway_pipeline },
            .{ .name = "gateway_forward", .module = gateway_forward },
        },
    });
    const gateway_builder_test = b.addTest(.{ .root_module = gateway_builder_tests });
    test_step.dependOn(&b.addRunArtifact(gateway_builder_test).step);

    // 契约 golden fixture：与管理面仓 tests/fixtures/ 里的同一份文件
    // 冻结 GET /api/gateway/catalog 的响应形状，任一端改契约需双端同步。
    const catalog_wire_contract = b.createModule(.{
        .root_source_file = b.path("tests/catalog_wire_contract.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "gateway_control_wire", .module = gateway_control_wire },
        },
    });
    const catalog_wire_test = b.addTest(.{ .root_module = catalog_wire_contract });
    test_step.dependOn(&b.addRunArtifact(catalog_wire_test).step);

    for ([_]*std.Build.Module{
        gateway_core,            gateway_control_wire, gateway_metering,
        gateway_pipeline,        gateway_gate,         gateway_dispatch,
        gateway_protocol_bridge, gateway_forward,      gateway_cache,
        gateway_security,        gateway_proxy,        gateway_assembly,
        gateway_host,            http_serve,
    }) |m| {
        const t = b.addTest(.{ .root_module = m });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }
}
