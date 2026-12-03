//! Claude（Anthropic Messages）格式编解码器 —— IR ↔ `/v1/messages`（WP3）。
//!
//! 单格式双向编解码：`decode_*` 把 Claude 形状解析成 IR，`encode_*` 把 IR 渲染回
//! Claude 形状。新增格式只需再实现一个 `FormatCodec`，而不是为每对已有格式各写
//! 一个方向转换器。
//!
//! ## 线上的宽松解码契约
//!
//! Rust 侧每个字段都由 `Lenient` 包裹：类型不匹配一律降级为默认值，永不使整个
//! 请求失败；未建模的顶层字段落进 `extra` 原样带回。`Present` 区分“键缺失”与
//! “键存在且为显式 null”：`tool_use.input` 缺失→`{}`、显式 null→`null`；
//! `thinking` 缺失时回退到 `text`，但显式 null 会挡住回退。未知块/事件保留原始
//! JSON（`unknown` / `raw` 逃生舱），同协议往返字节保真。
//!
//! ## G1 三个既有缺陷的修复（不可回退）
//!
//! 1. `content_block_start` 必须发出 `ToolCallStart`（id/name 只在此帧出现），
//!    旧实现没有该分支，工具身份被静默丢弃；
//! 2. `input_json_delta` 的 index 必须取事件自身的值，旧实现硬编码 0，导致并行
//!    工具调用的片段互相覆盖；
//! 3. `message_start` 里的输入 usage 必须转成 `MessageDelta`，旧实现直接丢弃，
//!    计量漏掉提示侧 token。
//!
//! 只有**编码侧**需要跨事件状态（按块索引插入 `content_block_start` /
//! `content_block_stop` 边界帧）；逐事件解码保持无状态。

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

const adapter = @import("adapter.zig");
const ir = @import("ir.zig");
const codec_kit = @import("codec_kit.zig");
const format_codec = @import("format_codec.zig");
const sse = @import("sse.zig");

/// Claude `max_tokens` 是必填项；IR 没带时用此默认值（否则上游直接 400）。
fn eq(left: []const u8, right: []const u8) bool {
    return std.mem.eql(u8, left, right);
}

/// Claude 帧收集器：每个 IR 事件可以产出零到多帧。
const Frames = struct {
    list: std.ArrayListUnmanaged([]const u8) = .empty,

    fn append(self: *Frames, allocator: Allocator, frame: []const u8) Allocator.Error!void {
        try self.list.append(allocator, frame);
    }
};

/// Claude 的格式标识与无状态编解码入口。
pub const Codec = struct {
    pub fn format(_: *Codec) adapter.Protocol {
        return .anthropic;
    }

    /// Claude 请求体 → IR。非法 JSON 或数组/标量身体解码失败；对象身体中的
    /// 每个字段都是宽松读取，因此不会因类型不匹配而失败。
    pub fn decodeRequest(_: *Codec, allocator: Allocator, body: []const u8) anyerror!ir.LlmRequest {
        const root = try codec_kit.decodeBody(allocator, body);
        if (root != .object) return error.DecodeFailed;
        return requestFromValue(allocator, root);
    }

    /// IR → Claude 请求体。先渲染建模字段，再把未建模字段填入缺失键（建模字段优先）。
    pub fn encodeRequest(_: *Codec, allocator: Allocator, request: *const ir.LlmRequest) anyerror![]const u8 {
        var out = codec_kit.JsonObjectBuilder.init(allocator);
        try out.text("model", request.model);

        // 空系统提示槽位整体省略；非空时即使是单块也用数组形式。
        if (request.system.len != 0) {
            var system = codec_kit.JsonArrayBuilder.init(allocator);
            for (request.system) |block| {
                var item = codec_kit.JsonObjectBuilder.init(allocator);
                try item.text("type", "text");
                try item.text("text", block.text);
                try system.map(item);
            }
            try out.arr("system", system);
        }

        // Claude 的 messages 始终以数组出现（即使为空）。
        var messages = codec_kit.JsonArrayBuilder.init(allocator);
        for (request.messages) |message| {
            var item = codec_kit.JsonObjectBuilder.init(allocator);
            try item.text("role", switch (message.role) {
                .assistant => "assistant",
                // Claude 只有 user/assistant；tool_result 装在 user 消息里。
                else => "user",
            });
            var blocks = codec_kit.JsonArrayBuilder.init(allocator);
            for (message.content) |block| try blocks.append(try blockToValue(allocator, block));
            try item.arr("content", blocks);
            try messages.map(item);
        }
        try out.arr("messages", messages);

        if (request.tools.len != 0) {
            var tools = codec_kit.JsonArrayBuilder.init(allocator);
            for (request.tools) |tool| {
                var item = codec_kit.JsonObjectBuilder.init(allocator);
                try item.text("name", tool.name);
                try item.putDupeValue("input_schema", tool.input_schema);
                // ToolDef.extra 刻意不输出，与旧编码器一致。
                try item.optText("description", tool.description);
                try tools.map(item);
            }
            try out.arr("tools", tools);
        }

        if (request.tool_choice) |choice| {
            if (try toolChoiceToValue(allocator, choice)) |value| try out.put("tool_choice", value);
        }

        // Anthropic 要求 max_tokens 必填；请求未给时用 4096 兜底。
        const max_tokens_fallback: u64 = 4096;
        var max_tokens: u64 = max_tokens_fallback;
        if (request.sampling) |sampling| max_tokens = sampling.max_tokens orelse max_tokens_fallback;
        try out.unsigned("max_tokens", max_tokens);
        if (request.sampling) |sampling| {
            try out.optReal("temperature", sampling.temperature);
            try out.optReal("top_p", sampling.top_p);
            // IR 把停止列表放在 sampling.extra 的 OpenAI 名字下；Claude 叫
            // stop_sequences，且单个字符串必须包成数组。
            if (sampling.extra.get("stop")) |stop| {
                switch (stop) {
                    .string => |text| {
                        var list = codec_kit.JsonArrayBuilder.init(allocator);
                        try list.text(text);
                        try out.arr("stop_sequences", list);
                    },
                    else => try out.putDupeValue("stop_sequences", stop),
                }
            }
        }
        try out.boolean("stream", request.stream);

        try codec_kit.applyExtraFields(allocator, &out.inner, request);
        return codec_kit.encodeObject(allocator, out.inner);
    }

    /// Claude 非流式响应 → IR。上游是敌意输入：非对象身体或字段类型错误都降级
    /// 为空 IR（包括缺失 stop_reason 时读作 Stop），绝不失败。
    pub fn decodeResponse(_: *Codec, allocator: Allocator, body: []const u8) anyerror!ir.LlmResponse {
        const root = try codec_kit.decodeBody(allocator, body);
        return responseFromValue(allocator, root);
    }

    /// IR → Claude 非流式响应体。usage 由与流帧共用的 encodeUsage 构造。
    pub fn encodeResponse(_: *Codec, allocator: Allocator, response: *const ir.LlmResponse) anyerror![]const u8 {
        var out = codec_kit.JsonObjectBuilder.init(allocator);
        try out.text("id", response.id);
        try out.text("type", "message");
        try out.text("role", "assistant");
        try out.text("model", response.model);
        var blocks = codec_kit.JsonArrayBuilder.init(allocator);
        for (response.outputs) |block| try blocks.append(try blockToValue(allocator, block));
        try out.arr("content", blocks);
        try out.text("stop_reason", stopReasonText(response.stop_reason));
        try out.put("usage", try encodeUsage(allocator, &response.usage));
        return codec_kit.encodeValue(allocator, out.value());
    }

    /// 一个完整 SSE 帧的 data 载荷 → IR 事件（无状态，1:1）。
    /// 流里混有非 JSON 控制帧（空帧、`[DONE]`、ping），静默跳过而不是让整条流失败。
    pub fn decodeEvent(_: *Codec, allocator: Allocator, data: []const u8) anyerror![]const ir.StreamEvent {
        const parsed = std.json.parseFromSliceLeaky(Value, allocator, data, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return &.{},
        };
        return eventIntoEvents(allocator, parsed);
    }

    pub fn streamEncoder(_: *Codec, allocator: Allocator) anyerror!format_codec.StreamEncoder {
        const encoder = try allocator.create(ClaudeStreamEncoder);
        encoder.* = ClaudeStreamEncoder.init(allocator);
        return format_codec.StreamEncoder.from(ClaudeStreamEncoder, encoder);
    }
};

var instance: Codec = .{};

pub fn codec() format_codec.FormatCodec {
    return format_codec.FormatCodec.from(Codec, &instance);
}

