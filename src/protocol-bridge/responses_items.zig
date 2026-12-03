//! `responses_items` —— Responses 请求 / 响应 / 流式三侧共享的 wire 条目 DTO
//! （`responses` 编解码器的内部组成部分）。
//!
//! 每个 wire 键对应一个字段（本 crate 的 `wire` DTO 模式）；敌意载荷经
//! [`codec_kit`] 的宽松读取降级，逃生舱形状先捕获**原始 JSON**，重发时逐字节保真，
//! 绝不重新序列化。
//!
//! [`codec_kit`]: codec_kit.zig

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

const ir = @import("ir.zig");
const codec_kit = @import("codec_kit.zig");

fn eq(left: []const u8, right: []const u8) bool {
    return std.mem.eql(u8, left, right);
}

/// `json!({})` 的等价物：空 JSON 对象。
fn emptyObjectValue() Value {
    return .{ .object = ObjectMap.empty };
}

/// 单元素块切片（Rust `vec![block]` 的等价物）。
fn singleBlock(allocator: Allocator, block: ir.ContentBlock) Allocator.Error![]const ir.ContentBlock {
    const blocks = try allocator.alloc(ir.ContentBlock, 1);
    blocks[0] = block;
    return blocks;
}

/// `call_id` 只要键**存在**就胜出；回退到 `id` 仅在 `call_id` **缺失**时发生 ——
/// 存在但类型错误时绝不回退（旧 `.get("call_id").or_else(|| get("id"))` 链的语义）。
pub fn resolveCallId(call_id: ?Value, fallback_id: ?[]const u8) []const u8 {
    if (call_id) |value| return codec_kit.text(value) orelse "";
    return fallback_id orelse "";
}

/// `function_call` → `ToolUse`；`arguments` 是 JSON 字符串，宽松解析（任何失败 ——
/// 包括非字符串 —— 都得 `{}`：模型会发截断的 JSON）。
fn toolUse(
    allocator: Allocator,
    call_id: ?Value,
    fallback_id: ?[]const u8,
    name: ?[]const u8,
    arguments: ?[]const u8,
) ir.ContentBlock {
    var input: Value = emptyObjectValue();
    if (arguments) |raw| {
        input = std.json.parseFromSliceLeaky(Value, allocator, raw, .{}) catch emptyObjectValue();
    }
    return .{ .tool_use = .{
        .id = resolveCallId(call_id, fallback_id),
        .name = name orelse "",
        .input = input,
    } };
}

/// `input` 消息内容：纯字符串或 part 数组；其他形状视为无内容（两个 untagged 分支
/// 都失败 → 外层宽松读取 → `None`）。
const InputContent = union(enum) {
    text: []const u8,
    parts: []const Value,
};

fn inputContent(value: Value) ?InputContent {
    const content = codec_kit.field(value, "content") orelse return null;
    return switch (content) {
        .string => |text| .{ .text = text },
        .array => |list| .{ .parts = list.items },
        else => null,
    };
}

fn roleFromText(text: []const u8) ir.Role {
    if (eq(text, "assistant")) return .assistant;
    if (eq(text, "tool")) return .tool;
    return .user;
}

/// `input[]` 的一个元素，覆盖它的三种形状（`function_call`、
/// `function_call_output`，或带 `role` 的 message 形状）。
pub const InputItem = struct {
    kind: ?[]const u8 = null,
    role: ?[]const u8 = null,
    content: ?InputContent = null,
    /// `function_call_output.output`：字符串原样保留，其他 JSON 形状字符串化，
    /// 只有键**缺失**才得空串。
    output: ?Value = null,
    call_id: ?Value = null,
    id: ?[]const u8 = null,
    name: ?[]const u8 = null,
    arguments: ?[]const u8 = null,

    /// 一个元素 → 一个宽松 DTO（类型不匹配的字段各自降级）。
    pub fn fromValue(value: Value) InputItem {
        return .{
            .kind = codec_kit.textField(value, "type"),
            .role = codec_kit.textField(value, "role"),
            .content = inputContent(value),
            .output = codec_kit.field(value, "output"),
            .call_id = codec_kit.field(value, "call_id"),
            .id = codec_kit.textField(value, "id"),
            .name = codec_kit.textField(value, "name"),
            .arguments = codec_kit.textField(value, "arguments"),
        };
    }

    /// 元素 → 一条 IR 消息（整个数组每个元素产出一条消息）。非对象的元素同样在这里
    /// 降级，与旧实现的 `_` 分支一致。
    pub fn toMessage(self: InputItem, allocator: Allocator) Allocator.Error!ir.Message {
        if (self.kind) |kind| {
            if (eq(kind, "function_call")) {
                return .{
                    .role = .assistant,
                    .content = try singleBlock(
                        allocator,
                        toolUse(allocator, self.call_id, self.id, self.name, self.arguments),
                    ),
                };
            }
            if (eq(kind, "function_call_output")) {
                // 这条路径没有 `id` 回退：旧链只读 `call_id`。
                const output_text = if (self.output) |raw| switch (raw) {
                    .string => |text| text,
                    else => try std.json.Stringify.valueAlloc(allocator, raw, .{}),
                } else "";
                return .{
                    .role = .tool,
                    .content = try singleBlock(allocator, .{ .tool_result = .{
                        .tool_use_id = resolveCallId(self.call_id, null),
                        .content = output_text,
                    } }),
                };
            }
        }
        // message 形状（第三种输入形状）；不是对象的条目也落到这里。
        return .{
            .role = if (self.role) |role| roleFromText(role) else .user,
            .content = try self.contentBlocks(allocator),
        };
    }

    fn contentBlocks(self: InputItem, allocator: Allocator) Allocator.Error![]const ir.ContentBlock {
        const content = self.content orelse return &.{};
        switch (content) {
            .text => |text| return singleBlock(allocator, .{ .text = text }),
            .parts => |parts| {
                var blocks = std.ArrayListUnmanaged(ir.ContentBlock).empty;
                for (parts) |part| {
                    // input_text / output_text / text 都算文本：只看字符串 `text`
                    // 是否存在（输入侧旧实现从不检查 part 的 `type`）。
                    const part_text = codec_kit.textField(part, "text") orelse continue;
                    try blocks.append(allocator, .{ .text = part_text });
                }
                return blocks.toOwnedSlice(allocator);
            },
        }
    }
};

