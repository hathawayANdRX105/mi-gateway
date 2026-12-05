//! `OpenAI` Chat Completions 格式编解码器 —— IR ↔ `/v1/chat/completions`（WP2）。
//!
//! 单格式双向编解码。Chat Completions 是事实上的中枢形状，因此本模块也是其他格式
//! 对照的基线：字段命名、usage 位置、`tool_calls` 组装都以本文件为准。
//!
//! ## 线上模型
//!
//! 每个 Chat 字段名只声明一次，就在本文件的解析/渲染函数里；编解码体是
//! 「解码 → IR」与「IR → 线上形状 → 字节」。解析是宽松的（类型不匹配一律降级为
//! 默认值 —— 与旧 `.and_then(Value::as_).unwrap_or_default()` 链同一契约），未建模
//! 的顶层字段落进 `extra` 原样带回，因此手工维护的 “已知键” 列表不复存在。
//!
//! ## 流式 id 稳定性
//!
//! 每个 Chat Completions chunk 都带 `id`，客户端（以及计费侧的流式聚合）把它当作
//! 一次补全的身份。旧 Gemini 侧每个 chunk 都生成新 uuid —— G1 记录的对照反例；
//! 这里 [`OpenAiStreamEncoder`] 记住第一个 id，并在整条流中复用。

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

const adapter = @import("adapter.zig");
const ir = @import("ir.zig");
const codec_kit = @import("codec_kit.zig");
const format_codec = @import("format_codec.zig");
const sse = @import("sse.zig");

fn eq(left: []const u8, right: []const u8) bool {
    return std.mem.eql(u8, left, right);
}

/// 当前墙钟秒数（Rust `chrono::Utc::now().timestamp()` 的对应物）。
///
/// Zig 0.17 把时钟原语移进 `std.Io`（需要 `Io` 参数）；编解码器接口不带 `Io`，
/// 因此与 `gate/snapshot.zig` 一致，直接走 `std.os.linux.clock_gettime`。
/// 非 Linux 目标退化为 0（本移植只服务 Linux 数据面）。
fn nowSeconds() i64 {
    if (comptime builtin.os.tag != .linux) return 0;
    var timestamp: std.os.linux.timespec = undefined;
    if (std.os.linux.clock_gettime(.REALTIME, &timestamp) != 0) return 0;
    return @intCast(timestamp.sec);
}

/// `OpenAI` Chat Completions 格式编解码器（无状态，可共享）。
pub const Codec = struct {
    pub fn format(_: *Codec) adapter.Protocol {
        return .openai;
    }

    /// Chat Completions 请求体 → IR。
    pub fn decodeRequest(_: *Codec, allocator: Allocator, body: []const u8) anyerror!ir.LlmRequest {
        const root = try codec_kit.decodeBody(allocator, body);
        if (root != .object) return error.DecodeFailed;
        // 每个线上字段都是宽松读取，因此对象形状的身体绝不会转换失败。
        return requestFromValue(allocator, root);
    }

    /// IR → Chat Completions 请求体。
    pub fn encodeRequest(_: *Codec, allocator: Allocator, request: *const ir.LlmRequest) anyerror![]const u8 {
        var out = codec_kit.JsonObjectBuilder.init(allocator);
        try out.text("model", request.model);

        // system 回到 messages 的头部：Chat Completions 把系统提示当作一条 role 消息。
        var messages = codec_kit.JsonArrayBuilder.init(allocator);
        for (request.system) |block| {
            var item = codec_kit.JsonObjectBuilder.init(allocator);
            try item.text("role", "system");
            try item.text("content", block.text);
            try messages.map(item);
        }
        for (request.messages) |message| {
            // 一条 IR 消息可能展开成多条 Chat 消息（每个 tool_result 一条
            // `role: "tool"`）。
            for (try messagesOut(allocator, message)) |item| try messages.append(item);
        }
        try out.arr("messages", messages);

        if (request.tools.len != 0) {
            var tools = codec_kit.JsonArrayBuilder.init(allocator);
            for (request.tools) |tool| {
                var function = codec_kit.JsonObjectBuilder.init(allocator);
                try function.text("name", tool.name);
                try function.putDupeValue("parameters", tool.input_schema);
                try function.optText("description", tool.description);
                var item = codec_kit.JsonObjectBuilder.init(allocator);
                try item.text("type", "function");
                try item.obj("function", function);
                try tools.append(item.value());
            }
            try out.arr("tools", tools);
        }

        if (request.tool_choice) |choice| {
            try out.put("tool_choice", try encodeToolChoice(allocator, choice));
        }

        if (request.sampling) |sampling| {
            try out.optReal("temperature", sampling.temperature);
            try out.optReal("top_p", sampling.top_p);
            try out.optUnsigned("max_tokens", sampling.max_tokens);
        }
        try out.boolean("stream", request.stream);

        // 流式请求注入 stream_options.include_usage：上游默认不返回 usage，计费侧会
        // 整块丢失数据（旧实现的语义必须保留）。
        if (request.stream and !request.extra.contains("stream_options")) {
            var stream_options = codec_kit.JsonObjectBuilder.init(allocator);
            try stream_options.boolean("include_usage", true);
            try out.obj("stream_options", stream_options);
        }

        if (request.sampling) |sampling| {
            try codec_kit.applyExtraMap(allocator, &out.inner, &sampling.extra);
        }
        try codec_kit.applyExtraFields(allocator, &out.inner, request);
        return codec_kit.encodeObject(allocator, out.inner);
    }

    /// Chat Completions 非流式响应体 → IR。
    pub fn decodeResponse(_: *Codec, allocator: Allocator, body: []const u8) anyerror!ir.LlmResponse {
        const root = try codec_kit.decodeBody(allocator, body);
        // 上游是敌意输入，不是受校验的发送方：非对象身体或任何缺失字段都解码为空 IR，
        // 而不是失败（这是被替换掉的 `.unwrap_or_default()` 链的长期契约）。
        return responseFromValue(allocator, root);
    }

    /// IR → Chat Completions 非流式响应体。
    pub fn encodeResponse(_: *Codec, allocator: Allocator, response: *const ir.LlmResponse) anyerror![]const u8 {
        const split = try splitOutputs(allocator, response.outputs);

        var message = codec_kit.JsonObjectBuilder.init(allocator);
        try message.text("role", "assistant");
        // content 始终携带文本（没有 tool_calls 时也是字符串）。
        try message.text("content", split.text);
        if (split.calls.len != 0) {
            var calls = codec_kit.JsonArrayBuilder.init(allocator);
            for (split.calls) |call| try calls.append(call);
            try message.arr("tool_calls", calls);
        }

        var choice = codec_kit.JsonObjectBuilder.init(allocator);
        try choice.number("index", 0);
        try choice.obj("message", message);
        try choice.text("finish_reason", stopReasonText(response.stop_reason));

        var choices = codec_kit.JsonArrayBuilder.init(allocator);
        try choices.map(choice);

        var out = codec_kit.JsonObjectBuilder.init(allocator);
        try out.text("id", response.id);
        try out.text("object", "chat.completion");
        try out.number("created", nowSeconds());
        try out.text("model", response.model);
        try out.arr("choices", choices);
        try out.put("usage", try usageOut(allocator, response.usage));
        return codec_kit.encodeValue(allocator, out.value());
    }

    /// 一个完整 SSE 帧的 data 载荷 → IR 事件（无状态，逐事件 1:1）。
    pub fn decodeEvent(_: *Codec, allocator: Allocator, data: []const u8) anyerror![]const ir.StreamEvent {
        const trimmed = std.mem.trim(u8, data, " \t\r\n\x0b\x0c");
        // `[DONE]` 与空行是 SSE 控制帧，不是内容。
        if (codec_kit.isControlFrame(trimmed)) return &.{};
        // 非合法 JSON 的帧是控制噪声：跳过，绝不让整条流失败。
        const parsed = std.json.parseFromSliceLeaky(Value, allocator, trimmed, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return &.{},
        };
        return chunkIntoEvents(allocator, parsed);
    }

    pub fn streamEncoder(_: *Codec, allocator: Allocator) anyerror!format_codec.StreamEncoder {
        const encoder = try OpenAiStreamEncoder.init(allocator);
        return format_codec.StreamEncoder.from(OpenAiStreamEncoder, encoder);
    }
};

var instance: Codec = .{};

pub fn codec() format_codec.FormatCodec {
    return format_codec.FormatCodec.from(Codec, &instance);
}

// ============================================================================
// 共享 Chat 词汇表：finish_reason 与 tool_choice
// ============================================================================

/// 线上 `finish_reason` → IR。与 [`stopReasonText`] 成对保留：同一张表的两个方向
/// 放在一处。
fn stopReason(reason: []const u8) ir.StopReason {
    if (eq(reason, "stop")) return .stop;
    if (eq(reason, "length")) return .length;
    if (eq(reason, "tool_calls") or eq(reason, "function_call")) return .tool_use;
    if (eq(reason, "content_filter")) return .content_filter;
    return .{ .other = reason };
}