// ============================================================================
// usage 与 stop reason 词汇表
// ============================================================================

/// IR usage → Claude `message_delta` 帧的 usage。
///
/// Claude 通常在 message_start 报输入、message_delta 报输出；IR 只有一份合并后的
/// Usage，且 delta 到达时 message_start 已发出，所以在已知时把输入侧镜像到这里。
/// 纯输出 delta（prompt_tokens == 0）只保留 output_tokens，不谎报 0 个非缓存输入。
fn encodeDeltaUsage(allocator: Allocator, usage: *const ir.Usage) Allocator.Error!Value {
    var value = try encodeUsage(allocator, usage);
    if (usage.prompt_tokens == 0 and value == .object) {
        _ = value.object.orderedRemove("input_tokens");
        _ = value.object.orderedRemove("cache_read_input_tokens");
        _ = value.object.orderedRemove("cache_creation_input_tokens");
    }
    return value;
}

/// IR usage → Claude `usage` 对象。IR 的 prompt 是总量、缓存是子集；Claude 把缓存
/// 报在 `input_tokens` 之外，所以要把子集减回去，并对畸形上游做饱和处理。
fn encodeUsage(allocator: Allocator, usage: *const ir.Usage) Allocator.Error!Value {
    var out = codec_kit.JsonObjectBuilder.init(allocator);
    const cached = usage.cached_tokens orelse 0;
    const created = usage.cache_creation_tokens orelse 0;
    try out.unsigned("input_tokens", usage.prompt_tokens -| cached -| created);
    try out.unsigned("output_tokens", usage.completion_tokens);
    if (usage.cached_tokens) |value| try out.unsigned("cache_read_input_tokens", value);
    if (usage.cache_creation_tokens) |value| try out.unsigned("cache_creation_input_tokens", value);
    return out.value();
}

/// Claude usage 对象 → 归一化 IR：缓存 token 在 `input_tokens` 之外，解码时加回
/// prompt 总量（饱和加法，避免畸形上游回绕成巨大计数）。
fn usageFromValue(value: ?Value) ir.Usage {
    var out = ir.Usage{};
    const raw = value orelse return out;
    if (raw != .object) return out;
    const input = codec_kit.uintField(raw, "input_tokens") orelse 0;
    const output = codec_kit.uintField(raw, "output_tokens") orelse 0;
    const cached = codec_kit.uintField(raw, "cache_read_input_tokens");
    const created = codec_kit.uintField(raw, "cache_creation_input_tokens");
    out.prompt_tokens = input +| (cached orelse 0) +| (created orelse 0);
    out.completion_tokens = output;
    out.cached_tokens = cached;
    out.cache_creation_tokens = created;
    // Claude 把思考 token 计入 output_tokens，没有单独字段可提取。
    out.reasoning_tokens = null;
    return out;
}

/// Claude 停止原因 → IR。未知原因原样保留在 `other`。
fn stopReasonFromText(reason: []const u8) ir.StopReason {
    if (eq(reason, "end_turn") or eq(reason, "stop_sequence")) return .stop;
    if (eq(reason, "max_tokens")) return .length;
    if (eq(reason, "tool_use")) return .tool_use;
    if (eq(reason, "refusal")) return .content_filter;
    return .{ .other = reason };
}

/// IR 停止原因 → Claude 字符串。IR 的 error 在 Claude 里也表达为 end_turn。
fn stopReasonText(reason: ir.StopReason) []const u8 {
    return switch (reason) {
        .stop, .error_event => "end_turn",
        .length => "max_tokens",
        .tool_use => "tool_use",
        .content_filter => "refusal",
        .other => |text_value| text_value,
    };
}

// ============================================================================
// 请求解码（宽松 DTO 的 Zig 等价物）
// ============================================================================

/// serde 的 flatten 字段集合：这些键被建模字段消费，不会落进 `extra`。
/// `stop_sequences` / `top_k` 刻意不在其中：旧 KNOWN 列表从未排除它们，往返与
/// 跨格式转换必须继续看到原始键。
fn isKnownRequestKey(key: []const u8) bool {
    return eq(key, "model") or eq(key, "system") or eq(key, "messages") or
        eq(key, "tools") or eq(key, "temperature") or eq(key, "top_p") or
        eq(key, "max_tokens") or eq(key, "stream");
}

/// wire `tool_choice`（任意形状）→ IR。从 `extra` 里取，因此显式 JSON null
/// 也能活下来成为 `Raw(null)` —— “键存在且为 null” 与 “键缺失” 是两种线事实。
fn toolChoiceFromValue(value: Value) ?ir.ToolChoice {
    const kind = codec_kit.textField(value, "type") orelse return .{ .raw = value };
    if (eq(kind, "auto")) return .auto;
    if (eq(kind, "any")) return .required;
    if (eq(kind, "tool")) {
        // 名字缺失/类型错时整项降级为 None（对应 serde map 的 None）。
        return if (codec_kit.textField(value, "name")) |name| .{ .specific = name } else null;
    }
    if (eq(kind, "none")) return .none;
    // 未知形状原样保留，不静默降级成 auto。
    return .{ .raw = value };
}

/// IR → wire `tool_choice`。`none` 用省略表达（Claude 的 "none" 较新，省略更兼容）。
fn toolChoiceToValue(allocator: Allocator, choice: ir.ToolChoice) Allocator.Error!?Value {
    var out = codec_kit.JsonObjectBuilder.init(allocator);
    switch (choice) {
        .auto => try out.text("type", "auto"),
        .required => try out.text("type", "any"),
        .specific => |name| {
            try out.text("type", "tool");
            try out.text("name", name);
        },
        .none => return null,
        .raw => |raw| return try ir.deepDupe(allocator, raw),
    }
    return out.value();
}

/// 解码 `system`：字符串（包括空串）本身就是一个块；块数组的每项宽松读取，
/// 没有可用 `text` 的垃圾项被跳过而不影响兄弟项。
fn systemFromValue(allocator: Allocator, root: Value) Allocator.Error![]const ir.TextBlock {
    var out = std.ArrayListUnmanaged(ir.TextBlock).empty;
    const value = codec_kit.field(root, "system") orelse return &.{};
    switch (value) {
        .string => |text| try out.append(allocator, .{ .text = text }),
        .array => |parts| {
            for (parts.items) |part| {
                if (codec_kit.textField(part, "text")) |text| try out.append(allocator, .{ .text = text });
            }
        },
        else => {},
    }
    return out.toOwnedSlice(allocator);
}

/// 解码一条 message：Claude 只有 user/assistant；非 assistant 一律是 user。
fn messageFromValue(allocator: Allocator, raw: Value) Allocator.Error!ir.Message {
    const role: ir.Role = if (eq(codec_kit.textField(raw, "role") orelse "", "assistant")) .assistant else .user;
    var blocks = std.ArrayListUnmanaged(ir.ContentBlock).empty;
    if (codec_kit.field(raw, "content")) |content| {
        switch (content) {
            // 纯字符串是一个（哪怕为空的）文本块 —— Claude 的既有语义。
            .string => |text| try blocks.append(allocator, .{ .text = text }),
            .array => |items| {
                for (items.items) |item| try blocks.append(allocator, try blockFromValue(allocator, item));
            },
            else => {},
        }
    }
    return .{ .role = role, .content = try blocks.toOwnedSlice(allocator) };
}

/// `tool_result.content` 可以是字符串或块数组；文本统一抽取，数组项用换行连接。
/// 其他标量/对象按 serde_json 的 `Value::to_string()` 语义序列化。
fn resultText(allocator: Allocator, content: ?Value) Allocator.Error![]const u8 {
    const value = content orelse return "";
    return switch (value) {
        .string => |text| text,
        .array => |items| blk: {
            var parts = std.ArrayListUnmanaged([]const u8).empty;
            defer parts.deinit(allocator);
            for (items.items) |item| {
                if (codec_kit.textField(item, "text")) |text| try parts.append(allocator, text);
            }
            break :blk try std.mem.join(allocator, "\n", parts.items);
        },
        .null => "",
        else => try std.json.Stringify.valueAlloc(allocator, value, .{}),
    };
}

