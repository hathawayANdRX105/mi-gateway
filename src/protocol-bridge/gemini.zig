//! Gemini 格式编解码器 —— IR ↔ `generateContent`（WP4）。
//!
//! ## 与 OpenAI/Claude 的形状差异
//!
//! - 消息称为 `contents`，角色只有 `user` / `model`（没有
//!   system / assistant / tool）。
//! - 系统提示独立放在 `systemInstruction` 中，不占用 `contents` 槽位。
//! - 生成参数全部位于 `generationConfig`（`maxOutputTokens` /
//!   `topP` / `stopSequences`）。
//! - 工具声明使用 `functionDeclarations`，其 schema 字段名为
//!   `parameters`（不是 Chat 中包在 function 内的 `parameters`，也不是 IR 的
//!   `input_schema`）。
//! - 工具调用是一个**完整的 `functionCall` 对象**，没有 id；流式响应不像
//!   `OpenAI` 那样切片传递参数，而是发送完整对象，或重复发送累积后的对象。
//!
//! ## 线上形状
//!
//! 下方解码/编码助手中，每个 Gemini 字段名只声明一次；其余顶层键都落入
//! `LlmRequest.extra` 并原样带回。线上解码是宽松的：类型不匹配时降级为默认值，
//! 而不是使请求/响应失败；键存在性（`Present`）保留“键缺失”与
//! “键存在且为显式 JSON null”的区别（例如 part 的 `text` 键）。
//!
//! ## 本模块修复的三个既有缺陷（G1）
//!
//! 1. **`finish_reason` 过去被原样透传** —— Gemini 发送 `STOP` /
//!    `MAX_TOKENS` / `SAFETY` 等大写枚举，客户端无法在 OpenAI 形状的 IR 中识别。
//!    `geminiFinishReason` 是权威映射。
//! 2. **每个 chunk 过去都为其 id 生成新的 uuid** —— 同一次补全的多个 chunk
//!    看起来像多个响应。`GeminiStreamEncoder` 每条流复用一个 id。
//! 3. **usage 块过去包含空的 `choices` 数组** —— usage 帧改为在 `usageMetadata`
//!    旁携带结构完整的 candidates 槽位。

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

const adapter = @import("adapter.zig");
const ir = @import("ir.zig");
const codec_kit = @import("codec_kit.zig");
const format_codec = @import("format_codec.zig");
const sse = @import("sse.zig");

const JsonObjectBuilder = codec_kit.JsonObjectBuilder;
const JsonArrayBuilder = codec_kit.JsonArrayBuilder;