/// IR → 线上 `finish_reason`。
fn stopReasonText(reason: ir.StopReason) []const u8 {
    return switch (reason) {
        .stop, .error_event => "stop",
        .length => "length",
        .tool_use => "tool_calls",
        .content_filter => "content_filter",
        .other => |text| text,
    };
}

/// 线上 `tool_choice`（任意形状）→ IR。由 flattened `extra` 喂入，因此字面 JSON
/// `null` 会保留为 `raw(null)`（“存在但为 null” 是旧 `.get("tool_choice")` 链保留的
/// 独立线上事实）。
fn decodeToolChoice(value: Value) ir.ToolChoice {
    switch (value) {
        .string => |text| {
            if (eq(text, "auto")) return .auto;
            if (eq(text, "none")) return .none;
            if (eq(text, "required")) return .required;
            return .{ .raw = value };
        },
        .object => |object| {
            if (object.get("function")) |function| {
                if (codec_kit.textField(function, "name")) |name| return .{ .specific = name };
            }
            return .{ .raw = value };
        },
        else => return .{ .raw = value },
    }
}

/// IR → 线上 `tool_choice`。
fn encodeToolChoice(allocator: Allocator, choice: ir.ToolChoice) Allocator.Error!Value {
    switch (choice) {
        .auto => return .{ .string = "auto" },
        .required => return .{ .string = "required" },
        .none => return .{ .string = "none" },
        .specific => |name| {
            var function = codec_kit.JsonObjectBuilder.init(allocator);
            try function.text("name", name);
            var out = codec_kit.JsonObjectBuilder.init(allocator);
            try out.text("type", "function");
            try out.obj("function", function);
            return out.value();
        },
        .raw => |raw| return try ir.deepDupe(allocator, raw),
    }
}

/// `u64` 线上索引 → IR `u32`（旧 `.try_into().unwrap_or(0)` 契约）。
fn frameIndex(raw: ?u64) u32 {
    const number = raw orelse return 0;
    if (number > std.math.maxInt(u32)) return 0;
    return @intCast(number);
}

// ============================================================================
// 请求解码
// ============================================================================

/// Chat 请求体的建模键集合：其余键都落进 `extra` 原样带回。
fn isKnownRequestKey(key: []const u8) bool {
    return eq(key, "model") or eq(key, "messages") or eq(key, "tools") or
        eq(key, "temperature") or eq(key, "top_p") or eq(key, "max_tokens") or
        eq(key, "stream") or eq(key, "stream_options");
}