/// 解码一个内容块。`type` 未知时用 `unknown(raw)` 逃生舱保留整份原始 JSON；
/// 非对象块的 `type` 读取不到，也走同一条逃生路径。
fn blockFromValue(allocator: Allocator, raw: Value) Allocator.Error!ir.ContentBlock {
    const kind = codec_kit.textField(raw, "type") orelse return .{ .unknown = raw };
    if (eq(kind, "text")) {
        return .{ .text = codec_kit.textField(raw, "text") orelse "" };
    }
    if (eq(kind, "tool_use")) {
        // 键缺失 → `{}`；显式 null → 保留 null。
        const input = codec_kit.field(raw, "input") orelse Value{ .object = ObjectMap.empty };
        return .{ .tool_use = .{
            .id = codec_kit.textField(raw, "id") orelse "",
            .name = codec_kit.textField(raw, "name") orelse "",
            .input = input,
        } };
    }
    if (eq(kind, "tool_result")) {
        return .{ .tool_result = .{
            .tool_use_id = codec_kit.textField(raw, "tool_use_id") orelse "",
            .content = try resultText(allocator, codec_kit.field(raw, "content")),
        } };
    }
    if (eq(kind, "thinking")) {
        // `thinking` 优先、`text` 兜底；显式 null 挡住兜底，类型错也只读到空串。
        const chosen = codec_kit.field(raw, "thinking") orelse codec_kit.field(raw, "text");
        const text = if (chosen) |value| codec_kit.text(value) orelse "" else "";
        return .{ .thinking = text };
    }
    if (eq(kind, "image")) {
        const source = codec_kit.field(raw, "source") orelse .null;
        return .{ .image = .{
            .media_type = codec_kit.textField(source, "media_type") orelse "",
            .data = codec_kit.textField(source, "data") orelse "",
        } };
    }
    return .{ .unknown = raw };
}

/// `tools[]`：扁平的 `{name, description?, input_schema?}`；没有可用 name 的项被
/// 跳过（旧 filter_map 契约）。input_schema 同样区分缺失（`{}`）与显式 null。
fn toolFromValue(raw: Value) ?ir.ToolDef {
    const name = codec_kit.textField(raw, "name") orelse return null;
    const schema = codec_kit.field(raw, "input_schema") orelse Value{ .object = ObjectMap.empty };
    return .{
        .name = name,
        .description = codec_kit.textField(raw, "description"),
        .input_schema = schema,
        .extra = ObjectMap.empty,
    };
}

fn requestFromValue(allocator: Allocator, root: Value) Allocator.Error!ir.LlmRequest {
    var messages = std.ArrayListUnmanaged(ir.Message).empty;
    if (codec_kit.arrayField(root, "messages")) |items| {
        for (items.items) |item| try messages.append(allocator, try messageFromValue(allocator, item));
    }

    var tools = std.ArrayListUnmanaged(ir.ToolDef).empty;
    if (codec_kit.arrayField(root, "tools")) |items| {
        for (items.items) |item| {
            if (toolFromValue(item)) |tool| try tools.append(allocator, tool);
        }
    }

    var extra = ObjectMap.empty;
    if (root == .object) {
        var it = root.object.iterator();
        while (it.next()) |entry| {
            if (isKnownRequestKey(entry.key_ptr.*)) continue;
            try extra.put(
                allocator,
                try allocator.dupe(u8, entry.key_ptr.*),
                try ir.deepDupe(allocator, entry.value_ptr.*),
            );
        }
    }

    // tool_choice 在 IR 侧被建模，所以从 extra 中移除；通过“移除”而不是声明字段，
    // 才能保留显式 null → Raw(null) 的区分。
    var tool_choice: ?ir.ToolChoice = null;
    if (extra.get("tool_choice")) |value| tool_choice = toolChoiceFromValue(value);
    _ = extra.orderedRemove("tool_choice");

    var sampling_extra = ObjectMap.empty;
    if (extra.get("stop_sequences")) |stop| {
        try ir.putDupeValue(allocator, &sampling_extra, "stop", stop);
    }

    if (extra.get("top_k")) |top_k| {
        try ir.putDupeValue(allocator, &sampling_extra, "top_k", top_k);
    }

    return .{
        .model = codec_kit.textField(root, "model") orelse "",
        .messages = try messages.toOwnedSlice(allocator),
        .system = try systemFromValue(allocator, root),
        .tools = try tools.toOwnedSlice(allocator),
        .tool_choice = tool_choice,
        .sampling = try codec_kit.samplingParams(
            codec_kit.floatField(root, "temperature"),
            codec_kit.floatField(root, "top_p"),
            codec_kit.uintField(root, "max_tokens"),
            sampling_extra,
        ),
        .stream = codec_kit.boolField(root, "stream") orelse false,
        .extra = extra,
    };
}

// ============================================================================
// 输出块构造（bool/格式私有字段只声明一次）
// ============================================================================

/// 一个内容块 → Claude 线形状。Claude 没有 refusal 块，降级成 text 以免整条
/// 消息丢失；未知块把原始 JSON 原样输出，不重新打标签。
fn blockToValue(allocator: Allocator, block: ir.ContentBlock) Allocator.Error!Value {
    var out = codec_kit.JsonObjectBuilder.init(allocator);
    switch (block) {
        .text, .refusal => |text| {
            try out.text("type", "text");
            try out.text("text", text);
        },
        .tool_use => |tool| {
            try out.text("type", "tool_use");
            try out.text("id", tool.id);
            try out.text("name", tool.name);
            try out.putDupeValue("input", tool.input);
        },
        .tool_result => |result| {
            try out.text("type", "tool_result");
            try out.text("tool_use_id", result.tool_use_id);
            try out.text("content", result.content);
        },
        .thinking => |text| {
            try out.text("type", "thinking");
            try out.text("thinking", text);
        },
        .image => |image| {
            try out.text("type", "image");
            var source = codec_kit.JsonObjectBuilder.init(allocator);
            try source.text("type", "base64");
            try source.text("media_type", image.media_type);
            try source.text("data", image.data);
            try out.obj("source", source);
        },
        .unknown => |raw| return try ir.deepDupe(allocator, raw),
    }
    return out.value();
}

fn responseFromValue(allocator: Allocator, root: Value) Allocator.Error!ir.LlmResponse {
    var outputs = std.ArrayListUnmanaged(ir.ContentBlock).empty;
    if (codec_kit.field(root, "content")) |content| {
        switch (content) {
            .string => |text| try outputs.append(allocator, .{ .text = text }),
            .array => |items| {
                for (items.items) |item| try outputs.append(allocator, try blockFromValue(allocator, item));
            },
            else => {},
        }
    }
    const reason = codec_kit.textField(root, "stop_reason") orelse return .{
        .id = codec_kit.textField(root, "id") orelse "",
        .model = codec_kit.textField(root, "model") orelse "",
        .outputs = try outputs.toOwnedSlice(allocator),
        .usage = usageFromValue(codec_kit.field(root, "usage")),
        // 缺失 stop_reason 意味着 Stop。
        .stop_reason = .stop,
    };
    return .{
        .id = codec_kit.textField(root, "id") orelse "",
        .model = codec_kit.textField(root, "model") orelse "",
        .outputs = try outputs.toOwnedSlice(allocator),
        .usage = usageFromValue(codec_kit.field(root, "usage")),
        .stop_reason = stopReasonFromText(reason),
    };
}

// ============================================================================
// 流式事件解码（无状态，1:1）
// ============================================================================