/// Gemini 格式编解码器（无状态，可共享）。
pub const Codec = struct {
    pub fn format(_: *Codec) adapter.Protocol {
        return .gemini;
    }

    /// Gemini 请求体 → IR。
    ///
    /// 每个线上字段都宽松读取，因此对象形状的请求体不会导致转换失败；
    /// 非对象请求体则触发解码错误。
    pub fn decodeRequest(_: *Codec, allocator: Allocator, body: []const u8) anyerror!ir.LlmRequest {
        const root = try codec_kit.decodeBody(allocator, body);
        if (root != .object) return error.DecodeFailed;

        var messages = std.ArrayListUnmanaged(ir.Message).empty;
        for (arrayItems(root, "contents")) |content| {
            // 只有 `model` 是 assistant；其余角色都是 user（旧的 catch-all 分支）。
            const role: ir.Role = if (std.mem.eql(u8, lenientString(content, "role"), "model")) .assistant else .user;
            try messages.append(allocator, .{
                .role = role,
                .content = try decodeParts(allocator, arrayItems(content, "parts")),
            });
        }

        // `systemInstruction` 是包含 `parts` 数组的独立对象。
        var system = std.ArrayListUnmanaged(ir.TextBlock).empty;
        const system_value = codec_kit.field(root, "systemInstruction") orelse .null;
        for (arrayItems(system_value, "parts")) |part| {
            // 带字符串 `text` 的 part 变成系统块；其余 part 被跳过，
            // 不会视为致命错误（旧的 `filter_map` 契约）。
            if (optionalString(part, "text")) |text| {
                const owned_text = try codec_kit.dupe(allocator, text);
                errdefer allocator.free(owned_text);
                try system.append(allocator, .{ .text = owned_text });
            }
        }

        // 多个 `tools` 分组展平成一个 IR 工具列表。
        var tools = std.ArrayListUnmanaged(ir.ToolDef).empty;
        for (arrayItems(root, "tools")) |group| {
            for (arrayItems(group, "functionDeclarations")) |decl| {
                // 没有可用 `name` 的条目被跳过（旧的 `continue`）。
                const name = optionalString(decl, "name") orelse continue;
                const description = optionalString(decl, "description");
                // Gemini 使用 `parameters`；缺失表示 `{}`，显式 null 保持为 null。
                const schema = codec_kit.field(decl, "parameters") orelse try emptyObjectValue(allocator);
                try tools.append(allocator, .{
                    .name = try codec_kit.dupe(allocator, name),
                    .description = if (description) |text| try codec_kit.dupe(allocator, text) else null,
                    .input_schema = schema,
                    .extra = ObjectMap.empty,
                });
            }
        }

        const config = codec_kit.field(root, "generationConfig") orelse .null;
        var sampling_extra = ObjectMap.empty;
        if (codec_kit.field(config, "stopSequences")) |stop| {
            // 与旧的 `.get()` 链一致，保留键的存在性（即使值为 null）。
            try sampling_extra.put(allocator, "stop", stop);
        }

        const sampling = try codec_kit.samplingParams(
            optionalF64(config, "temperature"),
            optionalF64(config, "topP"),
            optionalU64(config, "maxOutputTokens"),
            sampling_extra,
        );

        // 未建模的顶层字段放入展平后的 `extra` 映射。
        var extra = ObjectMap.empty;
        var iterator = root.object.iterator();
        while (iterator.next()) |entry| {
            const key = entry.key_ptr.*;
            if (std.mem.eql(u8, key, "contents") or
                std.mem.eql(u8, key, "systemInstruction") or
                std.mem.eql(u8, key, "tools") or
                std.mem.eql(u8, key, "generationConfig") or
                std.mem.eql(u8, key, "stream")) continue;
            try extra.put(allocator, key, entry.value_ptr.*);
        }

        return .{
            // Gemini 的模型 id 位于 URL 路径中，而不是请求体里。
            .model = "",
            .messages = try messages.toOwnedSlice(allocator),
            .system = try system.toOwnedSlice(allocator),
            .tools = try tools.toOwnedSlice(allocator),
            .tool_choice = null,
            .sampling = sampling,
            // 线上类型不匹配时降级为 false。
            .stream = lenientBool(root, "stream"),
            .extra = extra,
        };
    }

    /// IR → Gemini 请求体。
    pub fn encodeRequest(_: *Codec, allocator: Allocator, request: *const ir.LlmRequest) anyerror![]const u8 {
        var out = JsonObjectBuilder.init(allocator);

        if (request.system.len != 0) {
            var parts = JsonArrayBuilder.init(allocator);
            for (request.system) |block| {
                var part = JsonObjectBuilder.init(allocator);
                try part.text("text", block.text);
                try parts.map(part);
            }
            var system = JsonObjectBuilder.init(allocator);
            try system.put("parts", parts.value());
            try out.put("systemInstruction", system.value());
        }

        // 始终发出，即使为空（旧的无条件插入）。
        var contents = JsonArrayBuilder.init(allocator);
        for (request.messages) |message| {
            const role: []const u8 = switch (message.role) {
                .assistant => "model",
                // Gemini 的工具结果也放在 user 一侧。
                .user, .tool => "user",
            };
            try contents.map(try encodeContent(allocator, role, message.content));
        }
        try out.put("contents", contents.value());

        // 编码器始终只发出一个 tools 分组。
        if (request.tools.len != 0) {
            var declarations = JsonArrayBuilder.init(allocator);
            for (request.tools) |tool| {
                var decl = JsonObjectBuilder.init(allocator);
                try decl.text("name", tool.name);
                try decl.put("parameters", tool.input_schema);
                if (tool.description) |description| try decl.text("description", description);
                try declarations.map(decl);
            }
            var group = JsonObjectBuilder.init(allocator);
            try group.arr("functionDeclarations", declarations);
            var groups = JsonArrayBuilder.init(allocator);
            try groups.map(group);
            try out.arr("tools", groups);
        }

        if (request.sampling) |sampling| {
            var config = JsonObjectBuilder.init(allocator);
            if (sampling.temperature) |temperature| try config.real("temperature", temperature);
            if (sampling.top_p) |top_p| try config.real("topP", top_p);
            if (sampling.max_tokens) |max_tokens| try config.unsigned("maxOutputTokens", max_tokens);
            if (sampling.extra.get("stop")) |stop| {
                // Gemini 使用 stopSequences，且该字段必须是数组。
                const mapped: Value = switch (stop) {
                    .string => |text| blk: {
                        var list = JsonArrayBuilder.init(allocator);
                        try list.text(text);
                        break :blk list.value();
                    },
                    else => stop,
                };
                try config.put("stopSequences", mapped);
            }
            if (config.inner.count() != 0) try out.put("generationConfig", config.value());
        }

        try out.boolean("stream", request.stream);

        // 未建模的客户端字段只补齐缺失键。除 `stop` 外的采样 extras 没有
        // Gemini 线上槽位，因此刻意不会重新发送。
        try codec_kit.applyExtraFields(allocator, &out.inner, request);
        return codec_kit.encodeObject(allocator, out.inner);
    }

    /// Gemini 非流式响应体 → IR。
    ///
    /// 上游是敌意输入：非对象响应体或任何缺失字段都解码为空 IR，
    /// 而不是失败（旧的 `.unwrap_or_default()` 契约）。
    pub fn decodeResponse(_: *Codec, allocator: Allocator, body: []const u8) anyerror!ir.LlmResponse {
        const root = try codec_kit.decodeBody(allocator, body);
        // 只建模第一个候选（旧的 candidates[0] 契约）。
        const candidates = arrayItems(root, "candidates");
        const first: Value = if (candidates.len != 0) candidates[0] else .null;
        const content: Value = codec_kit.field(first, "content") orelse .null;
        const outputs = try decodeParts(allocator, arrayItems(content, "parts"));

        const stop_reason: ir.StopReason = if (optionalString(first, "finishReason")) |reason|
            try geminiFinishReason(allocator, reason)
        else if (containsToolUse(outputs))
            ir.StopReason.tool_use
        else
            ir.StopReason.stop;

        return .{
            // `responseId` 经常缺失；没有它就没有稳定的 id。
            .id = try codec_kit.dupe(allocator, lenientString(root, "responseId")),
            .model = try codec_kit.dupe(allocator, lenientString(root, "modelVersion")),
            .outputs = outputs,
            .stop_reason = stop_reason,
            .usage = decodeUsage(codec_kit.field(root, "usageMetadata") orelse .null),
        };
    }

    /// IR → Gemini 非流式响应体。
    pub fn encodeResponse(_: *Codec, allocator: Allocator, response: *const ir.LlmResponse) anyerror![]const u8 {
        var candidate = JsonObjectBuilder.init(allocator);
        try candidate.put("content", (try encodeContent(allocator, "model", response.outputs)).value());
        try candidate.text("finishReason", try geminiFinishReasonStr(allocator, response.stop_reason));
        try candidate.number("index", 0);

        var candidates = JsonArrayBuilder.init(allocator);
        try candidates.map(candidate);

        var out = JsonObjectBuilder.init(allocator);
        try out.arr("candidates", candidates);
        try out.put("usageMetadata", try encodeUsageMetadata(allocator, response.usage));
        return codec_kit.encodeValue(allocator, out.value());
    }

    /// 一个完整 SSE 帧的 data 载荷 → IR 事件（无状态）。
    pub fn decodeEvent(_: *Codec, allocator: Allocator, data: []const u8) anyerror![]const ir.StreamEvent {
        const trimmed = std.mem.trim(u8, data, " \t\r\n\x0b\x0c");
        // `[DONE]` 与空帧是 SSE 控制帧，不是内容。
        if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "[DONE]")) return &.{};
        // 无法解析为 chunk 对象的帧属于控制噪声：跳过，
        // 绝不使整条流失败（形状错误的 JSON 会解码为空 chunk）。
        const root = std.json.parseFromSliceLeaky(Value, allocator, trimmed, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return &.{},
        };
        if (root != .object) return &.{};

        var events = std.ArrayListUnmanaged(ir.StreamEvent).empty;
        const candidates = arrayItems(root, "candidates");
        for (candidates, 0..) |candidate, ci| {
            const content = codec_kit.field(candidate, "content") orelse .null;
            const parts = arrayItems(content, "parts");
            for (parts, 0..) |part_value, pi| {
                // 每个 part 都有自己的 index：Gemini 没有块索引概念，
                // 但下游格式按 index 归属（Claude content_block /
                // Responses output_index），因此都折叠为 0 会覆盖同级块。
                const raw_index: u64 = @as(u64, @intCast(ci)) * 1000 + @as(u64, @intCast(pi));
                const index: u32 = if (raw_index > std.math.maxInt(u32)) std.math.maxInt(u32) else @intCast(raw_index);
                try partToEvents(allocator, Part.parse(part_value), index, &events);
            }
            if (optionalString(candidate, "finishReason")) |reason| {
                try events.append(allocator, .{ .message_stop = .{ .reason = try geminiFinishReason(allocator, reason) } });
            }
        }

        // candidates 与 usage 都必须发出：只取 candidates 会让计费丢失
        // 整条流的 usage。
        const usage = decodeUsage(codec_kit.field(root, "usageMetadata") orelse .null);
        if (usage.prompt_tokens > 0 or usage.completion_tokens > 0) {
            try events.append(allocator, .{ .message_delta = .{ .usage = usage } });
        }
        return events.toOwnedSlice(allocator);
    }

    pub fn streamEncoder(_: *Codec, allocator: Allocator) anyerror!format_codec.StreamEncoder {
        return format_codec.StreamEncoder.from(GeminiStreamEncoder, try GeminiStreamEncoder.init(allocator));
    }
};