/// Chat Completions 请求体 → IR。
fn requestFromValue(allocator: Allocator, root: Value) Allocator.Error!ir.LlmRequest {
    var messages = std.ArrayListUnmanaged(ir.Message).empty;
    var system = std.ArrayListUnmanaged(ir.TextBlock).empty;

    if (codec_kit.arrayField(root, "messages")) |items| {
        for (items.items) |item| {
            const role = codec_kit.textField(item, "role") orelse "";
            // system/developer 消息变成独立的 IR system 块：各厂商对提示位置的看法
            // 不一致，留在 messages 里会迫使每个下游编解码器再挑出来。
            if (eq(role, "system") or eq(role, "developer")) {
                const blocks = try systemBlocks(allocator, codec_kit.field(item, "content"));
                try system.appendSlice(allocator, blocks);
                continue;
            }

            try messages.append(allocator, try messageFromWire(allocator, item));
        }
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
            try extra.put(allocator, entry.key_ptr.*, entry.value_ptr.*);
        }
    }

    // tool_choice 与 stop 是被建模的（IR tool_choice / sampling.extra），因此它们
    // 在这里离开未建模的 `extra` —— decode_extra 排除。
    var tool_choice: ?ir.ToolChoice = null;
    if (extra.get("tool_choice")) |value| tool_choice = decodeToolChoice(value);
    _ = extra.orderedRemove("tool_choice");

    var sampling_extra = ObjectMap.empty;
    if (extra.get("stop")) |stop| try sampling_extra.put(allocator, "stop", stop);
    _ = extra.orderedRemove("stop");

    return .{
        .model = codec_kit.textField(root, "model") orelse "",
        .messages = try messages.toOwnedSlice(allocator),
        .system = try system.toOwnedSlice(allocator),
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

/// 一条 Chat 消息：content（字符串或 part 数组）、可选 `tool_calls`，以及把
/// `role=tool` 消息与调用关联起来的顶层 `tool_call_id`。
fn messageFromWire(allocator: Allocator, message: Value) Allocator.Error!ir.Message {
    const role_text = codec_kit.textField(message, "role") orelse "";
    const role: ir.Role = if (eq(role_text, "assistant"))
        .assistant
    else if (eq(role_text, "tool"))
        .tool
    else
        .user;

    var content = try wireBlocks(allocator, codec_kit.field(message, "content"), toolCallsOf(message));

    if (role == .tool) {
        if (codec_kit.textField(message, "tool_call_id")) |id| {
            // 工具消息的文本块以换行连接，整体变成一个 ToolResult 关联。
            var text = std.ArrayListUnmanaged(u8).empty;
            var first = true;
            for (content) |block| {
                switch (block) {
                    .text => |part| {
                        if (!first) try text.append(allocator, '\n');
                        try text.appendSlice(allocator, part);
                        first = false;
                    },
                    else => {},
                }
            }
            const replaced = try allocator.alloc(ir.ContentBlock, 1);
            replaced[0] = .{ .tool_result = .{
                .tool_use_id = id,
                .content = try text.toOwnedSlice(allocator),
            } };
            content = replaced;
        }
    }

    return .{ .role = role, .content = content };
}

/// 消息的 `tool_calls` 数组项（非数组时为空）。
fn toolCallsOf(message: Value) []const Value {
    if (codec_kit.arrayField(message, "tool_calls")) |calls| return calls.items;
    return &.{};
}

/// Chat `content`/`tool_calls` → IR 块。
fn wireBlocks(allocator: Allocator, content: ?Value, tool_calls: []const Value) Allocator.Error![]const ir.ContentBlock {
    var blocks = std.ArrayListUnmanaged(ir.ContentBlock).empty;
    if (content) |value| switch (value) {
        .string => |text| {
            if (text.len != 0) try blocks.append(allocator, .{ .text = text });
        },
        .array => |items| {
            for (items.items) |item| {
                if (partToBlock(parsePart(item))) |block| try blocks.append(allocator, block);
            }
        },
        // 空字符串 / null / 数字 / 对象：不是 IR 建模的内容（旧契约）。
        else => {},
    };
    for (tool_calls) |call| try blocks.append(allocator, try toolCallToBlock(allocator, call));
    return blocks.toOwnedSlice(allocator);
}

/// system 提示槽位：非空字符串或携带 `text` 的 part 数组。
fn systemBlocks(allocator: Allocator, content: ?Value) Allocator.Error![]const ir.TextBlock {
    var blocks = std.ArrayListUnmanaged(ir.TextBlock).empty;
    if (content) |value| switch (value) {
        .string => |text| {
            if (text.len != 0) try blocks.append(allocator, .{ .text = text });
        },
        .array => |items| {
            for (items.items) |item| {
                if (codec_kit.textField(item, "text")) |text| try blocks.append(allocator, .{ .text = text });
            }
        },
        else => {},
    };
    return blocks.toOwnedSlice(allocator);
}

/// 一个 content part。保留原始 JSON，使逃生舱（[`ir.ContentBlock.unknown`]）逐字节
/// 保留厂商形状；解析永不失败，垃圾项降级为携带该垃圾的 `unknown`，而不是丢掉整个
/// content。
const WirePart = struct {
    kind: ?[]const u8,
    text: ?[]const u8,
    /// `image_url.url` 的字符串内容；键缺失或不是对象时为 null（与 Rust 的
    /// `Option<ImageUrl>` + `url: Lenient<String>` 等价：两种情形都读作空串）。
    image_url: ?[]const u8,
    raw: Value,
};

fn parsePart(value: Value) WirePart {
    const image_url: ?[]const u8 = blk: {
        const image = codec_kit.field(value, "image_url") orelse break :blk null;
        if (image != .object) break :blk null;
        break :blk codec_kit.textField(image, "url") orelse "";
    };
    return .{
        .kind = codec_kit.textField(value, "type"),
        .text = codec_kit.textField(value, "text"),
        .image_url = image_url,
        .raw = value,
    };
}

fn partToBlock(part: WirePart) ?ir.ContentBlock {
    const kind = part.kind orelse {
        // 未知块逐字保留，新形状因此能穿过这一跳。
        return .{ .unknown = part.raw };
    };
    if (eq(kind, "text")) {
        const text = part.text orelse return null;
        return .{ .text = text };
    }
    if (eq(kind, "image_url")) return partToImage(part);
    return .{ .unknown = part.raw };
}

/// `image_url` part → IR 图像块；不是 data URL 的远程地址无法用 base64 形状表达，
/// 因此走逃生舱。
fn partToImage(part: WirePart) ir.ContentBlock {
    const url = part.image_url orelse "";
    // data URL 形如 `data:image/png;base64,<payload>`。
    if (std.mem.startsWith(u8, url, "data:")) {
        const rest = url["data:".len..];
        if (std.mem.indexOfScalar(u8, rest, ',')) |comma| {
            const meta = rest[0..comma];
            const media_type = if (std.mem.indexOfScalar(u8, meta, ';')) |semi| meta[0..semi] else meta;
            return .{ .image = .{
                .media_type = media_type,
                .data = rest[comma + 1 ..],
            } };
        }
    }
    return .{ .unknown = part.raw };
}

/// `tools[]` 条目：同时接受 `{type:function, function:{...}}` 与扁平 `{name,...}` 形状。
///
/// `function` 用 “键是否存在” 而不是 `Option` 语义：键存在但为垃圾/null 时，旧实现
/// 用的是那份垃圾并丢掉该条目 —— 它从不回退到扁平形状。只有键缺失才选扁平分支。
fn toolFromValue(tool: Value) ?ir.ToolDef {
    var name: ?[]const u8 = null;
    var description: ?[]const u8 = null;
    var parameters: ?Value = null;

    if (codec_kit.field(tool, "function")) |function| {
        name = codec_kit.textField(function, "name");
        description = codec_kit.textField(function, "description");
        // 缺失意味着 `{}`；显式 null 保持 null（旧 `get().cloned()` 的区分）。
        parameters = codec_kit.field(function, "parameters");
    } else {
        name = codec_kit.textField(tool, "name");
        description = codec_kit.textField(tool, "description");
        parameters = codec_kit.field(tool, "parameters");
    }

    // null = 没有可用 `name` 的条目（旧 `filter_map` 的跳过）。
    const resolved = name orelse return null;
    return .{
        .name = resolved,
        .description = description,
        .input_schema = parameters orelse .{ .object = ObjectMap.empty },
        .extra = ObjectMap.empty,
    };
}

/// 消息里的一个 `tool_calls[]` 条目（请求与响应共用这一形状）。
fn toolCallToBlock(allocator: Allocator, call: Value) Allocator.Error!ir.ContentBlock {
    const function = codec_kit.field(call, "function") orelse .null;
    const arguments = codec_kit.textField(function, "arguments") orelse "";
    // arguments 是 JSON 字符串；解析失败不能让整个请求失败（模型偶尔只吐一半）。
    const input = std.json.parseFromSliceLeaky(Value, allocator, arguments, .{}) catch
        Value{ .object = ObjectMap.empty };
    return .{ .tool_use = .{
        .id = codec_kit.textField(call, "id") orelse "",
        .name = codec_kit.textField(function, "name") orelse "",
        .input = input,
    } };
}

// ============================================================================
// 响应 + 流式解码
// ============================================================================

/// Chat Completions 非流式响应体 → IR。只建模第一个 choice（旧 `choices[0]` 契约）。
fn responseFromValue(allocator: Allocator, root: Value) Allocator.Error!ir.LlmResponse {
    var outputs: []const ir.ContentBlock = &.{};
    var reason: ir.StopReason = .stop;
    if (codec_kit.arrayField(root, "choices")) |choices| {
        if (choices.items.len != 0) {
            const choice = choices.items[0];
            const message = codec_kit.field(choice, "message") orelse .null;
            outputs = try wireBlocks(allocator, codec_kit.field(message, "content"), toolCallsOf(message));
            if (codec_kit.textField(choice, "finish_reason")) |finish_reason| {
                reason = stopReason(finish_reason);
            }
        }
    }
    return .{
        .id = codec_kit.textField(root, "id") orelse "",
        .model = codec_kit.textField(root, "model") orelse "",
        .outputs = outputs,
        .usage = usageInFromValue(codec_kit.field(root, "usage") orelse .null),
        .stop_reason = reason,
    };
}

/// Chat 的 `usage` 对象。OpenAI 兼容命名；IR 负责归一化。
fn usageInFromValue(value: Value) ir.Usage {
    const prompt_details = codec_kit.field(value, "prompt_tokens_details") orelse .null;
    const completion_details = codec_kit.field(value, "completion_tokens_details") orelse .null;
    return .{
        .prompt_tokens = codec_kit.uintField(value, "prompt_tokens") orelse 0,
        .completion_tokens = codec_kit.uintField(value, "completion_tokens") orelse 0,
        .cached_tokens = codec_kit.uintField(prompt_details, "cached_tokens"),
        // 写入缓存的提示 token 的 OpenAI 兼容名（对应 Claude 的
        // `cache_creation_input_tokens`）。
        .cache_creation_tokens = codec_kit.uintField(prompt_details, "cache_write_tokens"),
        .reasoning_tokens = codec_kit.uintField(completion_details, "reasoning_tokens"),
    };
}

/// 一个流式 chunk 的载荷：只读 `decodeEvent` 需要的字段。
fn chunkIntoEvents(allocator: Allocator, chunk: Value) Allocator.Error![]const ir.StreamEvent {
    var out = std.ArrayListUnmanaged(ir.StreamEvent).empty;
    // `choices[0]` 的 delta + finish reason，以及同一帧里的 usage 事件。两者都必须
    // 产出 —— 只取 choices 会让计费丢掉整条流的 usage。
    if (codec_kit.arrayField(chunk, "choices")) |choices| {
        if (choices.items.len != 0) try choiceIntoEvents(allocator, choices.items[0], &out);
    }
    // “存在但为 null” 的 usage 表示本帧没有 usage（不产事件）；“存在但是垃圾” 仍
    // 产出零值 usage 事件（旧 `get("usage").filter(|u| !u.is_null())` 链）。
    if (codec_kit.field(chunk, "usage")) |usage| {
        if (usage != .null) {
            try out.append(allocator, .{ .message_delta = .{ .usage = usageInFromValue(usage) } });
        }
    }
    return out.toOwnedSlice(allocator);
}

fn choiceIntoEvents(allocator: Allocator, choice: Value, out: *std.ArrayListUnmanaged(ir.StreamEvent)) Allocator.Error!void {
    const index = frameIndex(codec_kit.uintField(choice, "index"));
    const delta = codec_kit.field(choice, "delta") orelse .null;

    if (codec_kit.textField(delta, "content")) |content| {
        if (content.len != 0) {
            try out.append(allocator, .{ .text_delta = .{ .index = index, .text = content } });
        }
    }
    if (codec_kit.textField(delta, "reasoning_content")) |reasoning| {
        if (reasoning.len != 0) {
            try out.append(allocator, .{ .thinking_delta = .{ .index = index, .text = reasoning } });
        }
    }

    if (codec_kit.arrayField(delta, "tool_calls")) |calls| {
        for (calls.items) |call| {
            // 工具片段自带的 index 决定它属于哪个工具调用；硬编码会把并行调用搅成
            // 一个（G1 记录的反例）。
            const call_index = frameIndex(codec_kit.uintField(call, "index"));
            const id = codec_kit.textField(call, "id") orelse "";
            const function = codec_kit.field(call, "function") orelse .null;
            const name = codec_kit.textField(function, "name") orelse "";
            const arguments = codec_kit.textField(function, "arguments") orelse "";

            // 第一个 chunk 携带 id/name（OpenAI 只把它们放在首块）。
            if (id.len != 0 or name.len != 0) {
                try out.append(allocator, .{ .tool_call_start = .{
                    .index = call_index,
                    .id = id,
                    .name = name,
                } });
            }
            if (arguments.len != 0) {
                try out.append(allocator, .{ .tool_call_delta = .{
                    .index = call_index,
                    .arguments_delta = arguments,
                } });
            }
        }
    }

    if (codec_kit.textField(choice, "finish_reason")) |finish_reason| {
        try out.append(allocator, .{ .message_stop = .{ .reason = stopReason(finish_reason) } });
    }
}

// ============================================================================
// 编码模型
// ============================================================================

const SplitOutputs = struct {
    text: []const u8,
    calls: []Value,
};

/// IR 块拆成（文本，`tool_calls` JSON）。
fn splitOutputs(allocator: Allocator, blocks: []const ir.ContentBlock) Allocator.Error!SplitOutputs {
    var text = std.ArrayListUnmanaged(u8).empty;
    var calls = std.ArrayListUnmanaged(Value).empty;
    // 两个累加器、更新有先后：一次链式调用填不满两者，所以保持一个循环。
    for (blocks) |block| {
        switch (block) {
            .text => |part| try text.appendSlice(allocator, part),
            .tool_use => |tool| {
                const arguments = try std.json.Stringify.valueAlloc(allocator, tool.input, .{});
                var function = codec_kit.JsonObjectBuilder.init(allocator);
                try function.text("name", tool.name);
                try function.text("arguments", arguments);
                var call = codec_kit.JsonObjectBuilder.init(allocator);
                try call.text("id", tool.id);
                try call.text("type", "function");
                try call.obj("function", function);
                try calls.append(allocator, call.value());
            },
            else => {},
        }
    }
    return .{
        .text = try text.toOwnedSlice(allocator),
        .calls = try calls.toOwnedSlice(allocator),
    };
}

/// IR 消息 → 一条或多条 Chat 消息。
///
/// 工具结果在 Chat 里各自是独立的 `role: "tool"` 消息（一个 `tool_call_id` 一条），
/// 因此含 N 个 `tool_result` 块的消息必须展开成 N 条 —— 只发第一条会让并行工具调用
/// 的后半段结果凭空消失。其余块（文本、`tool_calls`、图像）仍照常发一条常规消息：
/// 工具结果不得吞掉同一消息里的正文。
fn messagesOut(allocator: Allocator, message: ir.Message) Allocator.Error![]const Value {
    var out = std.ArrayListUnmanaged(Value).empty;
    errdefer out.deinit(allocator);

    var has_content_block = false;
    for (message.content) |block| switch (block) {
        .tool_result => |result| {
            var tool = codec_kit.JsonObjectBuilder.init(allocator);
            try tool.text("role", "tool");
            try tool.text("content", result.content);
            try tool.text("tool_call_id", result.tool_use_id);
            try out.append(allocator, tool.value());
        },
        else => has_content_block = true,
    };
    // 纯工具结果消息不再补一条空内容消息；空消息仍按旧映射发一条。
    if (has_content_block or out.items.len == 0) {
        try out.append(allocator, try contentMessage(allocator, message));
    }
    return out.toOwnedSlice(allocator);
}

/// IR 消息的其余块 → 一条 Chat 消息。
fn contentMessage(allocator: Allocator, message: ir.Message) Allocator.Error!Value {
    const role: []const u8 = switch (message.role) {
        .assistant => "assistant",
        .tool => "tool",
        .user => "user",
    };
    const split = try splitOutputs(allocator, message.content);

    var out = codec_kit.JsonObjectBuilder.init(allocator);
    try out.text("role", role);
    // 只有存在文本时才发字符串 content；否则发 null（OpenAI 的既有形状）。
    if (split.calls.len == 0 or split.text.len != 0) {
        try out.text("content", split.text);
    } else {
        try out.nullField("content");
    }
    if (split.calls.len != 0) {
        var calls = codec_kit.JsonArrayBuilder.init(allocator);
        for (split.calls) |call| try calls.append(call);
        try out.arr("tool_calls", calls);
    }

    // 图像等非文本块：转成 Chat 的 content 数组形状。
    var images = std.ArrayListUnmanaged(Value).empty;
    for (message.content) |block| switch (block) {
        .image => |image| {
            var image_url = codec_kit.JsonObjectBuilder.init(allocator);
            try image_url.text("url", try std.fmt.allocPrint(allocator, "data:{s};base64,{s}", .{ image.media_type, image.data }));
            var part = codec_kit.JsonObjectBuilder.init(allocator);
            try part.text("type", "image_url");
            try part.obj("image_url", image_url);
            try images.append(allocator, part.value());
        },
        else => {},
    };

    if (images.items.len != 0) {
        var parts = codec_kit.JsonArrayBuilder.init(allocator);
        var text_part = codec_kit.JsonObjectBuilder.init(allocator);
        try text_part.text("type", "text");
        try text_part.text("text", split.text);
        try parts.map(text_part);
        for (images.items) |image| try parts.append(image);
        try out.arr("content", parts);
    }

    return out.value();
}

/// IR usage → `OpenAI` Chat `usage` 对象。
///
/// `prompt_tokens_details.cached_tokens` 始终输出（上游没报时是 0）：真实 `OpenAI`
/// 线格式总是带这个 details 对象，因此 OpenAI 形状的客户端无论有无缓存信息都看到同一
/// 形状。只有增量的 `cache_write_tokens` / `completion_tokens_details.reasoning_tokens`
/// 是有条件的。
fn usageOut(allocator: Allocator, usage: ir.Usage) Allocator.Error!Value {
    var details = codec_kit.JsonObjectBuilder.init(allocator);
    try details.unsigned("cached_tokens", usage.cached_tokens orelse 0);
    try details.optUnsigned("cache_write_tokens", usage.cache_creation_tokens);

    var out = codec_kit.JsonObjectBuilder.init(allocator);
    try out.unsigned("prompt_tokens", usage.prompt_tokens);
    try out.unsigned("completion_tokens", usage.completion_tokens);
    try out.unsigned("total_tokens", usage.prompt_tokens +| usage.completion_tokens);
    try out.obj("prompt_tokens_details", details);
    if (usage.reasoning_tokens) |reasoning| {
        var completion_details = codec_kit.JsonObjectBuilder.init(allocator);
        try completion_details.unsigned("reasoning_tokens", reasoning);
        try out.obj("completion_tokens_details", completion_details);
    }
    return out.value();
}

// ============================================================================
// 有状态流式编码器
// ============================================================================

/// 进程内单调递增的序号：Zig 0.17 的 std 没有全局熵源，流 id 只需本进程内唯一，
/// 因此用序号 + 实例地址生成 v4 形状的字节。
var stream_sequence = std.atomic.Value(u64).init(0);

/// Chat Completions 流编码器：持有整条流稳定的 chunk id，并把工具片段组装成
/// `tool_calls[].function.arguments` 片段。
const OpenAiStreamEncoder = struct {
    allocator: Allocator,
    /// 整条流复用的 chunk id（首帧之后不再变化）。
    id: []const u8,
    model: []const u8,
    created: i64,
    /// 首个出站输出之前是否已经发过 role 帧。
    role_sent: bool = false,
    /// 已经发过 id/name 头帧的工具索引。
    tool_started: std.AutoHashMap(u32, void),
    finished: bool = false,

    fn init(allocator: Allocator) Allocator.Error!*OpenAiStreamEncoder {
        const self = try allocator.create(OpenAiStreamEncoder);

        // Rust 侧是 `chatcmpl-` + uuid v4 的 simple 形式（32 位小写十六进制）。
        const sequence = stream_sequence.fetchAdd(1, .monotonic);
        var bytes: [16]u8 = undefined;
        std.mem.writeInt(u64, bytes[0..8], sequence, .little);
        std.mem.writeInt(u64, bytes[8..16], @as(u64, @intFromPtr(self)) ^ (sequence *% 0x9e37_79b9_7f4a_7c15), .little);
        const hex = std.fmt.bytesToHex(bytes, .lower);
        const id = try std.fmt.allocPrint(allocator, "chatcmpl-{s}", .{&hex});

        self.* = .{
            .allocator = allocator,
            .id = id,
            .model = try allocator.dupe(u8, ""),
            .created = nowSeconds(),
            .tool_started = std.AutoHashMap(u32, void).init(allocator),
        };

        return self;
    }

    pub fn deinit(self: *OpenAiStreamEncoder) void {
        self.allocator.free(self.id);
        self.allocator.free(self.model);
        self.tool_started.deinit();
        self.allocator.destroy(self);
    }

    /// 组装一个 chunk：id/object/created/model 在整条流中保持一致。
    fn chunk(
        self: *const OpenAiStreamEncoder,
        allocator: Allocator,
        delta: Value,
        finish_reason: Value,
    ) Allocator.Error!Value {
        var choice = codec_kit.JsonObjectBuilder.init(allocator);
        try choice.number("index", 0);
        try choice.put("delta", delta);
        try choice.put("finish_reason", finish_reason);

        var choices = codec_kit.JsonArrayBuilder.init(allocator);
        try choices.map(choice);

        var out = codec_kit.JsonObjectBuilder.init(allocator);
        try out.text("id", self.id);
        try out.text("object", "chat.completion.chunk");
        try out.number("created", self.created);
        try out.text("model", self.model);
        try out.arr("choices", choices);
        return out.value();
    }

    /// role 帧：Chat 客户端期望第一个 chunk 携带 `role`。
    fn roleFrame(self: *const OpenAiStreamEncoder, allocator: Allocator) Allocator.Error![]const u8 {
        var delta = codec_kit.JsonObjectBuilder.init(allocator);
        try delta.text("role", "assistant");
        try delta.text("content", "");
        return sse.dataFrame(allocator, try self.chunk(allocator, delta.value(), .null));
    }

    /// 工具调用的第一帧（带 id/name；调用方在缺失时传空串）。
    fn toolStartFrame(
        self: *const OpenAiStreamEncoder,
        allocator: Allocator,
        index: u32,
        id: []const u8,
        name: []const u8,
    ) Allocator.Error![]const u8 {
        var function = codec_kit.JsonObjectBuilder.init(allocator);
        try function.text("name", name);
        try function.text("arguments", "");
        var call = codec_kit.JsonObjectBuilder.init(allocator);
        try call.number("index", @intCast(index));
        try call.text("id", id);
        try call.text("type", "function");
        try call.obj("function", function);
        var calls = codec_kit.JsonArrayBuilder.init(allocator);
        try calls.map(call);
        var delta = codec_kit.JsonObjectBuilder.init(allocator);
        try delta.arr("tool_calls", calls);
        return sse.dataFrame(allocator, try self.chunk(allocator, delta.value(), .null));
    }

    /// 只有 arguments、没有 id/name 的工具头帧（上游没给 start 时发出）。
    fn toolOrphanFrame(self: *const OpenAiStreamEncoder, allocator: Allocator, index: u32) Allocator.Error![]const u8 {
        var function = codec_kit.JsonObjectBuilder.init(allocator);
        try function.text("arguments", "");
        var call = codec_kit.JsonObjectBuilder.init(allocator);
        try call.number("index", @intCast(index));
        try call.text("type", "function");
        try call.obj("function", function);
        var calls = codec_kit.JsonArrayBuilder.init(allocator);
        try calls.map(call);
        var delta = codec_kit.JsonObjectBuilder.init(allocator);
        try delta.arr("tool_calls", calls);
        return sse.dataFrame(allocator, try self.chunk(allocator, delta.value(), .null));
    }

    /// 工具参数增量帧。
    fn toolDeltaFrame(
        self: *const OpenAiStreamEncoder,
        allocator: Allocator,
        index: u32,
        arguments_delta: []const u8,
    ) Allocator.Error![]const u8 {
        var function = codec_kit.JsonObjectBuilder.init(allocator);
        try function.text("arguments", arguments_delta);
        var call = codec_kit.JsonObjectBuilder.init(allocator);
        try call.number("index", @intCast(index));
        try call.obj("function", function);
        var calls = codec_kit.JsonArrayBuilder.init(allocator);
        try calls.map(call);
        var delta = codec_kit.JsonObjectBuilder.init(allocator);
        try delta.arr("tool_calls", calls);
        return sse.dataFrame(allocator, try self.chunk(allocator, delta.value(), .null));
    }

    /// usage 帧的 choices 必须非空：`choices: []` 会被大多数客户端拒绝。
    fn usageFrame(self: *const OpenAiStreamEncoder, allocator: Allocator, usage: ir.Usage) Allocator.Error![]const u8 {
        var delta = codec_kit.JsonObjectBuilder.init(allocator);
        var payload = try self.chunk(allocator, delta.value(), .null);
        try payload.object.put(allocator, "usage", try usageOut(allocator, usage));
        return sse.dataFrame(allocator, payload);
    }

    fn doneFrame(allocator: Allocator) Allocator.Error![]const u8 {
        return allocator.dupe(u8, "data: [DONE]\n\n");
    }

    pub fn encodeEvent(
        self: *OpenAiStreamEncoder,
        allocator: Allocator,
        event: *const ir.StreamEvent,
    ) anyerror![][]const u8 {
        switch (event.*) {
            .message_start => |start| {
                // 信任上游的 id/model；缺失时保留自生成的 id。
                if (start.id.len != 0) {
                    const next = try self.allocator.dupe(u8, start.id);
                    self.allocator.free(self.id);
                    self.id = next;
                }
                const next_model = try self.allocator.dupe(u8, start.model);
                self.allocator.free(self.model);
                self.model = next_model;
                self.role_sent = true;
                const frames = try allocator.alloc([]const u8, 1);
                frames[0] = try self.roleFrame(allocator);
                return frames;
            },
            else => {},
        }

        var out = std.ArrayListUnmanaged([]const u8).empty;

        // 先补 role 帧：Chat 客户端期望第一个 chunk 携带 role。
        if (!self.role_sent) {
            self.role_sent = true;
            try out.append(allocator, try self.roleFrame(allocator));
        }

        switch (event.*) {
            .text_delta => |delta| {
                var payload = codec_kit.JsonObjectBuilder.init(allocator);
                try payload.text("content", delta.text);
                try out.append(allocator, try sse.dataFrame(allocator, try self.chunk(allocator, payload.value(), .null)));
            },
            .thinking_delta => |delta| {
                var payload = codec_kit.JsonObjectBuilder.init(allocator);
                try payload.text("reasoning_content", delta.text);
                try out.append(allocator, try sse.dataFrame(allocator, try self.chunk(allocator, payload.value(), .null)));
            },
            .tool_call_start => |start| {
                try self.tool_started.put(start.index, {});
                try out.append(allocator, try self.toolStartFrame(allocator, start.index, start.id, start.name));
            },
            .tool_call_delta => |delta| {
                // 组装必须在没有 start 时也能工作：补一个没有 id/name 的头帧，
                // 否则客户端收到的是一串无主的参数。
                if (!self.tool_started.contains(delta.index)) {
                    try self.tool_started.put(delta.index, {});
                    try out.append(allocator, try self.toolOrphanFrame(allocator, delta.index));
                }

                try out.append(allocator, try self.toolDeltaFrame(allocator, delta.index, delta.arguments_delta));
            },
            .message_delta => |delta| {
                if (delta.usage) |usage| try out.append(allocator, try self.usageFrame(allocator, usage));
            },
            .message_stop => |stop| {
                var payload = codec_kit.JsonObjectBuilder.init(allocator);
                try out.append(allocator, try sse.dataFrame(allocator, try self.chunk(
                    allocator,
                    payload.value(),
                    .{ .string = stopReasonText(stop.reason) },
                )));

                try out.append(allocator, try doneFrame(allocator));
                self.finished = true;
            },
            // 厂商私有事件在 OpenAI Chat 里没有表示：显式忽略，而不是依赖 catch-all。
            .raw => {},
            .error_event => |event_error| {
                var error_payload = codec_kit.JsonObjectBuilder.init(allocator);
                try error_payload.text("message", event_error.message);
                try error_payload.text("type", "api_error");
                var payload = codec_kit.JsonObjectBuilder.init(allocator);
                try payload.obj("error", error_payload);
                try out.append(allocator, try sse.dataFrame(allocator, payload.value()));
            },
            // 上面已经早返回。
            .message_start => unreachable,
        }

        return out.toOwnedSlice(allocator);
    }

    pub fn finish(self: *OpenAiStreamEncoder, allocator: Allocator) anyerror![][]const u8 {
        // 没发过 [DONE] 就补一个：客户端靠它判断流结束，否则会永远挂着。
        if (self.finished) return &.{};
        self.finished = true;
        const frames = try allocator.alloc([]const u8, 1);
        frames[0] = try doneFrame(allocator);
        return frames;
    }

    /// 标记上游已经发过 [DONE]：调用方（管线层的帧扫描器）看到 [DONE] 时调用，
    /// 这样 `finish()` 不会补第二个 —— `OpenAI` 客户端把两次 [DONE] 当作两次流终止。
    pub fn markDone(self: *OpenAiStreamEncoder) void {
        self.finished = true;
    }
};

const __colocated_test_namespace = @This();

// ---- 合并自 protocol-bridge/tests/openai.zig ----
const test_protocol_bridge_tests_openai = struct {
    // `OpenAI` Chat Completions 编解码器的行为测试。
    //
    // 两张行为地图：无损双向往返（IR 作为中枢的硬契约），以及流式输出的形状约束 ——
    // 整条流 id 稳定、usage 帧 choices 非空、工具片段保持各自的 index。后三条对应仓库里
    // 已经记录的反例（旧 Gemini 侧每个 chunk 生成新 uuid、usage 帧 `choices: []`、工具
    // index 硬编码为 0）。

    const std_ct = @import("std");

    const adapter_ct = @import("adapter.zig");

    const claude_ct = @import("claude.zig");

    const ir_ct = @import("ir.zig");

    const openai = __colocated_test_namespace;

    fn parseJson(allocator: Allocator, text: []const u8) Value {
        return std_ct.json.parseFromSliceLeaky(Value, allocator, text, .{}) catch unreachable;
    }

    /// 把编码器输出的帧拆成 JSON（跳过 `[DONE]`）。与 Rust 版一致，每帧只看第一个
    /// `data: ` 行。
    fn framesToValues(allocator: Allocator, frames: []const []const u8) Allocator.Error![]Value {
        var out = std_ct.ArrayListUnmanaged(Value).empty;
        for (frames) |frame| {
            var lines = std_ct.mem.splitScalar(u8, frame, '\n');
            while (lines.next()) |line| {
                if (!std_ct.mem.startsWith(u8, line, "data: ")) continue;
                const data = line["data: ".len..];
                if (!std_ct.mem.eql(u8, data, "[DONE]")) {
                    const parsed: ?Value = std_ct.json.parseFromSliceLeaky(Value, allocator, data, .{}) catch null;
                    if (parsed) |value| try out.append(allocator, value);
                }
                break;
            }
        }
        return out.toOwnedSlice(allocator);
    }

    fn hasDone(frames: []const []const u8) bool {
        for (frames) |frame| {
            if (std_ct.mem.indexOf(u8, frame, "[DONE]") != null) return true;
        }
        return false;
    }

    fn mkRequest(model: []const u8) ir_ct.LlmRequest {
        return .{ .model = model, .extra = std_ct.json.ObjectMap.empty };
    }

    // ---------- 请求方向 ----------

    // 请求往返：messages / tools / tool_choice / 采样参数都要穿过 IR 往返。防止
    // “只搬 model+messages、吃掉 tools 与会话参数” 的新编解码器。
    test "openai 请求往返保留 tools 与采样参数" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = openai.codec();

        const body =
            \\{"model":"gpt-x","temperature":0.5,"top_p":0.9,"max_tokens":256,"messages":[
            \\{"role":"system","content":"be terse"},
            \\{"role":"user","content":"hi"}],
            \\"tools":[{"type":"function","function":{"name":"search","description":"find things","parameters":{"type":"object","properties":{"q":{"type":"string"}}}}}],
            \\"tool_choice":"auto"}
        ;

        const decoded = try codec_ct.decodeRequest(allocator, body);
        try std_ct.testing.expectEqualStrings("gpt-x", decoded.model);
        try std_ct.testing.expectEqual(@as(usize, 1), decoded.system.len);
        try std_ct.testing.expectEqualStrings("be terse", decoded.system[0].text);
        try std_ct.testing.expectEqual(@as(usize, 1), decoded.messages.len);
        try std_ct.testing.expectEqual(@as(usize, 1), decoded.tools.len);
        try std_ct.testing.expectEqualStrings("search", decoded.tools[0].name);
        try std_ct.testing.expectEqualStrings("object", ir_ct.valueString(decoded.tools[0].input_schema, "type").?);
        const sampling = decoded.sampling.?;
        try std_ct.testing.expectEqual(@as(?f64, 0.5), sampling.temperature);
        try std_ct.testing.expectEqual(@as(?f64, 0.9), sampling.top_p);
        try std_ct.testing.expectEqual(@as(?u64, 256), sampling.max_tokens);

        // 回到 Chat 形状：system 重新插回第一条消息，tools 回到 function 包装里。
        const out = parseJson(allocator, try codec_ct.encodeRequest(allocator, &decoded));
        try std_ct.testing.expectEqualStrings("gpt-x", ir_ct.valueString(out, "model").?);
        const messages = ir_ct.valueArray(out, "messages").?;
        try std_ct.testing.expectEqualStrings("system", ir_ct.valueString(messages.items[0], "role").?);
        try std_ct.testing.expectEqualStrings("be terse", ir_ct.valueString(messages.items[0], "content").?);
        const tools = ir_ct.valueArray(out, "tools").?;
        const function = ir_ct.valueField(tools.items[0], "function").?;
        try std_ct.testing.expectEqualStrings("search", ir_ct.valueString(function, "name").?);
        try std_ct.testing.expectEqualStrings("auto", ir_ct.valueString(out, "tool_choice").?);
        try std_ct.testing.expectEqual(@as(f64, 0.5), ir_ct.valueFloat(out, "temperature").?);
    }

    // 未知顶层字段不得被丢弃：厂商扩展参数必须原样到达上游。
    test "openai 请求保留未知字段" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = openai.codec();

        const body =
            \\{"model":"gpt-x","messages":[{"role":"user","content":"hi"}],
            \\"vendor_specific_flag":{"nested":true}}
        ;

        const decoded = try codec_ct.decodeRequest(allocator, body);
        const out = parseJson(allocator, try codec_ct.encodeRequest(allocator, &decoded));
        const flag = ir_ct.valueField(out, "vendor_specific_flag").?;
        try std_ct.testing.expect(ir_ct.valueBool(flag, "nested").?);
    }

    // 流式请求必须注入 stream_options.include_usage（否则上游不返回 usage，计费缺少
    // 数据）；客户端显式给出的 stream_options 不得被覆盖。
    test "openai 流式请求注入 stream_options.include_usage 且不覆盖已有值" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = openai.codec();

        var request = mkRequest("gpt-x");
        request.stream = true;
        const out = parseJson(allocator, try codec_ct.encodeRequest(allocator, &request));
        try std_ct.testing.expect(ir_ct.valueBool(ir_ct.valueField(out, "stream_options").?, "include_usage").?);

        // 客户端提供的 stream_options 优先。
        try request.extra.put(allocator, "stream_options", parseJson(allocator, "{\"include_usage\":false}"));
        const again = parseJson(allocator, try codec_ct.encodeRequest(allocator, &request));
        try std_ct.testing.expect(!ir_ct.valueBool(ir_ct.valueField(again, "stream_options").?, "include_usage").?);
    }

    // 工具消息的 tool_call_id 必须变成 ToolResult 关联，而不是丢掉关联的纯文本。
    test "openai tool 消息映射为 tool_result 块" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = openai.codec();

        const body =
            \\{"model":"gpt-x","messages":[
            \\{"role":"assistant","content":null,"tool_calls":[
            \\  {"id":"call_1","type":"function","function":{"name":"search","arguments":"{\"q\":\"ferrite\"}"}}]},
            \\{"role":"tool","tool_call_id":"call_1","content":"3 results"}]}
        ;

        const decoded = try codec_ct.decodeRequest(allocator, body);

        const assistant = decoded.messages[0];
        try std_ct.testing.expectEqual(ir_ct.Role.assistant, assistant.role);
        var saw_tool_use = false;
        for (assistant.content) |block| switch (block) {
            .tool_use => |tool| {
                try std_ct.testing.expectEqualStrings("call_1", tool.id);
                try std_ct.testing.expectEqualStrings("search", tool.name);
                // arguments 字符串必须被解析成 JSON。
                try std_ct.testing.expectEqualStrings("ferrite", ir_ct.valueString(tool.input, "q").?);
                saw_tool_use = true;
            },
            else => {},
        };
        try std_ct.testing.expect(saw_tool_use);

        const tool_message = decoded.messages[1];
        try std_ct.testing.expectEqual(ir_ct.Role.tool, tool_message.role);
        var saw_result = false;
        for (tool_message.content) |block| switch (block) {
            .tool_result => |result| {
                if (std_ct.mem.eql(u8, result.tool_use_id, "call_1") and
                    std_ct.mem.eql(u8, result.content, "3 results")) saw_result = true;
            },
            else => {},
        };
        try std_ct.testing.expect(saw_result);
    }

    // Claude 的多个 `tool_result` 块（并行工具调用）必须各自展开成一条 `role:"tool"`
    // 消息：Chat 用 `tool_call_id` 一条对一个结果，只发第一条会让其余结果凭空消失。
    // 同一 user 消息里的正文也必须保留，不能被工具结果吞掉。
    test "claude 多个 tool_result 各展开为一条 tool 消息" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = openai.codec();

        const body =
            \\{"model":"claude-x","max_tokens":64,"messages":[
            \\{"role":"user","content":[
            \\  {"type":"tool_result","tool_use_id":"tu_1","content":"first"},
            \\  {"type":"tool_result","tool_use_id":"tu_2","content":"second"},
            \\  {"type":"text","text":"and carry on"}]}]}
        ;

        const decoded = try claude_ct.codec().decodeRequest(allocator, body);
        const out = parseJson(allocator, try codec_ct.encodeRequest(allocator, &decoded));
        const messages = ir_ct.valueArray(out, "messages").?;

        // 两条工具结果 + 一条正文消息。
        try std_ct.testing.expectEqual(@as(usize, 3), messages.items.len);
        try std_ct.testing.expectEqualStrings("tool", ir_ct.valueString(messages.items[0], "role").?);
        try std_ct.testing.expectEqualStrings("tu_1", ir_ct.valueString(messages.items[0], "tool_call_id").?);
        try std_ct.testing.expectEqualStrings("first", ir_ct.valueString(messages.items[0], "content").?);
        try std_ct.testing.expectEqualStrings("tool", ir_ct.valueString(messages.items[1], "role").?);
        try std_ct.testing.expectEqualStrings("tu_2", ir_ct.valueString(messages.items[1], "tool_call_id").?);
        try std_ct.testing.expectEqualStrings("second", ir_ct.valueString(messages.items[1], "content").?);
        try std_ct.testing.expectEqualStrings("user", ir_ct.valueString(messages.items[2], "role").?);
        try std_ct.testing.expectEqualStrings("and carry on", ir_ct.valueString(messages.items[2], "content").?);

        // 纯工具结果消息只产出工具消息，不补一条空内容消息。
        const pure = try claude_ct.codec().decodeRequest(allocator,
            \\{"model":"claude-x","max_tokens":64,"messages":[
            \\{"role":"user","content":[
            \\  {"type":"tool_result","tool_use_id":"tu_1","content":"only"}]}]}
        );
        const pure_out = parseJson(allocator, try codec_ct.encodeRequest(allocator, &pure));
        const pure_messages = ir_ct.valueArray(pure_out, "messages").?;
        try std_ct.testing.expectEqual(@as(usize, 1), pure_messages.items.len);
        try std_ct.testing.expectEqualStrings("tool", ir_ct.valueString(pure_messages.items[0], "role").?);
        try std_ct.testing.expectEqualStrings("only", ir_ct.valueString(pure_messages.items[0], "content").?);
    }

    // data URL 图像必须变成 Image 块（不是 Unknown），跨格式图像转换才能工作。
    test "openai data URL 图像转换为 image 块" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = openai.codec();

        const body =
            \\{"model":"gpt-x","messages":[{"role":"user","content":[
            \\{"type":"text","text":"look"},
            \\{"type":"image_url","image_url":{"url":"data:image/png;base64,AAAB"}}]}]}
        ;

        const decoded = try codec_ct.decodeRequest(allocator, body);
        var media_type: []const u8 = "";
        var data: []const u8 = "";
        for (decoded.messages[0].content) |block| switch (block) {
            .image => |image| {
                media_type = image.media_type;
                data = image.data;
            },
            else => {},
        };
        try std_ct.testing.expectEqualStrings("image/png", media_type);
        // base64 载荷必须剥掉 data URL 前缀。
        try std_ct.testing.expectEqualStrings("AAAB", data);
    }

    // 远程 URL 图像无法用 base64 形状表达；原样保留而不是丢掉。
    test "openai 远程 URL 图像以 unknown 保留" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = openai.codec();

        const body =
            \\{"model":"gpt-x","messages":[{"role":"user","content":[
            \\{"type":"image_url","image_url":{"url":"https://example.com/a.png"}}]}]}
        ;

        const decoded = try codec_ct.decodeRequest(allocator, body);
        var found = false;
        for (decoded.messages[0].content) |block| switch (block) {
            .unknown => |raw| {
                const image_url = ir_ct.valueField(raw, "image_url") orelse continue;
                if (ir_ct.valueString(image_url, "url")) |url| {
                    if (std_ct.mem.eql(u8, url, "https://example.com/a.png")) found = true;
                }
            },
            else => {},
        };
        try std_ct.testing.expect(found);
    }

    // ---------- 响应方向 ----------

    test "openai 响应解码映射文本、工具与 usage" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = openai.codec();

        const body =
            \\{"id":"chatcmpl-1","model":"gpt-x","choices":[{"index":0,"message":{
            \\"role":"assistant","content":"using a tool","tool_calls":[
            \\  {"id":"call_9","type":"function","function":{"name":"search","arguments":"{\"q\":\"z\"}"}}]},
            \\"finish_reason":"tool_calls"}],
            \\"usage":{"prompt_tokens":12,"completion_tokens":4,
            \\"prompt_tokens_details":{"cached_tokens":5}}}
        ;

        const response = try codec_ct.decodeResponse(allocator, body);
        try std_ct.testing.expectEqualStrings("chatcmpl-1", response.id);
        try std_ct.testing.expectEqual(ir_ct.StopReason.tool_use, response.stop_reason);
        try std_ct.testing.expectEqual(@as(u64, 12), response.usage.prompt_tokens);
        try std_ct.testing.expectEqual(@as(u64, 4), response.usage.completion_tokens);
        try std_ct.testing.expectEqual(@as(?u64, 5), response.usage.cached_tokens);

        var saw_tool = false;
        for (response.outputs) |block| switch (block) {
            .tool_use => |tool| {
                if (std_ct.mem.eql(u8, tool.id, "call_9")) saw_tool = true;
            },
            else => {},
        };
        try std_ct.testing.expect(saw_tool);
    }

    test "openai 响应编码使用 chat 结构" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = openai.codec();

        const response = ir_ct.LlmResponse{
            .id = "chatcmpl-2",
            .model = "gpt-x",
            .outputs = &.{
                ir_ct.ContentBlock{ .text = "hi" },
                ir_ct.ContentBlock{ .tool_use = .{
                    .id = "call_9",
                    .name = "search",
                    .input = parseJson(allocator, "{\"q\":\"z\"}"),
                } },
            },
            .usage = .{ .prompt_tokens = 1, .completion_tokens = 2 },
            .stop_reason = .tool_use,
        };

        const out = parseJson(allocator, try codec_ct.encodeResponse(allocator, &response));
        try std_ct.testing.expectEqualStrings("chat.completion", ir_ct.valueString(out, "object").?);
        const choice = ir_ct.valueArray(out, "choices").?.items[0];
        const message = ir_ct.valueField(choice, "message").?;
        const calls = ir_ct.valueArray(message, "tool_calls").?;
        try std_ct.testing.expectEqualStrings("call_9", ir_ct.valueString(calls.items[0], "id").?);
        try std_ct.testing.expectEqualStrings("tool_calls", ir_ct.valueString(choice, "finish_reason").?);
        try std_ct.testing.expectEqual(@as(i64, 3), ir_ct.valueInt(ir_ct.valueField(out, "usage").?, "total_tokens").?);
    }

    // ---------- 流式解码 ----------

    // 一帧同时携带 choices 与 usage（include_usage 的末帧形状）时，两类事件都必须产出。
    // 防止 “只取 choices、把流式 usage 整个丢掉” —— 计费会丢掉一整条流的数据。
    test "openai 事件解码处理 choices 时同时产出 usage 事件" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = openai.codec();

        const frame =
            \\{"id":"chatcmpl-1","choices":[{"index":0,"delta":{"content":"hi"},"finish_reason":"stop"}],"usage":{"prompt_tokens":7,"completion_tokens":2}}
        ;

        const events = try codec_ct.decodeEvent(allocator, frame);
        var saw_text = false;
        var saw_stop = false;
        var saw_usage = false;
        for (events) |event| switch (event) {
            .text_delta => |delta| {
                if (std_ct.mem.eql(u8, delta.text, "hi")) saw_text = true;
            },
            .message_stop => saw_stop = true,
            .message_delta => |delta| {
                if (delta.usage) |usage| {
                    if (usage.prompt_tokens == 7) saw_usage = true;
                }
            },
            else => {},
        };
        try std_ct.testing.expect(saw_text);
        try std_ct.testing.expect(saw_stop);
        try std_ct.testing.expect(saw_usage);
    }

    // `[DONE]` 是控制帧：不是内容，也不是错误。
    test "openai 事件解码忽略 [DONE] 与无效帧" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = openai.codec();

        for ([_][]const u8{ "[DONE]", "", "   ", "not json" }) |frame| {
            const events = try codec_ct.decodeEvent(allocator, frame);
            try std_ct.testing.expectEqual(@as(usize, 0), events.len);
        }
    }

    /// 解码出的工具调用起始片段样本。
    const ToolCallStartSample = struct { index: u32, name: []const u8 };

    // 工具片段的 index 必须取自 chunk 本身；硬编码会把并行调用搅在一起。
    test "openai 事件解码保留工具调用索引" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = openai.codec();

        const frames = [_][]const u8{
            \\{"choices": [{"index": 0, "delta": {"tool_calls": [
            \\  {"index": 0, "id": "c0", "type": "function", "function": {"name": "a", "arguments": ""}}]}, "finish_reason": null}]}
            ,
            \\{"choices": [{"index": 0, "delta": {"tool_calls": [
            \\  {"index": 1, "id": "c1", "type": "function", "function": {"name": "b", "arguments": ""}}]}, "finish_reason": null}]}
            ,
            \\{"choices": [{"index": 0, "delta": {"tool_calls": [
            \\  {"index": 1, "function": {"arguments": "{\"k\":"}}]}, "finish_reason": null}]}
            ,
            \\{"choices": [{"index": 0, "delta": {"tool_calls": [
            \\  {"index": 1, "function": {"arguments": "1}"}}]}, "finish_reason": null}]}
            ,
        };

        var starts = std_ct.ArrayListUnmanaged(ToolCallStartSample).empty;
        var args_by_index = std_ct.AutoHashMap(u32, std_ct.ArrayListUnmanaged(u8)).init(allocator);
        for (frames) |frame| {
            for (try codec_ct.decodeEvent(allocator, frame)) |event| {
                switch (event) {
                    .tool_call_start => |start| try starts.append(allocator, .{ .index = start.index, .name = start.name }),
                    .tool_call_delta => |delta| {
                        const entry = try args_by_index.getOrPut(delta.index);
                        if (!entry.found_existing) entry.value_ptr.* = .empty;
                        try entry.value_ptr.appendSlice(allocator, delta.arguments_delta);
                    },
                    else => {},
                }
            }
        }

        try std_ct.testing.expectEqual(@as(usize, 2), starts.items.len);
        try std_ct.testing.expectEqual(@as(u32, 0), starts.items[0].index);
        try std_ct.testing.expectEqualStrings("a", starts.items[0].name);
        try std_ct.testing.expectEqual(@as(u32, 1), starts.items[1].index);
        try std_ct.testing.expectEqualStrings("b", starts.items[1].name);
        try std_ct.testing.expectEqualStrings("{\"k\":1}", args_by_index.get(1).?.items);
        // index 0 的片段不该出现（它没有 delta）。
        try std_ct.testing.expect(!args_by_index.contains(0));
    }

    // ---------- 流式编码 ----------

    // **硬反例**：chunk id 在整条流中稳定。旧 Gemini 侧每个 chunk 生成新 uuid，客户端
    // 与流式聚合会把一次补全当成多次。这里收集每帧的 id 并断言全部相等。
    test "openai 编码器在流中保持 chunk 的 id 稳定" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = openai.codec();
        const encoder = try codec_ct.streamEncoder(allocator);
        defer encoder.deinit();

        var frames = std_ct.ArrayListUnmanaged([]const u8).empty;
        const start = ir_ct.StreamEvent{ .message_start = .{ .id = "chatcmpl-fixed", .model = "gpt-x" } };
        try frames.appendSlice(allocator, try encoder.encodeEvent(allocator, &start));
        for ([_][]const u8{ "a", "b", "c" }) |text| {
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

    // usage 帧的 choices 必须非空：`choices: []` 会被大多数客户端拒绝。
    test "openai 编码器的 usage 块包含非空 choices" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = openai.codec();
        const encoder = try codec_ct.streamEncoder(allocator);
        defer encoder.deinit();

        const event = ir_ct.StreamEvent{ .message_delta = .{ .usage = .{
            .prompt_tokens = 5,
            .completion_tokens = 6,
        } } };
        const frames = try encoder.encodeEvent(allocator, &event);

        var usage_frame: ?Value = null;
        for (try framesToValues(allocator, frames)) |value| {
            if (ir_ct.valueField(value, "usage") != null) usage_frame = value;
        }
        try std_ct.testing.expect(usage_frame != null);

        const choices = ir_ct.valueArray(usage_frame.?, "choices").?;
        try std_ct.testing.expect(choices.items.len != 0);
        try std_ct.testing.expectEqual(
            @as(i64, 11),
            ir_ct.valueInt(ir_ct.valueField(usage_frame.?, "usage").?, "total_tokens").?,
        );
    }

    // 流必须以 `data: [DONE]` 结束；重复 finish 不得再发一次。
    test "openai 编码器仅发送一次 [DONE]" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = openai.codec();
        const encoder = try codec_ct.streamEncoder(allocator);
        defer encoder.deinit();

        const stop = ir_ct.StreamEvent{ .message_stop = .{ .reason = .stop } };
        const frames = try encoder.encodeEvent(allocator, &stop);
        try std_ct.testing.expect(hasDone(frames));

        const again = try encoder.finish(allocator);
        try std_ct.testing.expect(!hasDone(again));
    }

    // 流在没有 MessageStop 的情况下断开时，finish 必须补发 [DONE]，否则客户端永远挂着。
    test "openai 编码器 finish 补齐 [DONE]" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = openai.codec();
        const encoder = try codec_ct.streamEncoder(allocator);
        defer encoder.deinit();

        const delta = ir_ct.StreamEvent{ .text_delta = .{ .index = 0, .text = "partial" } };
        _ = try encoder.encodeEvent(allocator, &delta);

        const out = try encoder.finish(allocator);
        try std_ct.testing.expect(hasDone(out));
    }

    // 工具片段在输出侧必须组装成 tool_calls 片段，并保持 index。
    test "openai 编码器发送带索引的 tool_calls 片段" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = openai.codec();
        const encoder = try codec_ct.streamEncoder(allocator);
        defer encoder.deinit();

        var frames = std_ct.ArrayListUnmanaged([]const u8).empty;
        const start = ir_ct.StreamEvent{ .tool_call_start = .{ .index = 2, .id = "call_2", .name = "search" } };
        try frames.appendSlice(allocator, try encoder.encodeEvent(allocator, &start));
        const first = ir_ct.StreamEvent{ .tool_call_delta = .{ .index = 2, .arguments_delta = "{\"q\":" } };
        try frames.appendSlice(allocator, try encoder.encodeEvent(allocator, &first));
        const second = ir_ct.StreamEvent{ .tool_call_delta = .{ .index = 2, .arguments_delta = "\"y\"}" } };
        try frames.appendSlice(allocator, try encoder.encodeEvent(allocator, &second));

        var call_frames = std_ct.ArrayListUnmanaged(Value).empty;
        for (try framesToValues(allocator, frames.items)) |value| {
            const delta = ir_ct.valueField(ir_ct.valueArray(value, "choices").?.items[0], "delta").?;
            if (ir_ct.valueField(delta, "tool_calls") != null) try call_frames.append(allocator, value);
        }

        try std_ct.testing.expectEqual(@as(usize, 3), call_frames.items.len);

        const first_calls = ir_ct.valueArray(
            ir_ct.valueField(ir_ct.valueArray(call_frames.items[0], "choices").?.items[0], "delta").?,
            "tool_calls",
        ).?;
        try std_ct.testing.expectEqualStrings("call_2", ir_ct.valueString(first_calls.items[0], "id").?);
        try std_ct.testing.expectEqualStrings(
            "search",
            ir_ct.valueString(ir_ct.valueField(first_calls.items[0], "function").?, "name").?,
        );

        var args = std_ct.ArrayListUnmanaged(u8).empty;
        for (call_frames.items[1..]) |value| {
            const delta = ir_ct.valueField(ir_ct.valueArray(value, "choices").?.items[0], "delta").?;
            const calls = ir_ct.valueArray(delta, "tool_calls").?;
            const function = ir_ct.valueField(calls.items[0], "function").?;
            try args.appendSlice(allocator, ir_ct.valueString(function, "arguments") orelse "");
        }
        try std_ct.testing.expectEqualStrings("{\"q\":\"y\"}", args.items);

        for (call_frames.items) |value| {
            const delta = ir_ct.valueField(ir_ct.valueArray(value, "choices").?.items[0], "delta").?;
            const calls = ir_ct.valueArray(delta, "tool_calls").?;
            try std_ct.testing.expectEqual(@as(i64, 2), ir_ct.valueInt(calls.items[0], "index").?);
        }
    }

    // 没有 start 的片段仍必须输出（补一个无 id 的头帧），而不是丢掉整个调用。
    test "openai 编码器缺少 tool_call_start 仍发送工具增量" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = openai.codec();
        const encoder = try codec_ct.streamEncoder(allocator);
        defer encoder.deinit();

        const delta = ir_ct.StreamEvent{ .tool_call_delta = .{ .index = 0, .arguments_delta = "{}" } };
        const frames = try encoder.encodeEvent(allocator, &delta);

        var saw_tool_frame = false;
        for (try framesToValues(allocator, frames)) |value| {
            const choices = ir_ct.valueArray(value, "choices") orelse continue;
            if (choices.items.len == 0) continue;
            const delta_value = ir_ct.valueField(choices.items[0], "delta") orelse continue;
            if (ir_ct.valueField(delta_value, "tool_calls") != null) saw_tool_frame = true;
        }
        try std_ct.testing.expect(saw_tool_frame);
    }

    test "openai 编解码器报告 openai 格式" {
        try std_ct.testing.expectEqual(adapter_ct.Protocol.openai, openai.codec().format());
    }

    // 两跳不变量：Chat 体 → IR → Chat 体保留核心字段（旧中枢路径的回归）。
    test "openai 两跳往返保持稳定" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = openai.codec();

        const body =
            \\{"model":"gpt-x","messages":[{"role":"user","content":"ping"}],"temperature":0.2}
        ;

        const decoded = try codec_ct.decodeRequest(allocator, body);
        const out = parseJson(allocator, try codec_ct.encodeRequest(allocator, &decoded));

        try std_ct.testing.expectEqualStrings("gpt-x", ir_ct.valueString(out, "model").?);
        const messages = ir_ct.valueArray(out, "messages").?;
        try std_ct.testing.expectEqualStrings("ping", ir_ct.valueString(messages.items[0], "content").?);
        try std_ct.testing.expectEqual(@as(f64, 0.2), ir_ct.valueFloat(out, "temperature").?);
        // 没设 stream 时绝不能凭空注入 stream_options（会让上游把非流式请求当流式）。
        try std_ct.testing.expect(ir_ct.valueField(out, "stream_options") == null);
    }

    // IR 里没有 system 就不能产出空 system 消息（会污染下游 schema）。
    test "openai 请求编码省略缺失的 system" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = openai.codec();

        var request = mkRequest("gpt-x");
        request.messages = &.{ir_ct.Message{
            .role = .user,
            .content = &.{ir_ct.ContentBlock{ .text = "hi" }},
        }};
        request.sampling = .{ .extra = std_ct.json.ObjectMap.empty };

        const out = parseJson(allocator, try codec_ct.encodeRequest(allocator, &request));
        const messages = ir_ct.valueArray(out, "messages").?;
        try std_ct.testing.expectEqual(@as(usize, 1), messages.items.len);
        try std_ct.testing.expectEqualStrings("user", ir_ct.valueString(messages.items[0], "role").?);
    }

    test "usage 往返保留 cache_write_tokens 与 reasoning_tokens" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = openai.codec();

        const body =
            \\{"id":"chatcmpl-u","model":"gpt-x","choices":[{"index":0,
            \\"message":{"role":"assistant","content":"hi"},"finish_reason":"stop"}],
            \\"usage":{"prompt_tokens":100,"completion_tokens":40,
            \\"prompt_tokens_details":{"cached_tokens":30,"cache_write_tokens":20},
            \\"completion_tokens_details":{"reasoning_tokens":12}}}
        ;

        const response = try codec_ct.decodeResponse(allocator, body);
        // OpenAI 的 `prompt_tokens` 已经是总量；不得被子集削减。
        try std_ct.testing.expectEqual(@as(u64, 100), response.usage.prompt_tokens);
        try std_ct.testing.expectEqual(@as(?u64, 30), response.usage.cached_tokens);
        try std_ct.testing.expectEqual(@as(?u64, 20), response.usage.cache_creation_tokens);
        try std_ct.testing.expectEqual(@as(?u64, 12), response.usage.reasoning_tokens);

        // 往返：细节数量必须穿过 IR → OpenAI 编码。
        const out = parseJson(allocator, try codec_ct.encodeResponse(allocator, &response));
        const usage = ir_ct.valueField(out, "usage").?;
        try std_ct.testing.expectEqual(
            @as(i64, 20),
            ir_ct.valueInt(ir_ct.valueField(usage, "prompt_tokens_details").?, "cache_write_tokens").?,
        );
        try std_ct.testing.expectEqual(
            @as(i64, 12),
            ir_ct.valueInt(ir_ct.valueField(usage, "completion_tokens_details").?, "reasoning_tokens").?,
        );
    }
};
test {
    std.testing.refAllDecls(test_protocol_bridge_tests_openai);
}