/// 一个 `message.content[]` part：`type` 缺失、`output_text` 或 `text` 时文本算数 ——
/// `type` 类型错误也算（旧 `is_none_or` 链）。
fn outputPartText(part: Value) ?ir.ContentBlock {
    if (codec_kit.textField(part, "type")) |kind| {
        if (!eq(kind, "output_text") and !eq(kind, "text")) return null;
    }
    const text = codec_kit.textField(part, "text") orelse return null;
    return .{ .text = text };
}

/// 一个 `reasoning.summary[]` 条目；空文本被跳过（旧契约）。
fn summaryThinking(part: Value) ?ir.ContentBlock {
    const text = codec_kit.textField(part, "text") orelse "";
    if (text.len == 0) return null;
    return .{ .thinking = text };
}

/// 一个响应 `output[]` 条目（`message` / `function_call` / `reasoning` / 未知）。
///
/// 先捕获**原始 JSON**（`raw`），未知形状的逃生舱据此原样重发。
pub const OutputItem = struct {
    kind: ?[]const u8 = null,
    content: []const Value = &.{},
    summary: []const Value = &.{},
    call_id: ?Value = null,
    id: ?[]const u8 = null,
    name: ?[]const u8 = null,
    arguments: ?[]const u8 = null,
    raw: Value = .null,

    /// 原始 JSON + 宽松字段视图；解析只有在条目根本不是 JSON 时才会失败（调用方已
    /// 持有解析后的 `Value`，所以这里永不失败）。
    pub fn fromValue(value: Value) OutputItem {
        return .{
            .kind = codec_kit.textField(value, "type"),
            .content = if (codec_kit.field(value, "content")) |content| codec_kit.items(content) else &.{},
            .summary = if (codec_kit.field(value, "summary")) |summary| codec_kit.items(summary) else &.{},
            .call_id = codec_kit.field(value, "call_id"),
            .id = codec_kit.textField(value, "id"),
            .name = codec_kit.textField(value, "name"),
            .arguments = codec_kit.textField(value, "arguments"),
            .raw = value,
        };
    }

    /// 停止原因规则的扫描谓词（`function_call` 条目优先）。
    pub fn isFunctionCall(self: OutputItem) bool {
        const kind = self.kind orelse return false;
        return eq(kind, "function_call");
    }

    /// 条目 → 按 wire 顺序的 IR 块（`LlmResponse.outputs`）。
    pub fn toContentBlocks(self: OutputItem, allocator: Allocator) Allocator.Error![]const ir.ContentBlock {
        if (self.kind) |kind| {
            if (eq(kind, "message")) {
                // 只有数组 content 才算（旧 `as_array` 闸门）：垃圾 message 条目产出
                // 零块，也不会走逃生舱。
                var blocks = std.ArrayListUnmanaged(ir.ContentBlock).empty;
                for (self.content) |part| {
                    if (outputPartText(part)) |block| try blocks.append(allocator, block);
                }
                return blocks.toOwnedSlice(allocator);
            }
            if (eq(kind, "function_call")) {
                return singleBlock(
                    allocator,
                    toolUse(allocator, self.call_id, self.id, self.name, self.arguments),
                );
            }
            if (eq(kind, "reasoning")) {
                // summary 文本变成 Thinking；加密内容不建模。
                var blocks = std.ArrayListUnmanaged(ir.ContentBlock).empty;
                for (self.summary) |part| {
                    if (summaryThinking(part)) |block| try blocks.append(allocator, block);
                }
                return blocks.toOwnedSlice(allocator);
            }
        }
        // 内建工具调用与其他未建模类型经逃生舱保留原始字节。
        return singleBlock(allocator, .{ .unknown = self.raw });
    }
};