/// 整帧 JSON → IR 事件。顶层 `type` 选分支；没有字符串标签的是控制噪声；
/// 未知事件整帧保留为 `Raw`，同协议转发时字节保真。
fn eventIntoEvents(allocator: Allocator, event: Value) Allocator.Error![]const ir.StreamEvent {
    const kind = codec_kit.textField(event, "type") orelse return &.{};
    if (eq(kind, "message_start")) {
        const message = codec_kit.field(event, "message") orelse .null;
        var out = std.ArrayListUnmanaged(ir.StreamEvent).empty;
        try out.append(allocator, .{ .message_start = .{
            .id = codec_kit.textField(message, "id") orelse "",
            .model = codec_kit.textField(message, "model") orelse "",
        } });
        // 输入 usage 只在这里出现；旧实现整块丢弃，计量漏掉提示侧 token。
        const usage = usageFromValue(codec_kit.field(message, "usage"));
        if (usage.prompt_tokens > 0 or usage.completion_tokens > 0) {
            try out.append(allocator, .{ .message_delta = .{ .usage = usage } });
        }
        return out.toOwnedSlice(allocator);
    }
    if (eq(kind, "content_block_start")) {
        const block = codec_kit.field(event, "content_block") orelse .null;
        if (!eq(codec_kit.textField(block, "type") orelse "", "tool_use")) return &.{};
        const out = try allocator.alloc(ir.StreamEvent, 1);
        out[0] = .{ .tool_call_start = .{
            .index = ir.eventIndex(codec_kit.intField(event, "index")),
            .id = codec_kit.textField(block, "id") orelse "",
            .name = codec_kit.textField(block, "name") orelse "",
        } };
        return out;
    }
    if (eq(kind, "content_block_delta")) {
        const delta = codec_kit.field(event, "delta") orelse .null;
        const delta_kind = codec_kit.textField(delta, "type") orelse "";
        const index = ir.eventIndex(codec_kit.intField(event, "index"));
        const out = try allocator.alloc(ir.StreamEvent, 1);
        if (eq(delta_kind, "text_delta")) {
            out[0] = .{ .text_delta = .{
                .index = index,
                .text = codec_kit.textField(delta, "text") orelse "",
            } };
        } else if (eq(delta_kind, "input_json_delta")) {
            // index 必须取事件自身的值：旧实现硬编码 0，并行工具调用互相覆盖。
            out[0] = .{ .tool_call_delta = .{
                .index = index,
                .arguments_delta = codec_kit.textField(delta, "partial_json") orelse "",
            } };
        } else if (eq(delta_kind, "thinking_delta")) {
            out[0] = .{ .thinking_delta = .{
                .index = index,
                .text = codec_kit.textField(delta, "thinking") orelse "",
            } };
        } else {
            // signature_delta / citations_delta 及未来的增量种类：整帧保留，不丢事件。
            out[0] = .{ .raw = .{ .data = event } };
        }
        return out;
    }
    if (eq(kind, "message_delta")) {
        var out = std.ArrayListUnmanaged(ir.StreamEvent).empty;
        const delta = codec_kit.field(event, "delta") orelse .null;
        if (codec_kit.textField(delta, "stop_reason")) |reason| {
            try out.append(allocator, .{ .message_stop = .{ .reason = stopReasonFromText(reason) } });
        }
        const usage = usageFromValue(codec_kit.field(event, "usage"));
        if (usage.prompt_tokens > 0 or usage.completion_tokens > 0) {
            try out.append(allocator, .{ .message_delta = .{ .usage = usage } });
        }
        return out.toOwnedSlice(allocator);
    }
    if (eq(kind, "error")) {
        const error_body = codec_kit.field(event, "error") orelse .null;
        const out = try allocator.alloc(ir.StreamEvent, 1);
        out[0] = .{ .error_event = .{
            .message = codec_kit.textField(error_body, "message") orelse "claude stream error",
        } };
        return out;
    }
    // 控制帧不携带 IR 可建模的载荷；终止由 SSE 的 [DONE] 或 EOF 表达。
    if (eq(kind, "content_block_stop") or eq(kind, "message_stop") or eq(kind, "ping")) return &.{};
    const out = try allocator.alloc(ir.StreamEvent, 1);
    out[0] = .{ .raw = .{ .data = event } };
    return out;
}

// ============================================================================
// 有状态流式编码器
// ============================================================================

const BlockKind = enum { text, thinking, tool };

/// 一个已打开块的状态。`opened` 记录边界帧是否已经发出；id/name 可能由后续
/// 事件补全，所以先存下来，真正发 `content_block_start` 时才定型。
const BlockState = struct {
    kind: BlockKind,
    opened: bool = false,
    id: []const u8,
    name: []const u8,
};