/// Gemini finishReason → IR `StopReason`。
///
/// 旧实现把 Gemini 的大写枚举原样传入 IR，
/// 客户端无法识别；本表是权威映射。
fn geminiFinishReason(allocator: Allocator, reason: []const u8) Allocator.Error!ir.StopReason {
    if (std.mem.eql(u8, reason, "STOP")) return .stop;
    if (std.mem.eql(u8, reason, "MAX_TOKENS")) return .length;
    if (std.mem.eql(u8, reason, "MALFORMED_FUNCTION_CALL")) return .tool_use;
    if (std.mem.eql(u8, reason, "SAFETY") or
        std.mem.eql(u8, reason, "RECITATION") or
        std.mem.eql(u8, reason, "LANGUAGE") or
        std.mem.eql(u8, reason, "BLOCKLIST") or
        std.mem.eql(u8, reason, "PROHIBITED_CONTENT") or
        std.mem.eql(u8, reason, "SPII")) return .content_filter;
    return .{ .other = try codec_kit.dupe(allocator, reason) };
}

/// IR `StopReason` → Gemini finishReason（上表的反向映射）。
fn geminiFinishReasonStr(allocator: Allocator, reason: ir.StopReason) Allocator.Error![]const u8 {
    return switch (reason) {
        .stop => "STOP",
        .length => "MAX_TOKENS",
        .tool_use => "MALFORMED_FUNCTION_CALL",
        .content_filter => "SAFETY",
        .error_event => "OTHER",
        .other => |text| try codec_kit.dupe(allocator, text),
    };
}

/// IR usage → Gemini `usageMetadata` 对象。
///
/// `candidatesTokenCount` 不包含思考 token（IR completion 包含），因此它是
/// 总量减去 `thoughtsTokenCount`；`totalTokenCount` 仍为 prompt + completion，
/// 按 Gemini 自身的记账方式等于 prompt + candidates + thoughts。
fn encodeUsageMetadata(allocator: Allocator, usage: ir.Usage) Allocator.Error!Value {
    const reasoning = usage.reasoning_tokens orelse 0;
    var out = JsonObjectBuilder.init(allocator);
    try out.unsigned("promptTokenCount", usage.prompt_tokens);
    try out.unsigned("candidatesTokenCount", usage.completion_tokens -| reasoning);
    try out.unsigned("totalTokenCount", usage.prompt_tokens +| usage.completion_tokens);
    try out.unsigned("cachedContentTokenCount", usage.cached_tokens orelse 0);
    if (usage.reasoning_tokens) |thoughts| try out.unsigned("thoughtsTokenCount", thoughts);
    return out.value();
}

// ============================================================================
// 宽松线上读取器（类型不匹配 → 默认值，绝不导致解码失败）
// ============================================================================

fn emptyObjectValue(_: Allocator) Allocator.Error!Value {
    return .{ .object = ObjectMap.empty };
}

fn arrayItems(container: Value, key: []const u8) []const Value {
    const list = codec_kit.arrayField(container, key) orelse return &.{};
    return list.items;
}

fn optionalString(container: Value, key: []const u8) ?[]const u8 {
    const item = codec_kit.field(container, key) orelse return null;
    return codec_kit.text(item);
}

fn lenientString(container: Value, key: []const u8) []const u8 {
    return optionalString(container, key) orelse "";
}

/// `Lenient<Option<String>>`：只有 JSON 字符串产生 Some；null 与其他
/// 所有形状都降级为 None。
fn optionalU64(container: Value, key: []const u8) ?u64 {
    const item = codec_kit.field(container, key) orelse return null;
    return switch (item) {
        .integer => |number| if (number >= 0) @intCast(number) else null,
        else => null,
    };
}

/// `Lenient<Option<f64>>`：只接受 JSON 数字；字符串、布尔值和 null 均为 None。
fn optionalF64(container: Value, key: []const u8) ?f64 {
    const item = codec_kit.field(container, key) orelse return null;
    return switch (item) {
        .float => |number| number,
        .integer => |number| @floatFromInt(number),
        else => null,
    };
}

fn lenientBool(container: Value, key: []const u8) bool {
    const item = codec_kit.field(container, key) orelse return false;
    return switch (item) {
        .bool => |flag| flag,
        else => false,
    };
}

/// 一个 Gemini part。保留原始 JSON，使 `Unknown` 逃生舱能够保留
/// 厂商形状；垃圾项降级为携带该垃圾的 `Unknown`，而不是丢弃整个数组。
const Part = struct {
    text: ?Value = null,
    function_call: ?Value = null,
    inline_data: ?Value = null,
    inline_data_camel: ?Value = null,
    function_response: ?Value = null,
    raw: Value,

    fn parse(raw: Value) Part {
        return .{
            .text = codec_kit.field(raw, "text"),
            .function_call = codec_kit.field(raw, "functionCall"),
            .inline_data = codec_kit.field(raw, "inline_data"),
            .inline_data_camel = codec_kit.field(raw, "inlineData"),
            .function_response = codec_kit.field(raw, "functionResponse"),
            .raw = raw,
        };
    }
};

fn presentText(present: ?Value) ?[]const u8 {
    const value = present orelse return null;
    return codec_kit.text(value);
}

/// part → IR 块。分支顺序：`text`（仅当值为*字符串*时）、
/// `functionCall`、内联数据（两种拼写均可）、`functionResponse`；
/// 其余形状走逃生舱。
fn partToBlock(allocator: Allocator, part: Part) Allocator.Error!ir.ContentBlock {
    if (presentText(part.text)) |text| {
        return .{ .text = try codec_kit.dupe(allocator, text) };
    }
    if (part.function_call) |call| {
        const name = optionalString(call, "name");
        // Gemini 不提供 id；合成一个确定性的 id。
        const id = try std.fmt.allocPrint(allocator, "gemini_call_{s}", .{name orelse "unknown"});
        const input = codec_kit.field(call, "args") orelse try emptyObjectValue(allocator);
        return .{ .tool_use = .{
            .id = id,
            .name = try codec_kit.dupe(allocator, name orelse ""),
            .input = input,
        } };
    }
    // 同时存在时，`inline_data`（proto 风格）优先于 `inlineData`（JSON 风格）。
    if (part.inline_data orelse part.inline_data_camel) |inline_payload| {
        const media_type = optionalString(inline_payload, "mime_type") orelse
            optionalString(inline_payload, "mimeType") orelse "";
        const data = lenientString(inline_payload, "data");
        return .{ .image = .{
            .media_type = try codec_kit.dupe(allocator, media_type),
            .data = try codec_kit.dupe(allocator, data),
        } };
    }
    if (part.function_response) |response| {
        const name = optionalString(response, "name") orelse "unknown";
        const id = try std.fmt.allocPrint(allocator, "gemini_call_{s}", .{name});
        // 只要 `response` 存在就整体序列化，包括显式 null。
        const content = if (codec_kit.field(response, "response")) |payload|
            try codec_kit.encodeValue(allocator, payload)
        else
            "";
        return .{ .tool_result = .{ .tool_use_id = id, .content = content } };
    }
    return .{ .unknown = part.raw };
}

fn decodeParts(allocator: Allocator, values: []const Value) Allocator.Error![]const ir.ContentBlock {
    var blocks = std.ArrayListUnmanaged(ir.ContentBlock).empty;
    try blocks.ensureTotalCapacity(allocator, values.len);
    for (values) |value| blocks.appendAssumeCapacity(try partToBlock(allocator, Part.parse(value)));
    return blocks.toOwnedSlice(allocator);
}

