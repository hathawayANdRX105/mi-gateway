//! `stage` —— `ProtocolBridgeStage` 实现。
//!
//! 流水线第 4 阶段：把 forward 已准备好的上游响应**打包**成 HTTP 响应，或在错误路径上
//! 返回与入站协议同形状的错误体。
//!
//! ## 分工（WP6 定稿）
//!
//! 协议转换（请求方向编码 + 响应方向解码）**完全在 forward 内部闭环** —— 请求与响应
//! 方向必须经由同一个编解码器实例协作，且请求方向发生在 forward 内部（只有那里同时
//! 看得到请求体与上游格式）。把响应转换放在同一处让方向信息天然一致，无需跨阶段携带
//! “这次用的是哪个编码器”。
//!
//! 旧实现把非流式转换放在本阶段，并把响应源协议**硬编码为 `OpenAI`**：流式路径根本不
//! 经过本阶段（`ctx.upstream` 只在非流式分支写入），所以流式 Claude/Gemini 客户端
//! 永远收到 `OpenAI` 事件形状。那是 G2。
//!
//! 因此本阶段现在只做两件事：
//!
//! 1. **错误映射**：早前阶段写入 `ctx.error` 时，返回与入站协议同形状的错误体；
//! 2. **打包**：把 `ctx.upstream`（由 forward 写入；body 已是入站格式）变成 HTTP 响应。

const std = @import("std");
const Allocator = std.mem.Allocator;

const gateway_pipeline = @import("gateway_pipeline");
const ctx = gateway_pipeline.ctx;
const stage_mod = gateway_pipeline.stage;
const Stage = stage_mod.Stage;
const StageRunOutcome = stage_mod.StageRunOutcome;
const StageError = stage_mod.StageError;

const error_mapping = @import("error_mapping.zig");
const format_codec = @import("format_codec.zig");

/// 数据面协议出口阶段。
pub const ProtocolBridgeStage = struct {
    registry: *const format_codec.FormatRegistry,

    /// 用一个格式注册表实例构造（生产装配使用
    /// [`FormatRegistry.withDefaults`](format_codec.FormatRegistry.withDefaults)）。
    pub fn init(registry: *const format_codec.FormatRegistry) ProtocolBridgeStage {
        return .{ .registry = registry };
    }

    /// 注册表引用（forward 侧转换共享同一个编解码器实例）。
    pub fn formats(self: *const ProtocolBridgeStage) *const format_codec.FormatRegistry {
        return self.registry;
    }

    pub fn name(_: *const ProtocolBridgeStage) []const u8 {
        return "protocol-bridge";
    }

    pub fn handle(self: *ProtocolBridgeStage, request: *ctx.RequestCtx) anyerror!StageRunOutcome {
        _ = self;
        const inbound = request.request.inbound_protocol;

        // 错误优先：早前阶段写过 ctx.error，就把它转成入站协议形状。
        if (request.stage_error) |e| {
            request.stage_error = null;

            const response = try error_mapping.mapStageErrorToResponse(request.allocator, e, inbound);
            return .{ .outcome = .{ .short_circuit = response } };
        }

        // 正常路径：forward 已把上游响应转成入站格式写入 ctx.upstream，这里只打包。
        const upstream = request.upstream orelse return .{ .failure = .{
            .internal = "protocol-bridge: no upstream response and no error to map",
        } };

        // 取走上游响应后清空槽位，正文的释放责任随之转交给 HTTP 响应。
        request.upstream = null;

        const headers = try request.allocator.alloc(ctx.Header, 1);
        headers[0] = .{ .name = "content-type", .value = upstream.content_type };

        return .{ .outcome = .{ .short_circuit = .{
            .status = upstream.status,
            .headers = headers,
            .body = .{ .bytes = upstream.body },
        } } };
    }

    /// 类型擦除的阶段句柄。
    pub fn stage(self: *ProtocolBridgeStage) Stage {
        return Stage.from(ProtocolBridgeStage, self);
    }
};
