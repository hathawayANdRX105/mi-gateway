//! `model` — 闸门 5：模型白名单（`token.allowed_models`）+ 请求体
//! `model/max_tokens` 解析。
//!
//! 同时承载 [`GroupModelGate`]：组级模型白名单（数据来自
//! [`snapshot.GroupSnapshot`]），与 token 级 [`ModelGate`] 平行的附加闸门。

const std = @import("std");
const Allocator = std.mem.Allocator;

const gateway_core = @import("gateway_core");
const gateway_pipeline = @import("gateway_pipeline");
const records = gateway_core.records;

const chain = @import("chain.zig");
const GateCtx = chain.GateCtx;
const Rejection = @import("error.zig").Rejection;
const snapshot = @import("snapshot.zig");

pub const ModelGate = struct {
    pub fn name(self: *ModelGate) []const u8 {
        _ = self;
        return "model";
    }

    pub fn check(self: *ModelGate, gate_ctx: *GateCtx) anyerror!?Rejection {
        _ = self;
        // 0. 请求体尚未解析时先解析 model + max_tokens，再取 token 与模型名。
        if (try gate_ctx.ensureModelParsed()) |rejection| return rejection;
        const found = switch (gate_ctx.modelAndToken()) {
            .failure => |rejection| return rejection,
            .value => |value| value,
        };

        // 1. 白名单匹配。
        const allowed = found.token.allowed_models orelse return null;
        if (allowed.len == 0) return null;
        for (allowed) |pattern| {
            if (matchModel(pattern, found.model)) return null;
        }
        return .{ .model_forbidden = .{ .model = found.model } };
    }
};

/// 只负责解析模型的闸门：不跑认证的装配（facade 的 `Shape::Open`）仍需在转发前
/// 拿到 `requested_model`，所以解析必须能脱离 token 表达。它只执行
/// `ensureModelParsed` —— 无白名单、无 token 查询。
pub const ModelParseGate = struct {
    pub fn name(self: *ModelParseGate) []const u8 {
        _ = self;
        return "model-parse";
    }

    pub fn check(self: *ModelParseGate, gate_ctx: *GateCtx) anyerror!?Rejection {
        _ = self;
        return gate_ctx.ensureModelParsed();
    }
};

/// 请求体里的 `model` / `max_tokens`（`[OI]` 与 Anthropic 共用的字段名）。
pub const BodyModel = struct {
    model: ?[]const u8 = null,
    max_tokens: ?u32 = null,
    /// Anthropic 使用 `max_completion_tokens` 等变体。
    max_completion_tokens: ?u32 = null,
};

/// 共享的请求体解析入口（quota 与 model 闸门共用）：填充闸门上下文里的
/// `requested_model` / `requested_max_tokens`。
///
/// 不返回拒绝：磁盘上的 body 尚未解析、非 JSON / 解析失败的 body 直接跳过、缺少
/// 目标字段的 body 不改变任何东西 —— 三者都是“放行”。
pub fn parseBodyModelInto(body: *const gateway_pipeline.BodySource, gate_ctx: *GateCtx) Allocator.Error!void {
    const bytes = switch (body.*) {
        .in_memory => |in_memory| in_memory,
        // 磁盘 body 尚未解析（与 Rust 一致）
        .on_disk => return,
    };
    var document = std.json.parseFromSlice(std.json.Value, gate_ctx.allocator, bytes, .{}) catch return;
    defer document.deinit();
    const object = switch (document.value) {
        .object => |inner| inner,
        else => return, // 非 JSON 对象 → 跳过
    };

    // serde 语义：任一目标字段类型不对 → 整个 body 解析失败 → 跳过。
    if (object.get("model")) |value| {
        if (value != .string) return;
    }
    if (object.get("max_tokens")) |value| {
        if (value != .integer) return;
    }
    if (object.get("max_completion_tokens")) |value| {
        if (value != .integer) return;
    }

    // 校验通过后，模型名移交上下文，max_tokens 取两种字段名的首个有效值。
    if (records.jsonGetString(object, "model")) |requested| {
        if (gate_ctx.requested_model) |previous| gate_ctx.allocator.free(previous);
        gate_ctx.requested_model = try gate_ctx.allocator.dupe(u8, requested);
    }

    gate_ctx.requested_max_tokens = records.jsonGetInt(u32, object, "max_tokens") orelse
        records.jsonGetInt(u32, object, "max_completion_tokens");
}

/// 模型名匹配：精确匹配，或尾部 `*` 通配（如 `gpt-4*` 匹配 `gpt-4o`）。
pub fn matchModel(pattern: []const u8, model_name: []const u8) bool {
    if (std.mem.eql(u8, pattern, model_name)) return true;
    if (pattern.len > 0 and pattern[pattern.len - 1] == '*') {
        return std.mem.startsWith(u8, model_name, pattern[0 .. pattern.len - 1]);
    }
    return false;
}