/// 一个流式 `parts[]` 元素 → IR 事件。
///
/// `text` 与 `functionCall` 互斥：`text` 键存在时只按文本处理
/// （即使值不是字符串或为空）。
fn partToEvents(allocator: Allocator, part: Part, index: u32, out: *std.ArrayListUnmanaged(ir.StreamEvent)) Allocator.Error!void {
    if (part.text != null) {
        if (presentText(part.text)) |text| {
            if (text.len != 0) {
                try out.append(allocator, .{ .text_delta = .{
                    .index = index,
                    .text = try codec_kit.dupe(allocator, text),
                } });
            }
        }
        return;
    }
    if (part.function_call) |call| {
        const name = optionalString(call, "name");
        try out.append(allocator, .{
            .tool_call_start = .{
                .index = index,
                // 确定性的合成 id（不是 uuid）：重放同一条流必须得到相同的 id。
                .id = try std.fmt.allocPrint(allocator, "gemini_call_{d}", .{index}),
                .name = try codec_kit.dupe(allocator, name orelse ""),
            },
        });
        // Gemini 的 args 是完整对象（不是增量）：作为一个完整 delta 发出。
        if (codec_kit.field(call, "args")) |args| {
            try out.append(allocator, .{ .tool_call_delta = .{
                .index = index,
                .arguments_delta = try codec_kit.encodeValue(allocator, args),
            } });
        }
    }
}

fn containsToolUse(blocks: []const ir.ContentBlock) bool {
    for (blocks) |block| {
        if (block == .tool_use) return true;
    }
    return false;
}

fn decodeUsage(value: Value) ir.Usage {
    const thoughts = optionalU64(value, "thoughtsTokenCount");
    return .{
        // `promptTokenCount` 已包含缓存内容，因此它是总量。
        .prompt_tokens = optionalU64(value, "promptTokenCount") orelse 0,
        // Gemini 把思考 token 报在 `candidatesTokenCount` 之外；需要加回
        // （饱和加法：畸形上游不得导致回绕）。
        .completion_tokens = (optionalU64(value, "candidatesTokenCount") orelse 0) +| (thoughts orelse 0),
        .cached_tokens = optionalU64(value, "cachedContentTokenCount"),
        // Gemini 没有独立的缓存写入计数器。
        .cache_creation_tokens = null,
        .reasoning_tokens = thoughts,
    };
}

// ============================================================================
// 编码侧线上形状
// ============================================================================

fn encodeContent(allocator: Allocator, role: []const u8, blocks: []const ir.ContentBlock) Allocator.Error!JsonObjectBuilder {
    var out = JsonObjectBuilder.init(allocator);
    try out.text("role", role);
    var parts = JsonArrayBuilder.init(allocator);
    for (blocks) |block| try parts.append(try partToValue(allocator, block));
    try out.put("parts", parts.value());
    return out;
}

/// IR 块 → Gemini part。part 是只含一个载荷的对象；`Unknown` 逃生
/// 舱原样重新发送保留的原始 JSON。
fn partToValue(allocator: Allocator, block: ir.ContentBlock) Allocator.Error!Value {
    switch (block) {
        .text => |text| {
            var part = JsonObjectBuilder.init(allocator);
            try part.text("text", text);
            return part.value();
        },
        .tool_use => |tool| {
            var call = JsonObjectBuilder.init(allocator);
            try call.text("name", tool.name);
            try call.put("args", tool.input);
            var part = JsonObjectBuilder.init(allocator);
            try part.put("functionCall", call.value());
            return part.value();
        },
        .tool_result => |result| {
            var response = JsonObjectBuilder.init(allocator);
            try response.text("content", result.content);
            var call = JsonObjectBuilder.init(allocator);
            // Gemini 不回显 id；线上形状把这个名字硬编码（不要
            // “修复” —— 下游消费者目前收到的正是这个值）。
            try call.text("name", "unknown");
            try call.put("response", response.value());
            var part = JsonObjectBuilder.init(allocator);
            try part.put("functionResponse", call.value());
            return part.value();
        },
        .image => |image| {
            var inline_payload = JsonObjectBuilder.init(allocator);
            // 编码器发出 proto 风格的 `snake_case` 键；解码器
            // 接受两种拼写。
            try inline_payload.text("mime_type", image.media_type);
            try inline_payload.text("data", image.data);
            var part = JsonObjectBuilder.init(allocator);
            try part.put("inline_data", inline_payload.value());
            return part.value();
        },
        // Gemini 没有 thinking / refusal part 类型；降级为纯文本，
        // 以免内容丢失。
        .thinking => |text| {
            var part = JsonObjectBuilder.init(allocator);
            try part.text("text", text);
            return part.value();
        },
        .refusal => |text| {
            var part = JsonObjectBuilder.init(allocator);
            try part.text("text", text);
            return part.value();
        },
        .unknown => |raw| return raw,
    }
}

// ============================================================================
// 流式编码器
// ============================================================================

const ToolCall = struct {
    index: u32,
    name: []const u8,
    args: std.ArrayListUnmanaged(u8) = .empty,
};

/// 混入每条流 id 的进程内计数器（std 没有环境随机数生成器）。
var stream_sequence = std.atomic.Value(u64).init(0);