/// Claude 流编码器：持有块索引状态并插入 Claude 协议要求的边界帧。
///
/// Claude 的事件模型要求每块先 `content_block_start`、再若干 delta、最后
/// `content_block_stop`；IR 事件流没有这些边界（只有带 index 的 delta），
/// 所以编码器按需插入 —— 这也是“编码侧有状态”的原因。
const ClaudeStreamEncoder = struct {
    allocator: Allocator,
    id: ?[]const u8 = null,
    started: bool = false,
    blocks: std.AutoHashMap(u32, BlockState),
    stopped: bool = false,

    fn init(allocator: Allocator) ClaudeStreamEncoder {
        return .{ .allocator = allocator, .blocks = std.AutoHashMap(u32, BlockState).init(allocator) };
    }

    pub fn deinit(self: *ClaudeStreamEncoder) void {
        if (self.id) |id| self.allocator.free(id);
        var it = self.blocks.valueIterator();
        while (it.next()) |state| {
            self.allocator.free(state.id);
            self.allocator.free(state.name);
        }
        self.blocks.deinit();
        self.allocator.destroy(self);
    }

    fn setId(self: *ClaudeStreamEncoder, id: []const u8) Allocator.Error!void {
        const copy = try self.allocator.dupe(u8, id);
        if (self.id) |old| self.allocator.free(old);
        self.id = copy;
    }

    fn clearId(self: *ClaudeStreamEncoder) void {
        if (self.id) |old| self.allocator.free(old);
        self.id = null;
    }

    /// 进程内单调递增的 id 序号：Zig 0.17 的 std 没有全局熵源（随机数经 `Io`
    /// 获取），消息 id 只需要在本进程内唯一，因此用序号 + 实例地址播种 PRNG。
    var id_sequence = std.atomic.Value(u64).init(0);

    /// 必要时发出 `message_start`（IR 流可能没有显式的 MessageStart）。
    fn ensureStarted(self: *ClaudeStreamEncoder, allocator: Allocator, out: *Frames) Allocator.Error!void {
        if (self.started) return;
        self.started = true;
        if (self.id == null) {
            // Rust 侧是 uuid v4 的 simple 形式：16 字节的 32 位小写十六进制。
            const seed = id_sequence.fetchAdd(1, .monotonic) ^ @as(u64, @truncate(@intFromPtr(self)));
            var prng = std.Random.DefaultPrng.init(seed);
            var bytes: [16]u8 = undefined;
            prng.random().bytes(&bytes);
            const generated = try self.allocator.alloc(u8, 4 + 32);
            @memcpy(generated[0..4], "msg_");
            @memcpy(generated[4..], &std.fmt.bytesToHex(bytes, .lower));
            self.id = generated;
        }

        var usage = codec_kit.JsonObjectBuilder.init(allocator);
        try usage.unsigned("input_tokens", 0);
        try usage.unsigned("output_tokens", 0);

        var message = codec_kit.JsonObjectBuilder.init(allocator);
        try message.text("id", self.id.?);
        try message.text("type", "message");
        try message.text("role", "assistant");
        try message.text("model", "");
        try message.arr("content", codec_kit.JsonArrayBuilder.init(allocator));
        try message.nullField("stop_reason");
        try message.obj("usage", usage);

        var frame = codec_kit.JsonObjectBuilder.init(allocator);
        try frame.text("type", "message_start");
        try frame.obj("message", message);
        try out.append(allocator, try sse.eventFrame(allocator, "message_start", frame.value()));
    }

    /// 确保某个 index 的块已打开；只有首次调用产生 `content_block_start` 帧。
    /// 已经存在的块不会改变 kind，但 id/name 可以被后续事件补全。
    fn ensureBlock(
        self: *ClaudeStreamEncoder,
        allocator: Allocator,
        out: *Frames,
        index: u32,
        kind: BlockKind,
        id: []const u8,
        name: []const u8,
    ) Allocator.Error!void {
        const entry = try self.blocks.getOrPut(index);
        if (!entry.found_existing) {
            const new_id = self.allocator.dupe(u8, id) catch |err| {
                _ = self.blocks.remove(index);
                return err;
            };
            const new_name = self.allocator.dupe(u8, name) catch |err| {
                self.allocator.free(new_id);
                _ = self.blocks.remove(index);
                return err;
            };
            entry.value_ptr.* = .{ .kind = kind, .id = new_id, .name = new_name };
        } else {
            if (id.len != 0) {
                const copy = try self.allocator.dupe(u8, id);
                self.allocator.free(entry.value_ptr.id);
                entry.value_ptr.id = copy;
            }

            if (name.len != 0) {
                const copy = try self.allocator.dupe(u8, name);
                self.allocator.free(entry.value_ptr.name);
                entry.value_ptr.name = copy;
            }
        }

        if (entry.value_ptr.opened) return;
        entry.value_ptr.opened = true;

        var content = codec_kit.JsonObjectBuilder.init(allocator);
        switch (entry.value_ptr.kind) {
            .text => {
                try content.text("type", "text");
                try content.text("text", "");
            },
            .thinking => {
                try content.text("type", "thinking");
                try content.text("thinking", "");
            },
            .tool => {
                try content.text("type", "tool_use");
                if (entry.value_ptr.id.len == 0) {
                    // id 可能最终缺失；用占位符保证整个工具调用不被丢弃。
                    try content.text("id", try std.fmt.allocPrint(allocator, "toolu_{d}", .{index}));
                } else {
                    try content.text("id", entry.value_ptr.id);
                }
                try content.text("name", if (entry.value_ptr.name.len == 0) "unknown" else entry.value_ptr.name);
                try content.put("input", .{ .object = ObjectMap.empty });
            },
        }
        var frame = codec_kit.JsonObjectBuilder.init(allocator);
        try frame.text("type", "content_block_start");
        try frame.number("index", @intCast(index));
        try frame.put("content_block", content.value());
        try out.append(allocator, try sse.eventFrame(allocator, "content_block_start", frame.value()));
    }

    /// 单块的增量帧：必要时先发出 `content_block_start`。
    fn blockDelta(
        self: *ClaudeStreamEncoder,
        allocator: Allocator,
        out: *Frames,
        index: u32,
        kind: BlockKind,
        delta: Value,
    ) Allocator.Error!void {
        try self.ensureBlock(allocator, out, index, kind, "", "");
        var frame = codec_kit.JsonObjectBuilder.init(allocator);
        try frame.text("type", "content_block_delta");
        try frame.number("index", @intCast(index));
        try frame.put("delta", delta);
        try out.append(allocator, try sse.eventFrame(allocator, "content_block_delta", frame.value()));
    }

    /// 关闭所有仍打开的块。Rust 用 BTreeMap 按 index 升序遍历，这里显式排序保证
    /// `content_block_stop` 帧顺序一致。
    fn closeBlocks(self: *ClaudeStreamEncoder, allocator: Allocator, out: *Frames) Allocator.Error!void {
        var indices = std.ArrayListUnmanaged(u32).empty;
        defer indices.deinit(allocator);
        var it = self.blocks.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.opened) try indices.append(allocator, entry.key_ptr.*);
        }

        var i: usize = 1;
        while (i < indices.items.len) : (i += 1) {
            const value = indices.items[i];
            var j = i;
            while (j > 0 and indices.items[j - 1] > value) : (j -= 1) {
                indices.items[j] = indices.items[j - 1];
            }
            indices.items[j] = value;
        }

        for (indices.items) |index| {
            self.blocks.getPtr(index).?.opened = false;
            var frame = codec_kit.JsonObjectBuilder.init(allocator);
            try frame.text("type", "content_block_stop");
            try frame.number("index", @intCast(index));
            try out.append(allocator, try sse.eventFrame(allocator, "content_block_stop", frame.value()));
        }
    }

    /// `message_delta` + `message_stop` 收尾帧，幂等（stopped 只置一次）。
    fn finishFrames(self: *ClaudeStreamEncoder, allocator: Allocator, out: *Frames, reason: ir.StopReason) Allocator.Error!void {
        if (self.stopped) return;
        self.stopped = true;
        var delta = codec_kit.JsonObjectBuilder.init(allocator);
        try delta.text("stop_reason", stopReasonText(reason));
        var message_delta = codec_kit.JsonObjectBuilder.init(allocator);
        try message_delta.text("type", "message_delta");
        try message_delta.obj("delta", delta);
        try out.append(allocator, try sse.eventFrame(allocator, "message_delta", message_delta.value()));
        var stop = codec_kit.JsonObjectBuilder.init(allocator);
        try stop.text("type", "message_stop");
        try out.append(allocator, try sse.eventFrame(allocator, "message_stop", stop.value()));
    }

    pub fn encodeEvent(
        self: *ClaudeStreamEncoder,
        allocator: Allocator,
        event: *const ir.StreamEvent,
    ) anyerror![][]const u8 {
        var out = Frames{};
        switch (event.*) {
            .message_start => |start| {
                if (start.id.len == 0) {
                    self.clearId();
                } else {
                    try self.setId(start.id);
                }
                try self.ensureStarted(allocator, &out);
            },
            .text_delta => |delta| {
                var payload = codec_kit.JsonObjectBuilder.init(allocator);
                try payload.text("type", "text_delta");
                try payload.text("text", delta.text);
                try self.blockDelta(allocator, &out, delta.index, .text, payload.value());
            },
            .thinking_delta => |delta| {
                var payload = codec_kit.JsonObjectBuilder.init(allocator);
                try payload.text("type", "thinking_delta");
                try payload.text("thinking", delta.text);
                try self.blockDelta(allocator, &out, delta.index, .thinking, payload.value());
            },
            .tool_call_start => |start| {
                try self.ensureBlock(allocator, &out, start.index, .tool, start.id, start.name);
            },
            .tool_call_delta => |delta| {
                // 上游可能只发 delta 而没有 start（id/name 缺失）；块仍然必须打开，
                // 否则整个工具调用会被静默吞掉。
                var payload = codec_kit.JsonObjectBuilder.init(allocator);
                try payload.text("type", "input_json_delta");
                try payload.text("partial_json", delta.arguments_delta);
                try self.blockDelta(allocator, &out, delta.index, .tool, payload.value());
            },
            .message_delta => |delta| {
                try self.ensureStarted(allocator, &out);
                if (delta.usage) |usage| {
                    var frame = codec_kit.JsonObjectBuilder.init(allocator);
                    try frame.text("type", "message_delta");
                    try frame.obj("delta", codec_kit.JsonObjectBuilder.init(allocator));
                    try frame.put("usage", try encodeDeltaUsage(allocator, &usage));
                    try out.append(allocator, try sse.eventFrame(allocator, "message_delta", frame.value()));
                }
            },
            .message_stop => |stop| {
                try self.ensureStarted(allocator, &out);
                try self.closeBlocks(allocator, &out);
                try self.finishFrames(allocator, &out, stop.reason);
            },
            .raw => |raw| {
                // 未建模帧按自身 type 标签重发；没有标签的按 message 处理。
                const kind = codec_kit.textField(raw.data, "type") orelse "message";
                try out.append(allocator, try sse.eventFrame(allocator, kind, raw.data));
            },
            .error_event => |err| {
                var body = codec_kit.JsonObjectBuilder.init(allocator);
                try body.text("type", "api_error");
                try body.text("message", err.message);
                var error_body = codec_kit.JsonObjectBuilder.init(allocator);
                try error_body.text("type", "error");
                try error_body.obj("error", body);
                try out.append(allocator, try sse.eventFrame(allocator, "error", error_body.value()));
            },
        }
        // 防御性保证：所有内容帧之前必须有 message_start。
        if (!self.started and out.list.items.len != 0) {
            var head = Frames{};
            try self.ensureStarted(allocator, &head);
            try head.list.appendSlice(allocator, out.list.items);
            out.list.deinit(allocator);
            return head.list.toOwnedSlice(allocator);
        }
        return out.list.toOwnedSlice(allocator);
    }

    pub fn finish(self: *ClaudeStreamEncoder, allocator: Allocator) anyerror![][]const u8 {
        if (self.stopped) return &.{};
        var out = Frames{};
        try self.ensureStarted(allocator, &out);
        try self.closeBlocks(allocator, &out);
        try self.finishFrames(allocator, &out, .stop);
        return out.list.toOwnedSlice(allocator);
    }

    /// Rust 侧沿用 trait 默认空操作：Claude 的终止帧是 `message_stop`，由
    /// `encode_event(MessageStop)` 处理；源协议（如 OpenAI `[DONE]`）的终止信号
    /// 恰恰要靠 `finish()` 补出 Claude 的 `message_stop`，所以这里不能提前 stopped。
    pub fn markDone(_: *ClaudeStreamEncoder) void {}
};

const __colocated_test_namespace = @This();

