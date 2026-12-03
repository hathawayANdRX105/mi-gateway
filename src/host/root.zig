//! 独立 gateway 宿主的公开入口。
//!
//! `gateway_assembly` 仍是唯一 facade；本模块只负责进程侧输入：环境配置、
//! 控制面目录加载、GatewayBuilder 调用和 HTTP 响应投影。

const std = @import("std");

pub const Config = @import("env.zig").Config;
pub const Gateway = @import("gateway_assembly").Gateway;

pub const Runtime = @import("runtime.zig").Runtime;
pub const assemble = @import("runtime.zig").assemble;
pub const check = @import("runtime.zig").check;
pub const control = @import("control_client.zig");
pub const ControlClient = control.Client;
pub const Catalog = control.Catalog;
pub const UsageSink = control.UsageSink;
pub const GatewayHandler = @import("http.zig").GatewayHandler;

test {
    std.testing.refAllDecls(@This());
}