/// Gemini 流编码器：整条流复用一个 chunk id，并累积
/// functionCall 参数。
///
/// Gemini 的 `functionCall.args` 是**完整对象**（不是增量
/// 片段），因此 IR 工具调用片段会在这里累积，并在结束时发出一个完整的
/// functionCall part。这种累积状态是编码侧必须有状态的第二个原因
/// （第一个原因是 id 复用）。
const GeminiStreamEncoder = struct {
    allocator: Allocator,
    id: []const u8,
    model: []const u8,
    /// 按 index 累积的工具调用：名称与组装后的参数字符串。
    tools: std.ArrayListUnmanaged(ToolCall) = .empty,
    /// 收尾帧是否已经发出。
    finished: bool = false,

    fn init(allocator: Allocator) Allocator.Error!*GeminiStreamEncoder {
        const self = try allocator.create(GeminiStreamEncoder);

        // 整条流只生成一次并复用的 id（旧实现
        // 每个 chunk 都生成新的 uuid —— G1 记录的反例）。
        var bytes: [16]u8 = undefined;
        // Zig 0.17 的 std 没有环境墙钟/全局 CSPRNG，因此这些近似 v4 的
        // 字节来自进程内计数器与实例地址的混合。
        const sequence = stream_sequence.fetchAdd(1, .monotonic);
        std.mem.writeInt(u64, bytes[0..8], sequence, .little);
        std.mem.writeInt(u64, bytes[8..16], @as(u64, @intFromPtr(self)) ^ (sequence *% 0x9e37_79b9_7f4a_7c15), .little);
        const hex = std.fmt.bytesToHex(bytes, .lower);
        const id = try std.fmt.allocPrint(allocator, "chatcmpl-{s}", .{&hex});

        self.* = .{ .allocator = allocator, .id = id, .model = "" };
        return self;
    }

    pub fn deinit(self: *GeminiStreamEncoder) void {
        self.allocator.free(self.id);
        self.allocator.free(self.model);
        for (self.tools.items) |*tool| {
            self.allocator.free(tool.name);
            tool.args.deinit(self.allocator);
        }
        self.tools.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    /// 上游已经发出自己的终止帧：Gemini 没有需要屏蔽的独立
    /// 终止信号，因此这是空操作（Rust trait 默认实现）。
    pub fn markDone(_: *GeminiStreamEncoder) void {}

    fn findTool(self: *GeminiStreamEncoder, index: u32) ?*ToolCall {
        for (self.tools.items) |*tool| {
            if (tool.index == index) return tool;
        }
        return null;
    }

    fn requireTool(self: *GeminiStreamEncoder, index: u32) Allocator.Error!*ToolCall {
        if (self.findTool(index)) |tool| return tool;
        try self.tools.append(self.allocator, .{ .index = index, .name = "" });
        return &self.tools.items[self.tools.items.len - 1];
    }

    /// BTreeMap 的迭代顺序：按 index 升序。
    fn sortTools(self: *GeminiStreamEncoder) void {
        var i: usize = 1;
        while (i < self.tools.items.len) : (i += 1) {
            const current = self.tools.items[i];
            var j = i;
            while (j > 0 and self.tools.items[j - 1].index > current.index) : (j -= 1) {
                self.tools.items[j] = self.tools.items[j - 1];
            }
            self.tools.items[j] = current;
        }
    }

    /// Gemini 流式帧的形状：candidates[0].content.parts。
    fn candidatesFrame(self: *const GeminiStreamEncoder, allocator: Allocator, parts: Value, finish_reason: Value) Allocator.Error!Value {
        var content = JsonObjectBuilder.init(allocator);
        try content.text("role", "model");
        try content.put("parts", parts);

        var candidate = JsonObjectBuilder.init(allocator);
        try candidate.put("content", content.value());
        try candidate.number("index", 0);
        try candidate.put("finishReason", finish_reason);

        var candidates = JsonArrayBuilder.init(allocator);
        try candidates.map(candidate);

        var out = JsonObjectBuilder.init(allocator);
        try out.text("id", self.id);
        try out.text("model", self.model);
        try out.arr("candidates", candidates);
        return out.value();
    }

    pub fn encodeEvent(self: *GeminiStreamEncoder, allocator: Allocator, event: *const ir.StreamEvent) anyerror![][]const u8 {
        switch (event.*) {
            .message_start => |payload| {
                if (payload.id.len != 0) {
                    const next = try codec_kit.dupe(self.allocator, payload.id);
                    self.allocator.free(self.id);
                    self.id = next;
                }
                const next_model = try codec_kit.dupe(self.allocator, payload.model);
                self.allocator.free(self.model);
                self.model = next_model;
                return &.{};
            },
            .text_delta => |payload| {
                var part = JsonObjectBuilder.init(allocator);
                try part.text("text", payload.text);
                var parts = JsonArrayBuilder.init(allocator);
                try parts.map(part);
                return oneFrame(allocator, try self.candidatesFrame(allocator, parts.value(), .null));
            },
            .thinking_delta => |payload| {
                // Gemini 的思考内容放在 text part 中（thought
                // 标志是可选的）。
                var part = JsonObjectBuilder.init(allocator);
                try part.text("text", payload.text);
                try part.boolean("thought", true);
                var parts = JsonArrayBuilder.init(allocator);
                try parts.map(part);
                return oneFrame(allocator, try self.candidatesFrame(allocator, parts.value(), .null));
            },
            .tool_call_start => |payload| {
                if (self.findTool(payload.index) == null) {
                    const tool = try self.requireTool(payload.index);
                    tool.name = try codec_kit.dupe(self.allocator, payload.name);
                }
                // 参数尚未到达：Gemini 的 functionCall 必须携带完整
                // args，因此不发帧。
                return &.{};
            },
            .tool_call_delta => |payload| {
                const tool = try self.requireTool(payload.index);
                try tool.args.appendSlice(self.allocator, payload.arguments_delta);
                return &.{};
            },
            .message_delta => |payload| {
                const usage = payload.usage orelse return &.{};
                // usage 帧的 candidates 不能为空（旧的 `choices:
                // []` 形状是已记录的反例）；Gemini 的槽位是
                // candidates，因此 usage 与一个空 candidates 条目一起携带。
                var parts = JsonArrayBuilder.init(allocator);
                var frame = try self.candidatesFrame(allocator, parts.value(), .null);
                var frame_object = frame.object;
                try frame_object.put(allocator, "usageMetadata", try encodeUsageMetadata(allocator, usage));
                frame = .{ .object = frame_object };
                return oneFrame(allocator, frame);
            },
            .message_stop => |payload| {
                var frames = std.ArrayListUnmanaged([]const u8).empty;

                // 按 index 顺序一次性发出累积的工具调用。
                self.sortTools();
                var parts = JsonArrayBuilder.init(allocator);
                for (self.tools.items) |tool| {
                    const parsed: Value = std.json.parseFromSliceLeaky(Value, allocator, tool.args.items, .{}) catch try emptyObjectValue(allocator);
                    var call = JsonObjectBuilder.init(allocator);
                    try call.text("name", tool.name);
                    try call.put("args", parsed);
                    var part = JsonObjectBuilder.init(allocator);
                    try part.put("functionCall", call.value());
                    try parts.map(part);
                }

                if (parts.count() != 0) {
                    try frames.append(allocator, try sse.dataFrame(allocator, try self.candidatesFrame(allocator, parts.value(), .null)));
                }

                const finish_reason: Value = .{ .string = try geminiFinishReasonStr(allocator, payload.reason) };
                var empty_parts = JsonArrayBuilder.init(allocator);
                try frames.append(allocator, try sse.dataFrame(allocator, try self.candidatesFrame(allocator, empty_parts.value(), finish_reason)));

                self.finished = true;
                return frames.toOwnedSlice(allocator);
            },
            .raw => return &.{},
            .error_event => |payload| {
                var error_payload = JsonObjectBuilder.init(allocator);
                try error_payload.number("code", 500);
                try error_payload.text("message", payload.message);
                try error_payload.text("status", "INTERNAL");
                var frame = JsonObjectBuilder.init(allocator);
                try frame.put("error", error_payload.value());
                return oneFrame(allocator, frame.value());
            },
        }
    }

    pub fn finish(self: *GeminiStreamEncoder, allocator: Allocator) anyerror![][]const u8 {
        if (self.finished) return &.{};
        self.finished = true;
        // 流在没有 MessageStop 的情况下结束：补发一个 STOP 收尾帧，
        // 否则客户端会永远等待。
        var parts = JsonArrayBuilder.init(allocator);
        return oneFrame(allocator, try self.candidatesFrame(allocator, parts.value(), .{ .string = "STOP" }));
    }
};

fn oneFrame(allocator: Allocator, payload: Value) Allocator.Error![][]const u8 {
    const frames = try allocator.alloc([]const u8, 1);
    frames[0] = try sse.dataFrame(allocator, payload);
    return frames;
}

var instance: Codec = .{};

pub fn codec() format_codec.FormatCodec {
    return format_codec.FormatCodec.from(Codec, &instance);
}

const __colocated_test_namespace = @This();

// ---- 合并自 protocol-bridge/tests/gemini.zig ----
const test_protocol_bridge_tests_gemini = struct {
    // Gemini codec_ct 的行为测试。
    //
    // 除双向往返外，这些测试还钉住旧实现
    // （`adapter_ct::convert_gemini_event_to_openai`）的三个具体缺陷：`finish_reason`
    // 被原样透传、每个 chunk id 都新生成 uuid，以及 usage 帧中的 `choices`
    // 是空数组。三个用例都按旧行为必然失败的方式编写。

    const std_ct = @import("std");

    const adapter_ct = @import("adapter.zig");

    const gemini = __colocated_test_namespace;

    const ir_ct = @import("ir.zig");

    fn parseJson(allocator: Allocator, text: []const u8) Value {
        return std_ct.json.parseFromSliceLeaky(Value, allocator, text, .{}) catch unreachable;
    }

    /// 把编码器输出拆成 JSON 值序列。
    fn framesToValues(allocator: Allocator, frames: []const []const u8) ![]Value {
        var out = std_ct.ArrayListUnmanaged(Value).empty;
        for (frames) |frame| {
            var lines = std_ct.mem.splitScalar(u8, frame, '\n');
            while (lines.next()) |line| {
                if (!std_ct.mem.startsWith(u8, line, "data: ")) continue;
                const payload = line["data: ".len..];
                if (std_ct.json.parseFromSliceLeaky(Value, allocator, payload, .{})) |value| {
                    try out.append(allocator, value);
                } else |_| {}
                break;
            }
        }
        return out.toOwnedSlice(allocator);
    }

    fn objectAt(value: Value, key: []const u8) Value {
        return ir_ct.valueField(value, key) orelse .null;
    }

    fn arrayAt(value: Value, key: []const u8) []const Value {
        const list = ir_ct.valueArray(value, key) orelse return &.{};
        return list.items;
    }

    fn textAt(value: Value, key: []const u8) []const u8 {
        return ir_ct.valueString(value, key) orelse "";
    }

    // ---------- 请求方向 ----------

    // 请求双向往返：contents / systemInstruction / generationConfig / tools
    // 都必须保留。
    test "gemini 请求往返保留结构" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = gemini.codec();

        const body =
            \\{
            \\  "systemInstruction": {"parts": [{"text": "be brief"}]},
            \\  "contents": [
            \\    {"role": "user", "parts": [{"text": "hi"}]},
            \\    {"role": "model", "parts": [{"text": "hello"}]}
            \\  ],
            \\  "generationConfig": {
            \\    "temperature": 0.4,
            \\    "topP": 0.9,
            \\    "maxOutputTokens": 128,
            \\    "stopSequences": ["###"]
            \\  },
            \\  "tools": [{"functionDeclarations": [{
            \\    "name": "search",
            \\    "description": "find things",
            \\    "parameters": {"type": "object", "properties": {"q": {"type": "string"}}}
            \\  }]}]
            \\}
        ;

        const request = try codec_ct.decodeRequest(allocator, body);
        try std_ct.testing.expectEqual(@as(usize, 1), request.system.len);
        try std_ct.testing.expectEqualStrings("be brief", request.system[0].text);
        try std_ct.testing.expectEqual(@as(usize, 2), request.messages.len);
        try std_ct.testing.expectEqual(ir_ct.Role.user, request.messages[0].role);
        try std_ct.testing.expectEqual(ir_ct.Role.assistant, request.messages[1].role);

        try std_ct.testing.expectEqual(@as(usize, 1), request.tools.len);
        try std_ct.testing.expectEqualStrings("search", request.tools[0].name);
        const properties = objectAt(request.tools[0].input_schema, "properties");
        const q = objectAt(properties, "q");
        try std_ct.testing.expectEqualStrings("string", textAt(q, "type"));

        const sampling = request.sampling.?;
        try std_ct.testing.expectEqual(@as(?f64, 0.4), sampling.temperature);
        try std_ct.testing.expectEqual(@as(?f64, 0.9), sampling.top_p);
        try std_ct.testing.expectEqual(@as(?u64, 128), sampling.max_tokens);
        try std_ct.testing.expect(ir_ct.valueEql(
            sampling.extra.get("stop").?,
            parseJson(allocator, "[\"###\"]"),
        ));

        // 编码回去：字段名必须恢复为 Gemini 的命名。
        const out = parseJson(allocator, try codec_ct.encodeRequest(allocator, &request));
        const system = objectAt(out, "systemInstruction");
        try std_ct.testing.expectEqualStrings("be brief", textAt(arrayAt(system, "parts")[0], "text"));
        const contents = arrayAt(out, "contents");
        try std_ct.testing.expectEqualStrings("user", textAt(contents[0], "role"));
        try std_ct.testing.expectEqualStrings("model", textAt(contents[1], "role"));
        const config = objectAt(out, "generationConfig");
        try std_ct.testing.expectEqual(@as(?i64, 128), ir_ct.valueInt(config, "maxOutputTokens"));
        try std_ct.testing.expectEqual(@as(f64, 0.9), ir_ct.valueFloat(config, "topP").?);
        const stop_sequences = arrayAt(config, "stopSequences");
        try std_ct.testing.expectEqual(@as(usize, 1), stop_sequences.len);
        try std_ct.testing.expectEqualStrings("###", stop_sequences[0].string);
        const declaration = arrayAt(arrayAt(out, "tools")[0], "functionDeclarations")[0];
        try std_ct.testing.expectEqualStrings("object", textAt(objectAt(declaration, "parameters"), "type"));
    }

    // functionCall 与 inline_data 都必须解码为结构化块，不能当作纯文本。
    test "gemini 请求解码 functionCall 与 inline_data 部分" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = gemini.codec();

        const body =
            \\{"contents": [{"role": "model", "parts": [
            \\  {"functionCall": {"name": "search", "args": {"q": "x"}}},
            \\  {"inline_data": {"mime_type": "image/png", "data": "AAAB"}}
            \\]}]}
        ;

        const request = try codec_ct.decodeRequest(allocator, body);
        const content = request.messages[0].content;

        var found_tool = false;
        var found_image = false;
        for (content) |block| switch (block) {
            .tool_use => |tool| {
                if (std_ct.mem.eql(u8, tool.name, "search") and
                    ir_ct.valueEql(tool.input, parseJson(allocator, "{\"q\":\"x\"}"))) found_tool = true;
            },
            .image => |image| {
                if (std_ct.mem.eql(u8, image.media_type, "image/png") and
                    std_ct.mem.eql(u8, image.data, "AAAB")) found_image = true;
            },
            else => {},
        };
        try std_ct.testing.expect(found_tool);
        try std_ct.testing.expect(found_image);
    }

    // ---------- 缺陷 1：finish_reason 映射 ----------

    // **硬反例**：Gemini 的 finishReason 是大写枚举，必须映射为 IR 的
    // 语义值，不能原样透传（旧实现直接赋值，所以客户端收到 "STOP"）。
    test "gemini 映射 finishReason 而非原样透传" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = gemini.codec();

        const cases = [_]struct { raw: []const u8, expected: ir_ct.StopReason }{
            .{ .raw = "STOP", .expected = .stop },
            .{ .raw = "MAX_TOKENS", .expected = .length },
            .{ .raw = "SAFETY", .expected = .content_filter },
            .{ .raw = "RECITATION", .expected = .content_filter },
            .{ .raw = "MALFORMED_FUNCTION_CALL", .expected = .tool_use },
        };

        for (cases) |case| {
            const body = try std_ct.fmt.allocPrint(
                allocator,
                "{{\"candidates\":[{{\"content\":{{\"role\":\"model\",\"parts\":[{{\"text\":\"x\"}}]}},\"finishReason\":\"{s}\"}}],\"usageMetadata\":{{\"promptTokenCount\":1,\"candidatesTokenCount\":1}}}}",
                .{case.raw},
            );

            const response = try codec_ct.decodeResponse(allocator, body);
            try std_ct.testing.expectEqual(
                std_ct.meta.activeTag(case.expected),
                std_ct.meta.activeTag(response.stop_reason),
            );
            try std_ct.testing.expect(std_ct.meta.activeTag(response.stop_reason) != .other);
        }
    }

    // 流式路径也必须映射：旧的流式分支同样原样发出
    // finish_reason。
    test "gemini 流式映射 finishReason" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = gemini.codec();

        const frame =
            \\{"candidates": [{
            \\  "content": {"role": "model", "parts": [{"text": "done"}]},
            \\  "finishReason": "MAX_TOKENS"
            \\}]}
        ;

        const events = try codec_ct.decodeEvent(allocator, frame);
        var stop: ?ir_ct.StopReason = null;
        for (events) |event| switch (event) {
            .message_stop => |payload| stop = payload.reason,
            else => {},
        };
        try std_ct.testing.expectEqual(ir_ct.StopReason.length, stop.?);
    }

    // ---------- 缺陷 2：稳定的 id ----------

    // **硬反例**：chunk id 在整条流中复用。旧实现每个 chunk 都调用
    // `Uuid::new_v4()`，所以客户端与流式计费聚合会把一次补全
    // 当成多个响应。
    test "gemini 编码器在流中保持 id 稳定" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = gemini.codec();

        const encoder = try codec_ct.streamEncoder(allocator);
        defer encoder.deinit();

        var frames = std_ct.ArrayListUnmanaged([]const u8).empty;
        const start = ir_ct.StreamEvent{ .message_start = .{ .id = "chatcmpl-fixed", .model = "gemini-3" } };
        try frames.appendSlice(allocator, try encoder.encodeEvent(allocator, &start));
        for ([_][]const u8{ "a", "b", "c", "d" }) |text| {
            const delta = ir_ct.StreamEvent{ .text_delta = .{ .index = 0, .text = text } };
            try frames.appendSlice(allocator, try encoder.encodeEvent(allocator, &delta));
        }
        const stop = ir_ct.StreamEvent{ .message_stop = .{ .reason = .stop } };
        try frames.appendSlice(allocator, try encoder.encodeEvent(allocator, &stop));

        var ids = std_ct.ArrayListUnmanaged([]const u8).empty;
        for (try framesToValues(allocator, frames.items)) |value| {
            if (ir_ct.valueString(value, "id")) |id| try ids.append(allocator, id);
        }
        try std_ct.testing.expect(ids.items.len >= 4);
        for (ids.items) |id| try std_ct.testing.expectEqualStrings("chatcmpl-fixed", id);
    }

    // ---------- 缺陷 3：usage 帧形状 ----------

    // **硬反例**：usage 帧不能是 `choices: []`（旧行为，
    // 大多数客户端都会拒绝）。
    test "gemini usage 帧携带 usageMetadata" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = gemini.codec();

        const encoder = try codec_ct.streamEncoder(allocator);
        defer encoder.deinit();

        const delta = ir_ct.StreamEvent{ .message_delta = .{ .usage = .{
            .prompt_tokens = 8,
            .completion_tokens = 5,
        } } };
        const frames = try encoder.encodeEvent(allocator, &delta);

        var usage_frame: ?Value = null;
        for (try framesToValues(allocator, frames)) |value| {
            if (ir_ct.valueField(value, "usageMetadata") != null) usage_frame = value;
        }
        const frame = usage_frame.?;
        const usage = objectAt(frame, "usageMetadata");
        try std_ct.testing.expectEqual(@as(?i64, 8), ir_ct.valueInt(usage, "promptTokenCount"));
        try std_ct.testing.expectEqual(@as(?i64, 5), ir_ct.valueInt(usage, "candidatesTokenCount"));
        try std_ct.testing.expectEqual(@as(?i64, 13), ir_ct.valueInt(usage, "totalTokenCount"));

        // 帧必须携带 candidates 数组（结构完整），而不是空的 choices。
        try std_ct.testing.expect(ir_ct.valueField(frame, "candidates").? == .array);
    }

    // ---------- 非流式响应 ----------

    test "gemini 响应解码映射 parts 与 usageMetadata" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = gemini.codec();

        const body =
            \\{"candidates": [{
            \\  "content": {"role": "model", "parts": [
            \\    {"text": "calling a tool"},
            \\    {"functionCall": {"name": "search", "args": {"q": "z"}}}
            \\  ]},
            \\  "finishReason": "STOP"
            \\}],
            \\"usageMetadata": {
            \\  "promptTokenCount": 6,
            \\  "candidatesTokenCount": 3,
            \\  "cachedContentTokenCount": 2
            \\}}
        ;

        const response = try codec_ct.decodeResponse(allocator, body);
        try std_ct.testing.expectEqual(@as(u64, 6), response.usage.prompt_tokens);
        try std_ct.testing.expectEqual(@as(u64, 3), response.usage.completion_tokens);
        try std_ct.testing.expectEqual(@as(?u64, 2), response.usage.cached_tokens);

        var found_tool = false;
        for (response.outputs) |block| switch (block) {
            .tool_use => |tool| {
                if (std_ct.mem.eql(u8, tool.name, "search")) found_tool = true;
            },
            else => {},
        };
        try std_ct.testing.expect(found_tool);
    }

    test "gemini 响应编码使用 gemini 字段名" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = gemini.codec();

        const response = ir_ct.LlmResponse{
            .id = "r1",
            .model = "gemini-3",
            .outputs = &.{ir_ct.ContentBlock{ .text = "hi" }},
            .usage = .{ .prompt_tokens = 2, .completion_tokens = 3 },
            .stop_reason = .stop,
        };

        const out = parseJson(allocator, try codec_ct.encodeResponse(allocator, &response));
        const candidate = arrayAt(out, "candidates")[0];
        try std_ct.testing.expectEqualStrings("model", textAt(objectAt(candidate, "content"), "role"));
        try std_ct.testing.expectEqualStrings("STOP", textAt(candidate, "finishReason"));
        const usage = objectAt(out, "usageMetadata");
        try std_ct.testing.expectEqual(@as(?i64, 2), ir_ct.valueInt(usage, "promptTokenCount"));
        try std_ct.testing.expectEqual(@as(?i64, 3), ir_ct.valueInt(usage, "candidatesTokenCount"));
    }

    // ---------- 流式解码 ----------

    // 每个 part 都必须有独立的 index：全部设为 0 会让按 index 归属的下游格式
    // 互相覆盖。
    test "gemini 为多个 part 分配不同索引" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = gemini.codec();

        const frame =
            \\{"candidates": [{
            \\  "content": {"role": "model", "parts": [
            \\    {"text": "first"},
            \\    {"text": "second"}
            \\  ]}
            \\}]}
        ;

        const events = try codec_ct.decodeEvent(allocator, frame);
        var indices = std_ct.ArrayListUnmanaged(u32).empty;
        for (events) |event| switch (event) {
            .text_delta => |payload| try indices.append(allocator, payload.index),
            else => {},
        };
        try std_ct.testing.expectEqual(@as(usize, 2), indices.items.len);
        try std_ct.testing.expect(indices.items[0] != indices.items[1]);
    }

    // 流式 functionCall 以完整对象到达，因此应产生一个
    // start（携带 name）以及一个完整的 args delta。
    test "gemini 事件解码生成 functionCall 起始及参数事件" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = gemini.codec();

        const frame =
            \\{"candidates": [{
            \\  "content": {"role": "model", "parts": [
            \\    {"functionCall": {"name": "search", "args": {"q": "y"}}}
            \\  ]}
            \\}]}
        ;

        const events = try codec_ct.decodeEvent(allocator, frame);

        var start_id: ?[]const u8 = null;
        var start_name: ?[]const u8 = null;
        var arguments: ?[]const u8 = null;
        for (events) |event| switch (event) {
            .tool_call_start => |payload| {
                start_id = payload.id;
                start_name = payload.name;
            },
            .tool_call_delta => |payload| arguments = payload.arguments_delta,
            else => {},
        };

        try std_ct.testing.expectEqualStrings("search", start_name.?);
        try std_ct.testing.expect(std_ct.mem.startsWith(u8, start_id.?, "gemini_call_"));

        const parsed = parseJson(allocator, arguments.?);
        try std_ct.testing.expectEqualStrings("y", textAt(parsed, "q"));
    }

    // 非 JSON / 控制帧不得产生错误。
    test "gemini 事件解码忽略噪声帧" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = gemini.codec();

        for ([_][]const u8{ "", "[DONE]", "not json", "{\"no_candidates\":1}" }) |frame| {
            const events = try codec_ct.decodeEvent(allocator, frame);
            try std_ct.testing.expectEqual(@as(usize, 0), events.len);
        }
    }

    // ---------- 流式编码 ----------

    // 工具参数一直累积到结束，然后发出完整的 functionCall
    // （Gemini 的 args 是完整对象，不是 delta）。
    test "gemini 编码器在停止前累积工具参数" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = gemini.codec();

        const encoder = try codec_ct.streamEncoder(allocator);
        defer encoder.deinit();

        var out = std_ct.ArrayListUnmanaged([]const u8).empty;
        const start = ir_ct.StreamEvent{ .tool_call_start = .{ .index = 0, .id = "call_1", .name = "search" } };
        try out.appendSlice(allocator, try encoder.encodeEvent(allocator, &start));
        const first = ir_ct.StreamEvent{ .tool_call_delta = .{ .index = 0, .arguments_delta = "{\"q\":" } };
        try out.appendSlice(allocator, try encoder.encodeEvent(allocator, &first));
        const second = ir_ct.StreamEvent{ .tool_call_delta = .{ .index = 0, .arguments_delta = "\"w\"}" } };
        try out.appendSlice(allocator, try encoder.encodeEvent(allocator, &second));

        // 参数完整之前不得发出 functionCall（半个 JSON 文档会使
        // Gemini 客户端解析失败）。
        for (try framesToValues(allocator, out.items)) |value| {
            const candidates = arrayAt(value, "candidates");
            if (candidates.len == 0) continue;
            for (arrayAt(objectAt(candidates[0], "content"), "parts")) |part| {
                try std_ct.testing.expect(ir_ct.valueField(part, "functionCall") == null);
            }
        }

        const stop = ir_ct.StreamEvent{ .message_stop = .{ .reason = .tool_use } };
        const finish = try encoder.encodeEvent(allocator, &stop);

        var function_call: ?Value = null;
        for (try framesToValues(allocator, finish)) |value| {
            const candidates = arrayAt(value, "candidates");
            if (candidates.len == 0) continue;
            for (arrayAt(objectAt(candidates[0], "content"), "parts")) |part| {
                if (ir_ct.valueField(part, "functionCall") != null) function_call = part;
            }
        }
        const call = objectAt(function_call.?, "functionCall");
        try std_ct.testing.expectEqualStrings("search", textAt(call, "name"));
        try std_ct.testing.expectEqualStrings("w", textAt(objectAt(call, "args"), "q"));
    }

    // 流中断时，finish 必须补发收尾帧；重复调用必须幂等。
    test "gemini 编码器 finish 补齐收尾且幂等" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = gemini.codec();

        const encoder = try codec_ct.streamEncoder(allocator);
        defer encoder.deinit();

        const delta = ir_ct.StreamEvent{ .text_delta = .{ .index = 0, .text = "x" } };
        _ = try encoder.encodeEvent(allocator, &delta);

        const out = try encoder.finish(allocator);
        var saw_stop = false;
        for (try framesToValues(allocator, out)) |value| {
            const candidates = arrayAt(value, "candidates");
            if (candidates.len == 0) continue;
            if (ir_ct.valueString(candidates[0], "finishReason")) |reason| {
                if (std_ct.mem.eql(u8, reason, "STOP")) saw_stop = true;
            }
        }
        try std_ct.testing.expect(saw_stop);

        const again = try encoder.finish(allocator);
        try std_ct.testing.expectEqual(@as(usize, 0), again.len);
    }

    test "gemini 编解码器报告 gemini 格式" {
        try std_ct.testing.expectEqual(adapter_ct.Protocol.gemini, gemini.codec().format());
    }

    test "usage 往返保留 thoughtsTokenCount" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = gemini.codec();

        const body =
            \\{"candidates": [{
            \\  "content": {"role": "model", "parts": [{"text": "hi"}]},
            \\  "finishReason": "STOP",
            \\  "index": 0
            \\}],
            \\"usageMetadata": {
            \\  "promptTokenCount": 10,
            \\  "candidatesTokenCount": 20,
            \\  "thoughtsTokenCount": 7
            \\}}
        ;

        const response = try codec_ct.decodeResponse(allocator, body);
        // IR completion 是输出总量：20 个 candidates + 7 个 thoughts。
        try std_ct.testing.expectEqual(@as(u64, 27), response.usage.completion_tokens);
        try std_ct.testing.expectEqual(@as(?u64, 7), response.usage.reasoning_tokens);

        // Gemini 往返：candidatesTokenCount 再次排除思考 token。
        const out = parseJson(allocator, try codec_ct.encodeResponse(allocator, &response));
        const usage = objectAt(out, "usageMetadata");
        try std_ct.testing.expectEqual(@as(?i64, 20), ir_ct.valueInt(usage, "candidatesTokenCount"));
        try std_ct.testing.expectEqual(@as(?i64, 7), ir_ct.valueInt(usage, "thoughtsTokenCount"));
        // 总量 = prompt + completion = prompt + candidates + thoughts。
        try std_ct.testing.expectEqual(@as(?i64, 37), ir_ct.valueInt(usage, "totalTokenCount"));
    }
};
test {
    std.testing.refAllDecls(test_protocol_bridge_tests_gemini);
}