// ---- 合并自 protocol-bridge/tests/claude.zig ----
const test_protocol_bridge_tests_claude = struct {
    // Claude 编解码器的行为测试：请求/响应双向往返、流式事件里三个具体的 G1 缺陷，
    // 以及流编码器的块边界补全。
    //
    // 重点在 `decodeEvent` 与 `streamEncoder`：旧实现
    // （`adapter_ct::convert_claude_event_to_openai`）在这里有三个真实缺陷，本文件的用例
    // 专门针对它们 —— 若有人恢复旧行为，这些用例必须失败。

    const std_ct = @import("std");

    const adapter_ct = @import("adapter.zig");

    const claude = __colocated_test_namespace;

    const ir_ct = @import("ir.zig");

    fn parseJson(allocator: Allocator, text: []const u8) Value {
        return std_ct.json.parseFromSliceLeaky(Value, allocator, text, .{}) catch unreachable;
    }

    /// 把 `data:` 帧载荷拆成 JSON 值用于断言；`event:` 行忽略。
    fn framesToValues(allocator: Allocator, frames: []const []const u8) Allocator.Error![]Value {
        var out = std_ct.ArrayListUnmanaged(Value).empty;
        for (frames) |frame| {
            var lines = std_ct.mem.splitScalar(u8, frame, '\n');
            while (lines.next()) |line| {
                if (!std_ct.mem.startsWith(u8, line, "data: ")) continue;
                try out.append(allocator, parseJson(allocator, line["data: ".len..]));
            }
        }
        return out.toOwnedSlice(allocator);
    }

    /// 收集 `type` 等于给定值的帧。
    fn framesOfType(allocator: Allocator, frames: []const []const u8, kind: []const u8) Allocator.Error![]Value {
        var out = std_ct.ArrayListUnmanaged(Value).empty;
        for (try framesToValues(allocator, frames)) |value| {
            const frame_kind = ir_ct.valueString(value, "type") orelse continue;
            if (std_ct.mem.eql(u8, frame_kind, kind)) try out.append(allocator, value);
        }
        return out.toOwnedSlice(allocator);
    }

    /// 把多帧字节拼成一个字符串，便于子串断言。
    fn joinFrames(allocator: Allocator, frames: []const []const u8) Allocator.Error![]const u8 {
        return std_ct.mem.join(allocator, "", frames);
    }

    fn expectContains(haystack: []const u8, needle: []const u8) !void {
        try std_ct.testing.expect(std_ct.mem.indexOf(u8, haystack, needle) != null);
    }

    // ---------- G1 核心回归 ----------

    /// 构造一段包含工具调用的完整 Claude SSE 序列（逐帧 data 载荷）。
    fn claudeToolStreamFrames() [7][]const u8 {
        return .{
            \\{"type":"message_start","message":{"id":"msg_1","type":"message","role":"assistant","model":"","content":[],"usage":{"input_tokens":11,"output_tokens":0}}}
            ,
            \\{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"tu_1","name":"search","input":{}}}
            ,
            \\{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"q\":"}}
            ,
            \\{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"\"ferrite\"}"}}
            ,
            \\{"type":"content_block_stop","index":1}
            ,
            \\{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":7}}
            ,
            \\{"type":"message_stop"}
            ,
        };
    }

    // ---------- 请求方向 ----------

    // 双向请求往返：tool_use / tool_result / thinking 块的内容穿过 IR 往返不丢；
    // 防止 “纯文本编解码器丢掉结构化块”。
    test "claude 请求往返保留 tool_use 与 thinking 块" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = claude.codec();

        const body =
            \\{"model":"","max_tokens":512,"temperature":0.3,"system":"be brief","messages":[
            \\{"role":"user","content":"hi"},
            \\{"role":"assistant","content":[
            \\  {"type":"text","text":"calling"},
            \\  {"type":"tool_use","id":"tu_1","name":"search","input":{"q":"ferrite"}},
            \\  {"type":"thinking","thinking":"reasoning here"}]},
            \\{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu_1","content":"found 3"}]}]}
        ;

        const decoded = try codec_ct.decodeRequest(allocator, body);
        try std_ct.testing.expectEqualStrings("", decoded.model);
        try std_ct.testing.expectEqual(@as(usize, 1), decoded.system.len);
        try std_ct.testing.expectEqualStrings("be brief", decoded.system[0].text);
        try std_ct.testing.expectEqual(@as(?u64, 512), decoded.sampling.?.max_tokens);

        const assistant = decoded.messages[1];
        try std_ct.testing.expectEqual(ir_ct.Role.assistant, assistant.role);
        var saw_tool = false;
        var saw_thinking = false;
        for (assistant.content) |block| {
            switch (block) {
                .tool_use => |tool| {
                    if (std_ct.mem.eql(u8, tool.name, "search")) saw_tool = true;
                },
                .thinking => |text| {
                    if (std_ct.mem.eql(u8, text, "reasoning here")) saw_thinking = true;
                },
                else => {},
            }
        }
        try std_ct.testing.expect(saw_tool);
        try std_ct.testing.expect(saw_thinking);

        const user = decoded.messages[2];
        var saw_result = false;
        for (user.content) |block| {
            switch (block) {
                .tool_result => |result| {
                    if (std_ct.mem.eql(u8, result.tool_use_id, "tu_1") and
                        std_ct.mem.eql(u8, result.content, "found 3")) saw_result = true;
                },
                else => {},
            }
        }
        try std_ct.testing.expect(saw_result);

        // 回到 Claude 形状：关键结构必须在。
        const back = try codec_ct.encodeRequest(allocator, &decoded);
        const out = parseJson(allocator, back);
        try std_ct.testing.expectEqualStrings("", ir_ct.valueString(out, "model").?);
        try std_ct.testing.expectEqual(@as(i64, 512), ir_ct.valueInt(out, "max_tokens").?);
        const system = ir_ct.valueArray(out, "system").?;
        try std_ct.testing.expectEqualStrings("be brief", ir_ct.valueString(system.items[0], "text").?);
        const messages = ir_ct.valueArray(out, "messages").?;
        const assistant_blocks = ir_ct.valueArray(messages.items[1], "content").?;
        try std_ct.testing.expectEqualStrings("tool_use", ir_ct.valueString(assistant_blocks.items[1], "type").?);
        const user_blocks = ir_ct.valueArray(messages.items[2], "content").?;
        try std_ct.testing.expectEqualStrings("tu_1", ir_ct.valueString(user_blocks.items[0], "tool_use_id").?);
    }

    // 缺失 max_tokens 必须补默认值：Claude 要求必填，省略会 400。
    // 防止 “IR 没有 max_tokens 就原样发送”。
    test "claude 请求编码补齐必填 max_tokens" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = claude.codec();

        const body =
            \\{"model":"","messages":[{"role":"user","content":"hi"}]}
        ;
        const decoded = try codec_ct.decodeRequest(allocator, body);
        try std_ct.testing.expect(decoded.sampling == null);

        const out = parseJson(allocator, try codec_ct.encodeRequest(allocator, &decoded));
        const max_tokens = ir_ct.valueInt(out, "max_tokens") orelse 0;
        try std_ct.testing.expect(max_tokens > 0);
    }

    // G1-a：`content_block_start`(tool_use) 必须产出携带 id 与 name 的 ToolCallStart。
    // 旧实现没有该分支，事件被静默丢弃，客户端永远不知道工具身份。
    test "claude 事件解码从 content_block_start 生成工具调用起始事件" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = claude.codec();

        const frames = claudeToolStreamFrames();
        const events = try codec_ct.decodeEvent(allocator, frames[1]);

        var found: ?ir_ct.StreamEvent = null;
        for (events) |event| {
            if (event == .tool_call_start) found = event;
        }
        const start = found orelse return error.TestUnexpectedOutcome;
        switch (start) {
            .tool_call_start => |tool| {
                try std_ct.testing.expectEqual(@as(u32, 1), tool.index);
                try std_ct.testing.expectEqualStrings("tu_1", tool.id);
                try std_ct.testing.expectEqualStrings("search", tool.name);
            },
            else => return error.TestUnexpectedOutcome,
        }
    }

    // G1-b：工具片段索引必须来自事件本身，而不是硬编码的 0。
    // 旧实现固定 index 0，导致并行工具调用全部塌到同一索引并互相覆盖。
    test "claude 工具片段使用事件中的索引" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = claude.codec();

        const frames = claudeToolStreamFrames();
        var indices = std_ct.ArrayListUnmanaged(u32).empty;
        var args = std_ct.ArrayListUnmanaged(u8).empty;
        for (frames) |frame| {
            for (try codec_ct.decodeEvent(allocator, frame)) |event| {
                switch (event) {
                    .tool_call_delta => |delta| {
                        try indices.append(allocator, delta.index);
                        try args.appendSlice(allocator, delta.arguments_delta);
                    },
                    else => {},
                }
            }
        }

        try std_ct.testing.expectEqual(@as(usize, 2), indices.items.len);
        try std_ct.testing.expectEqual(@as(u32, 1), indices.items[0]);
        try std_ct.testing.expectEqual(@as(u32, 1), indices.items[1]);

        const parsed = parseJson(allocator, args.items);
        try std_ct.testing.expectEqualStrings("ferrite", ir_ct.valueString(parsed, "q").?);
    }

    // G1-b 强化：两个并行工具调用的片段不得互相污染。
    // 这是硬编码 index 0 的致命场景 —— 两个调用会合并成同一份参数。
    test "claude 并行工具调用互不污染" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = claude.codec();

        const frames = [_][]const u8{
            \\{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"a","name":"first"}}
            ,
            \\{"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"b","name":"second"}}
            ,
            \\{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"k\":1}"}}
            ,
            \\{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\"k\":2}"}}
            ,
        };

        var by_index = std_ct.AutoHashMap(u32, std_ct.ArrayListUnmanaged(u8)).init(allocator);
        for (frames) |frame| {
            for (try codec_ct.decodeEvent(allocator, frame)) |event| {
                switch (event) {
                    .tool_call_delta => |delta| {
                        const entry = try by_index.getOrPut(delta.index);
                        if (!entry.found_existing) entry.value_ptr.* = .empty;
                        try entry.value_ptr.appendSlice(allocator, delta.arguments_delta);
                    },
                    else => {},
                }
            }
        }

        try std_ct.testing.expectEqualStrings("{\"k\":1}", by_index.get(1).?.items);
        try std_ct.testing.expectEqualStrings("{\"k\":2}", by_index.get(2).?.items);
    }

    // G1-c：message_start 里的输入 usage 不得丢失。
    // 旧实现整块丢弃，计量漏掉提示侧 token。
    test "claude 保留 message_start 中的 usage" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = claude.codec();

        const frames = claudeToolStreamFrames();
        const events = try codec_ct.decodeEvent(allocator, frames[0]);

        try std_ct.testing.expect(events.len > 0);
        switch (events[0]) {
            .message_start => |start| try std_ct.testing.expectEqualStrings("msg_1", start.id),
            else => return error.TestUnexpectedOutcome,
        }

        var usage: ?ir_ct.Usage = null;
        for (events) |event| {
            switch (event) {
                .message_delta => |delta| {
                    if (delta.usage) |value| usage = value;
                },
                else => {},
            }
        }
        try std_ct.testing.expectEqual(@as(u64, 11), usage.?.prompt_tokens);
    }

    // 未知/控制帧不得让整条流失败：SSE 流里有 ping 之类的非内容帧。
    // 防止 “一个无法解析的帧返回 Err 并杀死整条流”。
    test "claude 忽略非内容帧" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = claude.codec();

        const frames = [_][]const u8{ "", "not json at all", "{\"type\":\"ping\"}", "{\"no_type\":1}" };
        for (frames) |frame| {
            const events = try codec_ct.decodeEvent(allocator, frame);
            try std_ct.testing.expectEqual(@as(usize, 0), events.len);
        }
    }

    // ---------- 流编码器 ----------

    // 编码器必须补齐 Claude 的块边界：IR 流只有带 index 的 delta，而 Claude 要求
    // start/delta/stop 成套出现；缺 start 会破坏解析器。
    test "claude 编码器为工具增量补齐块边界" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = claude.codec();
        var encoder = try codec_ct.streamEncoder(allocator);
        defer encoder.deinit();

        var frames = std_ct.ArrayListUnmanaged([]const u8).empty;
        const start = ir_ct.StreamEvent{ .message_start = .{ .id = "msg_1", .model = "" } };
        try frames.appendSlice(allocator, try encoder.encodeEvent(allocator, &start));
        const tool_start = ir_ct.StreamEvent{ .tool_call_start = .{ .index = 1, .id = "tu_1", .name = "search" } };
        try frames.appendSlice(allocator, try encoder.encodeEvent(allocator, &tool_start));
        const first = ir_ct.StreamEvent{ .tool_call_delta = .{ .index = 1, .arguments_delta = "{\"q\":" } };
        try frames.appendSlice(allocator, try encoder.encodeEvent(allocator, &first));
        const second = ir_ct.StreamEvent{ .tool_call_delta = .{ .index = 1, .arguments_delta = "\"x\"}" } };
        try frames.appendSlice(allocator, try encoder.encodeEvent(allocator, &second));
        const stop = ir_ct.StreamEvent{ .message_stop = .{ .reason = .tool_use } };
        try frames.appendSlice(allocator, try encoder.encodeEvent(allocator, &stop));

        const starts = try framesOfType(allocator, frames.items, "content_block_start");
        try std_ct.testing.expectEqual(@as(usize, 1), starts.len);
        try std_ct.testing.expectEqual(@as(i64, 1), ir_ct.valueInt(starts[0], "index").?);
        const content_block = ir_ct.valueObject(starts[0], "content_block").?;
        try std_ct.testing.expectEqualStrings("tool_use", ir_ct.valueString(.{ .object = content_block }, "type").?);
        try std_ct.testing.expectEqualStrings("tu_1", ir_ct.valueString(.{ .object = content_block }, "id").?);
        try std_ct.testing.expectEqualStrings("search", ir_ct.valueString(.{ .object = content_block }, "name").?);

        const deltas = try framesOfType(allocator, frames.items, "content_block_delta");
        try std_ct.testing.expectEqual(@as(usize, 2), deltas.len);
        var recombined = std_ct.ArrayListUnmanaged(u8).empty;
        for (deltas) |delta| {
            const payload = ir_ct.valueObject(delta, "delta").?;
            try recombined.appendSlice(allocator, ir_ct.valueString(.{ .object = payload }, "partial_json").?);
            try std_ct.testing.expectEqual(@as(i64, 1), ir_ct.valueInt(delta, "index").?);
            try std_ct.testing.expectEqualStrings("input_json_delta", ir_ct.valueString(.{ .object = payload }, "type").?);
        }
        try std_ct.testing.expectEqualStrings("{\"q\":\"x\"}", recombined.items);

        const stops = try framesOfType(allocator, frames.items, "content_block_stop");
        try std_ct.testing.expectEqual(@as(usize, 1), stops.len);

        const message_deltas = try framesOfType(allocator, frames.items, "message_delta");
        const stop_delta = ir_ct.valueObject(message_deltas[0], "delta").?;
        try std_ct.testing.expectEqualStrings("tool_use", ir_ct.valueString(.{ .object = stop_delta }, "stop_reason").?);
        try std_ct.testing.expectEqual(@as(usize, 1), (try framesOfType(allocator, frames.items, "message_stop")).len);
    }

    // 只有工具片段、没有 ToolCallStart 时，编码器仍必须打开块。
    // 防止 “上游没给 id/name，整个工具调用被静默吞掉”。
    test "claude 编码器缺少 tool_call_start 仍打开块" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = claude.codec();
        var encoder = try codec_ct.streamEncoder(allocator);
        defer encoder.deinit();

        const fragment = ir_ct.StreamEvent{ .tool_call_delta = .{ .index = 1, .arguments_delta = "{}" } };
        const frames = try encoder.encodeEvent(allocator, &fragment);

        const starts = try framesOfType(allocator, frames, "content_block_start");
        try std_ct.testing.expectEqual(@as(usize, 1), starts.len);
        const content_block = ir_ct.valueObject(starts[0], "content_block").?;
        try std_ct.testing.expectEqualStrings("tool_use", ir_ct.valueString(.{ .object = content_block }, "type").?);
        try std_ct.testing.expectEqual(@as(usize, 1), (try framesOfType(allocator, frames, "content_block_delta")).len);
    }

    // finish() 必须收尾：必要时补 start、关闭块、发 message_stop；重复调用不得重复发帧。
    // 防止 “流提前结束却没有 message_stop”。
    test "claude 编码器 finish 幂等关闭未结束流" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = claude.codec();
        var encoder = try codec_ct.streamEncoder(allocator);
        defer encoder.deinit();

        // 内容事件会补出 message_start（Claude 要求内容帧之前有 start）。
        const delta = ir_ct.StreamEvent{ .text_delta = .{ .index = 0, .text = "hello" } };
        const head = try encoder.encodeEvent(allocator, &delta);
        try std_ct.testing.expectEqual(@as(usize, 1), (try framesOfType(allocator, head, "message_start")).len);

        // finish 只收尾：关闭打开的块并结束消息；不重发 message_start。
        const out = try encoder.finish(allocator);
        try std_ct.testing.expectEqual(@as(usize, 0), (try framesOfType(allocator, out, "message_start")).len);
        try std_ct.testing.expectEqual(@as(usize, 1), (try framesOfType(allocator, out, "content_block_stop")).len);
        try std_ct.testing.expectEqual(@as(usize, 1), (try framesOfType(allocator, out, "message_stop")).len);

        const again = try encoder.finish(allocator);
        try std_ct.testing.expectEqual(@as(usize, 0), again.len);
    }

    // ---------- 响应方向 ----------

    // 非流式响应：tool_use 不得丢失（旧代码只提取文本）。
    test "claude 响应解码保留 tool_use 块" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = claude.codec();

        const body =
            \\{"id":"msg_9","type":"message","role":"assistant","model":"","content":[
            \\{"type":"text","text":"using a tool"},
            \\{"type":"tool_use","id":"tu_9","name":"search","input":{"q":"x"}}],
            \\"stop_reason":"tool_use","usage":{"input_tokens":5,"output_tokens":9}}
        ;

        const response = try codec_ct.decodeResponse(allocator, body);
        try std_ct.testing.expectEqualStrings("msg_9", response.id);
        try std_ct.testing.expectEqual(ir_ct.StopReason.tool_use, response.stop_reason);
        try std_ct.testing.expectEqual(@as(u64, 5), response.usage.prompt_tokens);
        try std_ct.testing.expectEqual(@as(u64, 9), response.usage.completion_tokens);
        var saw_tool = false;
        for (response.outputs) |block| {
            switch (block) {
                .tool_use => |tool| {
                    if (std_ct.mem.eql(u8, tool.id, "tu_9")) saw_tool = true;
                },
                else => {},
            }
        }
        try std_ct.testing.expect(saw_tool);
    }

    // 响应方向往返：IR → Claude body 使用 Claude 的 usage 字段名。
    test "claude 响应编码使用 claude 字段名" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = claude.codec();

        const response = ir_ct.LlmResponse{
            .id = "msg_1",
            .model = "",
            .outputs = &[_]ir_ct.ContentBlock{.{ .text = "hi" }},
            .usage = .{ .prompt_tokens = 3, .completion_tokens = 4 },
            .stop_reason = .stop,
        };

        const out = parseJson(allocator, try codec_ct.encodeResponse(allocator, &response));
        try std_ct.testing.expectEqualStrings("message", ir_ct.valueString(out, "type").?);
        try std_ct.testing.expectEqualStrings("assistant", ir_ct.valueString(out, "role").?);
        const usage = ir_ct.valueObject(out, "usage").?;
        try std_ct.testing.expectEqual(@as(i64, 3), ir_ct.valueInt(.{ .object = usage }, "input_tokens").?);
        try std_ct.testing.expectEqual(@as(i64, 4), ir_ct.valueInt(.{ .object = usage }, "output_tokens").?);
        try std_ct.testing.expectEqualStrings("end_turn", ir_ct.valueString(out, "stop_reason").?);
    }

    // ---------- 格式标识 ----------

    test "claude 编解码器报告 anthropic 格式" {
        try std_ct.testing.expectEqual(adapter_ct.Protocol.anthropic, claude.codec().format());
    }

    test "usage 往返保留 cache_creation_input_tokens" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = claude.codec();

        const body =
            \\{"id":"msg_u","type":"message","role":"assistant","model":"claude-x",
            \\"content":[{"type":"text","text":"hi"}],"stop_reason":"end_turn",
            \\"usage":{"input_tokens":10,"output_tokens":20,"cache_read_input_tokens":4,"cache_creation_input_tokens":6}}
        ;

        const response = try codec_ct.decodeResponse(allocator, body);
        // IR prompt 是输入总量：10 + cache_read 4 + cache_creation 6。
        try std_ct.testing.expectEqual(@as(u64, 20), response.usage.prompt_tokens);
        try std_ct.testing.expectEqual(@as(u64, 20), response.usage.completion_tokens);
        try std_ct.testing.expectEqual(@as(?u64, 4), response.usage.cached_tokens);
        try std_ct.testing.expectEqual(@as(?u64, 6), response.usage.cache_creation_tokens);
        try std_ct.testing.expectEqual(@as(?u64, null), response.usage.reasoning_tokens);

        // Claude 往返：input_tokens 是总量减去缓存子集。
        const out = parseJson(allocator, try codec_ct.encodeResponse(allocator, &response));
        const usage = ir_ct.valueObject(out, "usage").?;
        try std_ct.testing.expectEqual(@as(i64, 10), ir_ct.valueInt(.{ .object = usage }, "input_tokens").?);
        try std_ct.testing.expectEqual(@as(i64, 4), ir_ct.valueInt(.{ .object = usage }, "cache_read_input_tokens").?);
        try std_ct.testing.expectEqual(@as(i64, 6), ir_ct.valueInt(.{ .object = usage }, "cache_creation_input_tokens").?);
    }

    // Claude 流编码器过去在 `message_delta` 里只发 `output_tokens`，丢掉了解码器刚从
    // `message_start` 合并进来的输入侧 usage。IR 只有一份合并后的 Usage，所以 delta
    // 在已知时镜像输入侧。
    test "claude 流式 message_delta 携带完整 usage" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = claude.codec();
        var encoder = try codec_ct.streamEncoder(allocator);
        defer encoder.deinit();

        const event = ir_ct.StreamEvent{ .message_delta = .{ .usage = .{
            .prompt_tokens = 20,
            .completion_tokens = 30,
            .cached_tokens = 4,
            .cache_creation_tokens = 6,
        } } };

        const text = try joinFrames(allocator, try encoder.encodeEvent(allocator, &event));
        try expectContains(text, "\"input_tokens\":10");
        try expectContains(text, "\"output_tokens\":30");
        try expectContains(text, "\"cache_read_input_tokens\":4");
        try expectContains(text, "\"cache_creation_input_tokens\":6");
    }

    // 纯输出 delta（prompt 0）不得谎报 `input_tokens: 0`。
    test "claude 纯输出 message_delta 省略 input_tokens" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = claude.codec();
        var encoder = try codec_ct.streamEncoder(allocator);
        defer encoder.deinit();

        const event = ir_ct.StreamEvent{ .message_delta = .{ .usage = .{
            .prompt_tokens = 0,
            .completion_tokens = 9,
        } } };

        const frames = try encoder.encodeEvent(allocator, &event);
        var delta: ?[]const u8 = null;
        for (frames) |frame| {
            if (std_ct.mem.indexOf(u8, frame, "message_delta") != null) delta = frame;
        }
        const text = delta orelse return error.TestUnexpectedOutcome;
        // message_start 前奏始终带 input_tokens:0；只有 delta 本身重要。
        try expectContains(text, "\"output_tokens\":9");
        try std_ct.testing.expect(std_ct.mem.indexOf(u8, text, "input_tokens") == null);
    }

    // 畸形上游（缓存子集大于总量）必须在 0 处饱和，而不是回绕成巨大的输入计数。
    test "claude cached_tokens 超过 prompt_tokens 时 input_tokens 饱和为 0" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = claude.codec();

        const response = ir_ct.LlmResponse{
            .id = "msg_c",
            .model = "claude-x",
            .outputs = &[_]ir_ct.ContentBlock{.{ .text = "hi" }},
            .usage = .{ .prompt_tokens = 10, .completion_tokens = 5, .cached_tokens = 100 },
            .stop_reason = .stop,
        };

        const out = parseJson(allocator, try codec_ct.encodeResponse(allocator, &response));
        const usage = ir_ct.valueObject(out, "usage").?;
        try std_ct.testing.expectEqual(@as(i64, 0), ir_ct.valueInt(.{ .object = usage }, "input_tokens").?);
    }

    test "claude citations_delta 以 raw 形式保留" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = claude.codec();

        const event_json =
            \\{"type":"content_block_delta","index":0,"delta":{"type":"citations_delta","citation":{"type":"char_location","cited_text":"hello","document_index":0,"start_char_index":0,"end_char_index":5}}}
        ;

        const events = try codec_ct.decodeEvent(allocator, event_json);
        try std_ct.testing.expectEqual(@as(usize, 1), events.len);
        try std_ct.testing.expect(events[0] == .raw);
        const raw = events[0].raw.data;
        const delta = ir_ct.valueObject(raw, "delta").?;
        try std_ct.testing.expectEqualStrings("citations_delta", ir_ct.valueString(.{ .object = delta }, "type").?);

        var encoder = try codec_ct.streamEncoder(allocator);
        defer encoder.deinit();
        // 先验证原始帧在必需的流前奏之后原样重发。
        const text = try joinFrames(allocator, try encoder.encodeEvent(allocator, &events[0]));
        try expectContains(text, "event: content_block_delta");
        try expectContains(text, "citations_delta");
    }

    test "claude 未知事件以 raw 形式保留" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = claude.codec();

        const events = try codec_ct.decodeEvent(allocator, "{\"type\":\"future_event\",\"payload\":{\"x\":1}}");
        try std_ct.testing.expectEqual(@as(usize, 1), events.len);
        try std_ct.testing.expect(events[0] == .raw);
        try std_ct.testing.expectEqualStrings("future_event", ir_ct.valueString(events[0].raw.data, "type").?);
    }
};
test {
    std.testing.refAllDecls(test_protocol_bridge_tests_claude);
}