/// Responses `usage` 对象：厂商计数是 `input_tokens`/`output_tokens`（不是 Chat 的
/// prompt/completion），另带明细子对象；IR 负责归一化。
pub const UsageIn = struct {
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    cached_tokens: ?u64 = null,
    cache_write_tokens: ?u64 = null,
    reasoning_tokens: ?u64 = null,

    /// usage 对象 → 宽松视图（缺失或类型错误的字段各自归零）。
    pub fn fromValue(value: Value) UsageIn {
        const input_details = codec_kit.field(value, "input_tokens_details") orelse .null;
        const output_details = codec_kit.field(value, "output_tokens_details") orelse .null;
        return .{
            .input_tokens = codec_kit.uintField(value, "input_tokens") orelse 0,
            .output_tokens = codec_kit.uintField(value, "output_tokens") orelse 0,
            .cached_tokens = codec_kit.uintField(input_details, "cached_tokens"),
            // 缓存写 token 走 OpenAI 兼容的键名（对齐 Claude 的
            // `cache_creation_input_tokens`）。
            .cache_write_tokens = codec_kit.uintField(input_details, "cache_write_tokens"),
            .reasoning_tokens = codec_kit.uintField(output_details, "reasoning_tokens"),
        };
    }

    pub fn toUsage(self: UsageIn) ir.Usage {
        return .{
            .prompt_tokens = self.input_tokens,
            .completion_tokens = self.output_tokens,
            .cached_tokens = self.cached_tokens,
            .cache_creation_tokens = self.cache_write_tokens,
            .reasoning_tokens = self.reasoning_tokens,
        };
    }
};

/// IR usage → Responses `usage` 对象。
///
/// `total_tokens` 与 `input_tokens_details.cached_tokens` **总是**发出（cached 默认
/// 0）；可选明细组保持缺失 —— 与旧手写对象逐键一致。
pub fn usageToValue(allocator: Allocator, usage: *const ir.Usage) Allocator.Error!Value {
    var out = codec_kit.JsonObjectBuilder.init(allocator);
    try out.unsigned("input_tokens", usage.prompt_tokens);
    try out.unsigned("output_tokens", usage.completion_tokens);
    try out.unsigned("total_tokens", usage.prompt_tokens +| usage.completion_tokens);

    var input_details = codec_kit.JsonObjectBuilder.init(allocator);
    try input_details.unsigned("cached_tokens", usage.cached_tokens orelse 0);
    if (usage.cache_creation_tokens) |value| {
        try input_details.unsigned("cache_write_tokens", value);
    }
    try out.obj("input_tokens_details", input_details);

    if (usage.reasoning_tokens) |value| {
        var output_details = codec_kit.JsonObjectBuilder.init(allocator);
        try output_details.unsigned("reasoning_tokens", value);
        try out.obj("output_tokens_details", output_details);
    }

    return out.value();
}

/// IR 消息 → Responses 输入元素（编码侧）。
///
/// 每个工具结果都是独立的 `function_call_output` 条目，文本块合并进一条 `message`。
/// 含 N 个 `tool_result` 的消息因此展开成 N 个（+ 有正文时 1 个）条目 —— 只发第一个
/// 会让并行工具调用的其余结果凭空消失，也不能因为存在工具结果就把正文一起吞掉。
pub fn inputItemsToValue(allocator: Allocator, message: *const ir.Message) Allocator.Error![]const Value {
    var out = std.ArrayListUnmanaged(Value).empty;
    errdefer out.deinit(allocator);

    var text = std.ArrayListUnmanaged(u8).empty;
    var has_content_block = false;

    // 工具结果在 Responses 里是独立条目，不是 message 内容。
    for (message.content) |block| switch (block) {
        .tool_result => |result| {
            var item = codec_kit.JsonObjectBuilder.init(allocator);
            try item.text("type", "function_call_output");
            try item.text("call_id", result.tool_use_id);
            try item.text("output", result.content);
            try out.append(allocator, item.value());
        },
        .text => |chunk| {
            has_content_block = true;
            try text.appendSlice(allocator, chunk);
        },
        else => has_content_block = true,
    };

    // 纯工具结果消息不再补一条空文本条目；空消息仍按旧映射发一条空 message。
    if (has_content_block or out.items.len == 0) {
        var part = codec_kit.JsonObjectBuilder.init(allocator);
        try part.text("type", "input_text");
        try part.text("text", try text.toOwnedSlice(allocator));
        var content = codec_kit.JsonArrayBuilder.init(allocator);
        try content.map(part);

        var item = codec_kit.JsonObjectBuilder.init(allocator);
        try item.text("type", "message");
        try item.text("role", if (message.role == .assistant) "assistant" else "user");
        try item.arr("content", content);
        try out.append(allocator, item.value());
    }

    return out.toOwnedSlice(allocator);
}
