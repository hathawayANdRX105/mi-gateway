//! `OpenAI` Responses API 编解码器 —— IR ↔ `/v1/responses`（WP5）。
//!
//! 本 crate 里**第一个全新格式**（其余都是从旧编解码器迁移而来），用来验证两跳抽象
//! 的可扩展性：增加一种格式只需实现这一个 trait，而不是为每个既有格式各配一个转换器。
//!
//! ## 与 Chat Completions 的关键形状差异
//!
//! 两个 API 都叫 `OpenAI`，但形状不同，混用会静默出错：
//!
//! - 工具定义是**扁平**的 `{type:"function", name, description, parameters}`，
//!   不像 Chat 那样包在 `function` 子对象里。
//! - 系统提示是 `instructions`，不是 messages 里的 system 角色。
//! - 输入是 `input`（字符串、消息数组，或含 `function_call` / `function_call_output`
//!   的条目数组），不是 `messages`。
//! - 输出是 `output[]` 条目（`message` / `function_call` / `reasoning`），不是
//!   `choices[]`。
//! - 流式是一组**生命周期事件**（`response.created` → `output_item.added` →
//!   `*_delta` → `*_done` → `response.completed`），客户端解析器严格依赖顺序：收到
//!   没有 `response.created` / `output_item.added` 的 delta 会直接失败。
//!
//! 因此本模块的 `StreamEncoder` 按需补出这些边界事件 —— 编码侧必须有状态，它住在
//! [`responses_stream`]（本编解码器仅编码的一部分）。
//!
//! ## 线上模型
//!
//! 每个 Responses 字段名只在 [`responses_items`]（请求、响应与流共享的形状）或本文件
//! 的 DTO 里声明一次；编解码体就是 decode → IR 与 IR → wire 结构 → 字节。字段一律
//! 宽松解码（类型不匹配降级为默认值），旧的手工键表正是这些声明字段集合 —— 不会再
//! 漂移。与兄弟编解码器不同，本模块**没有** flatten 的 `extra` 映射：旧解码器只把
//! 三个未建模键通过 IR extra 转发（是允许清单，不是排除清单），所以那三个键声明为
//! 字段，其余未建模键逐个丢弃。
//!
//! [`responses_stream`]: responses_stream.zig
//! [`responses_items`]: responses_items.zig

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

const adapter = @import("adapter.zig");
const ir = @import("ir.zig");
const codec_kit = @import("codec_kit.zig");
const format_codec = @import("format_codec.zig");
const responses_items = @import("responses_items.zig");
const responses_stream = @import("responses_stream.zig");

fn eq(left: []const u8, right: []const u8) bool {
    return std.mem.eql(u8, left, right);
}

/// 单元素事件切片。
fn singleEvent(allocator: Allocator, event: ir.StreamEvent) Allocator.Error![]const ir.StreamEvent {
    const events = try allocator.alloc(ir.StreamEvent, 1);
    events[0] = event;
    return events;
}

/// `Value::as_u64` 的等价物：只有非负整数成立（浮点、字符串、负数都不是）。
fn asUnsigned(value: Value) ?u64 {
    switch (value) {
        .integer => |number| {
            if (number < 0) return null;
            return @intCast(number);
        },
        else => return null,
    }
}

/// `output_index` → IR 索引（缺失/类型错读 0，超出 `u32` 饱和）。
fn outputIndex(event: Value) u32 {
    return ir.eventIndex(codec_kit.intField(event, "output_index"));
}

/// 把“存在即转发”的未建模键写进 `extra`（值深拷贝，与旧 `decode_extra` 一致）。
fn putPresentExtra(
    allocator: Allocator,
    extra: *ObjectMap,
    key: []const u8,
    value: ?Value,
) Allocator.Error!void {
    const present = value orelse return;
    try ir.putDupeEntry(allocator, extra, key, present);
}

/// 序列化工具参数：JSON 字符串；序列化失败不得让整个响应编码失败。
fn argumentsText(allocator: Allocator, input: Value) Allocator.Error![]const u8 {
    if (std.json.Stringify.valueAlloc(allocator, input, .{})) |text| {
        return text;
    } else |_| {
        return allocator.dupe(u8, "{}");
    }
}

/// `OpenAI` Responses API 格式的编解码器。
pub const Codec = struct {
    pub fn format(_: *Codec) adapter.Protocol {
        return .openai_responses;
    }

    /// Responses 请求体 → IR。
    pub fn decodeRequest(_: *Codec, allocator: Allocator, body: []const u8) anyerror!ir.LlmRequest {
        const root = try codec_kit.decodeBody(allocator, body);
        if (root != .object) return error.DecodeFailed;

        // 每个 wire 字段都是宽松读取，对象形状的身体永不因转换失败。
        return requestFromValue(allocator, root);
    }

    /// IR → Responses 请求体。
    pub fn encodeRequest(_: *Codec, allocator: Allocator, request: *const ir.LlmRequest) anyerror![]const u8 {
        var out = codec_kit.JsonObjectBuilder.init(allocator);
        try out.text("model", request.model);
        // 系统块回到唯一的 `instructions` 槽位；Responses 的 input 里没有 system 角色。
        if (request.system.len != 0) {
            var joined = std.ArrayListUnmanaged(u8).empty;
            for (request.system, 0..) |block, index| {
                if (index != 0) try joined.append(allocator, '\n');
                try joined.appendSlice(allocator, block.text);
            }
            try out.text("instructions", try joined.toOwnedSlice(allocator));
        }
        // 永远存在，即使为空：`input` 为 null 会让上游 400。
        var input = codec_kit.JsonArrayBuilder.init(allocator);
        for (request.messages) |*message| {
            // 一条 IR 消息可能展开成多个 wire 条目（每个 tool_result 一条
            // `function_call_output`）。
            for (try responses_items.inputItemsToValue(allocator, message)) |item| {
                try input.append(item);
            }
        }
        try out.arr("input", input);

        if (request.tools.len != 0) {
            var tools = codec_kit.JsonArrayBuilder.init(allocator);
            for (request.tools) |tool| {
                // 扁平 Responses `tools[]` 条目（绝不是 Chat 的包装形状）。
                var item = codec_kit.JsonObjectBuilder.init(allocator);
                try item.text("type", "function");
                try item.text("name", tool.name);
                try item.put("parameters", tool.input_schema);
                if (tool.description) |description| try item.text("description", description);
                try tools.map(item);
            }
            try out.arr("tools", tools);
        }

        if (request.sampling) |sampling| {
            try out.optReal("temperature", sampling.temperature);
            try out.optReal("top_p", sampling.top_p);
            // IR 的 `max_tokens` 上限走 Responses 的名字。
            try out.optUnsigned("max_output_tokens", sampling.max_tokens);
        }

        try out.boolean("stream", request.stream);

        // 未建模的额外字段只补缺失键：建模字段总是胜出。
        try codec_kit.applyExtraFields(allocator, &out.inner, request);

        return codec_kit.encodeObject(allocator, out.inner);
    }

    /// Responses 非流式响应体 → IR。
    pub fn decodeResponse(_: *Codec, allocator: Allocator, body: []const u8) anyerror!ir.LlmResponse {
        const root = try codec_kit.decodeBody(allocator, body);
        // 上游是敌意输入，不是受校验的发送方：缺失或类型错误的字段解码成空 IR，
        // 而不是失败（旧 `.get(..).and_then(..)` 链的 `unwrap_or_default` 契约）。
        return responseFromValue(allocator, root);
    }

    /// IR → Responses 非流式响应体。
    pub fn encodeResponse(_: *Codec, allocator: Allocator, response: *const ir.LlmResponse) anyerror![]const u8 {
        var out = codec_kit.JsonObjectBuilder.init(allocator);
        try out.text("id", response.id);
        try out.text("object", "response");
        // 截断是旧形状唯一区分的状态。
        const status: []const u8 = switch (response.stop_reason) {
            .length => "incomplete",
            else => "completed",
        };
        try out.text("status", status);
        try out.text("model", response.model);

        var output = codec_kit.JsonArrayBuilder.init(allocator);
        // 文本块合并成一条 assistant message 条目（旧形状）。
        var text = std.ArrayListUnmanaged(u8).empty;
        for (response.outputs) |block| {
            switch (block) {
                .text => |chunk| try text.appendSlice(allocator, chunk),
                else => {},
            }
        }
        if (text.items.len != 0) {
            var part = codec_kit.JsonObjectBuilder.init(allocator);
            try part.text("type", "output_text");
            try part.text("text", text.items);
            try part.arr("annotations", codec_kit.JsonArrayBuilder.init(allocator));
            var content = codec_kit.JsonArrayBuilder.init(allocator);
            try content.map(part);

            var item = codec_kit.JsonObjectBuilder.init(allocator);
            try item.text("type", "message");
            try item.text("id", try std.fmt.allocPrint(allocator, "msg_{s}", .{response.id}));
            try item.text("role", "assistant");
            try item.text("status", "completed");
            try item.arr("content", content);
            try output.map(item);
        }
        for (response.outputs) |block| {
            switch (block) {
                .tool_use => |tool| {
                    var item = codec_kit.JsonObjectBuilder.init(allocator);
                    try item.text("type", "function_call");
                    try item.text("id", try std.fmt.allocPrint(allocator, "fc_{s}", .{tool.id}));
                    try item.text("call_id", tool.id);
                    try item.text("name", tool.name);
                    // 参数以 JSON 字符串传输；序列化失败不能让整个响应编码失败。
                    try item.text("arguments", try argumentsText(allocator, tool.input));
                    try item.text("status", "completed");
                    try output.map(item);
                },
                else => {},
            }
        }
        try out.arr("output", output);
        try out.put("usage", try responses_items.usageToValue(allocator, &response.usage));

        return codec_kit.encodeValue(allocator, out.value());
    }

    /// 一个完整 SSE 帧的 data 载荷 → IR 事件（无状态，逐事件 1:1）。
    pub fn decodeEvent(_: *Codec, allocator: Allocator, data: []const u8) anyerror![]const ir.StreamEvent {
        const trimmed = std.mem.trim(u8, data, " \t\r\n");
        // `[DONE]` 与空行是 SSE 控制帧，不是内容。
        if (codec_kit.isControlFrame(trimmed)) return &.{};
        // 不是合法 JSON 的帧是控制噪声：跳过，绝不让整条流失败。
        const parsed = std.json.parseFromSliceLeaky(Value, allocator, trimmed, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return &.{},
        };
        return eventIntoEvents(allocator, parsed);
    }

    pub fn streamEncoder(_: *Codec, allocator: Allocator) anyerror!format_codec.StreamEncoder {
        const encoder = try allocator.create(responses_stream.ResponsesStreamEncoder);
        try responses_stream.ResponsesStreamEncoder.init(encoder, allocator);
        return format_codec.StreamEncoder.from(responses_stream.ResponsesStreamEncoder, encoder);
    }
};

var instance: Codec = .{};

pub fn codec() format_codec.FormatCodec {
    return format_codec.FormatCodec.from(Codec, &instance);
}

// ============================================================================
// 请求解码（宽松 DTO 的 Zig 等价物）
// ============================================================================

/// `input` 槽位：裸字符串或条目数组；其他形状（null、对象、数字）视为没有输入 ——
/// 两个 untagged 分支都失败，外层宽松读取降级为 `None`。
fn requestFromValue(allocator: Allocator, root: Value) Allocator.Error!ir.LlmRequest {
    var messages = std.ArrayListUnmanaged(ir.Message).empty;
    errdefer messages.deinit(allocator);
    if (codec_kit.field(root, "input")) |raw_input| {
        switch (raw_input) {
            // 形状一：裸字符串 = 单条 user 消息（空串也算）。
            .string => |text| {
                const content = try allocator.alloc(ir.ContentBlock, 1);
                content[0] = .{ .text = text };
                try messages.append(allocator, .{ .role = .user, .content = content });
            },
            // 形状二/三：消息数组与/或条目数组。
            .array => |list| {
                for (list.items) |element| {
                    try messages.append(
                        allocator,
                        try responses_items.InputItem.fromValue(element).toMessage(allocator),
                    );
                }
            },
            else => {},
        }
    }

    // `tools[]` 条目：没有可用字符串 `name` 的条目整条跳过（旧 filter_map 契约）。
    var tools = std.ArrayListUnmanaged(ir.ToolDef).empty;
    errdefer tools.deinit(allocator);
    if (codec_kit.field(root, "tools")) |raw_tools| {
        for (codec_kit.items(raw_tools)) |element| {
            const name = codec_kit.textField(element, "name") orelse continue;
            // 缺失意味着 `{}`；显式 null 保持 null（旧 `get().cloned()` 的区分）。
            const parameters = codec_kit.field(element, "parameters") orelse Value{ .object = ObjectMap.empty };
            try tools.append(allocator, .{
                .name = name,
                .description = codec_kit.textField(element, "description"),
                .input_schema = parameters,
                .extra = ObjectMap.empty,
            });
        }
    }

    // 采样侧把该键读成数字；`extra` 携带原始值回去，一个声明字段服务两个消费者。
    const max_output_tokens_raw = codec_kit.field(root, "max_output_tokens");
    const max_output_tokens = if (max_output_tokens_raw) |value| asUnsigned(value) else null;

    // 恰好三个允许清单键，存在才写（旧 `decode_extra`）。
    var extra = ObjectMap.empty;
    try putPresentExtra(allocator, &extra, "previous_response_id", codec_kit.field(root, "previous_response_id"));
    try putPresentExtra(allocator, &extra, "store", codec_kit.field(root, "store"));
    try putPresentExtra(allocator, &extra, "max_output_tokens", max_output_tokens_raw);

    return .{
        .model = codec_kit.textField(root, "model") orelse "",
        .messages = try messages.toOwnedSlice(allocator),
        .system = try codec_kit.decodeTextBlocks(allocator, codec_kit.field(root, "instructions")),
        .tools = try tools.toOwnedSlice(allocator),
        // 旧编解码器从不建模 tool_choice：它也不在允许清单里，因此保持 null。
        .tool_choice = null,
        .sampling = try codec_kit.samplingParams(
            codec_kit.floatField(root, "temperature"),
            codec_kit.floatField(root, "top_p"),
            max_output_tokens,
            ObjectMap.empty,
        ),
        .stream = codec_kit.boolField(root, "stream") orelse false,
        .extra = extra,
    };
}

// ============================================================================
// 响应解码 / 编码
// ============================================================================

fn responseFromValue(allocator: Allocator, root: Value) Allocator.Error!ir.LlmResponse {
    var items = std.ArrayListUnmanaged(responses_items.OutputItem).empty;
    defer items.deinit(allocator);
    if (codec_kit.field(root, "output")) |raw_output| {
        for (codec_kit.items(raw_output)) |element| {
            try items.append(allocator, responses_items.OutputItem.fromValue(element));
        }
    }

    // 旧链的优先级：function_call 压过截断，截断压过普通停止。
    var has_tool_call = false;
    for (items.items) |item| {
        if (item.isFunctionCall()) has_tool_call = true;
    }
    const truncated = if (codec_kit.textField(root, "status")) |status| eq(status, "incomplete") else false;

    var outputs = std.ArrayListUnmanaged(ir.ContentBlock).empty;
    errdefer outputs.deinit(allocator);
    for (items.items) |item| {
        try outputs.appendSlice(allocator, try item.toContentBlocks(allocator));
    }

    const stop_reason: ir.StopReason = if (has_tool_call)
        .tool_use
    else if (truncated)
        .length
    else
        .stop;

    return .{
        .id = codec_kit.textField(root, "id") orelse "",
        .model = codec_kit.textField(root, "model") orelse "",
        .outputs = try outputs.toOwnedSlice(allocator),
        .usage = responses_items.UsageIn.fromValue(codec_kit.field(root, "usage") orelse .null).toUsage(),
        .stop_reason = stop_reason,
    };
}

// ============================================================================
// 流式事件解码（无状态，1:1）
// ============================================================================

/// 整个 SSE 事件 JSON → IR 事件。
///
/// `type` 标签选中 DTO；没有字符串标签的帧是控制噪声；未建模的事件类型整体丢弃
/// （与 Claude 解码器不同，Responses 不会保留成 `raw` —— 这是本编解码器的长期契约，
/// 测试钉住了这些生命周期丢弃）。
fn eventIntoEvents(allocator: Allocator, event: Value) Allocator.Error![]const ir.StreamEvent {
    const kind = codec_kit.textField(event, "type") orelse return &.{};
    if (eq(kind, "response.created")) {
        // `response.created`：id/model 取自响应快照。
        const response = codec_kit.field(event, "response") orelse .null;
        return singleEvent(allocator, .{ .message_start = .{
            .id = codec_kit.textField(response, "id") orelse "",
            .model = codec_kit.textField(response, "model") orelse "",
        } });
    }
    if (eq(kind, "response.output_text.delta")) {
        return singleEvent(allocator, .{ .text_delta = .{
            .index = outputIndex(event),
            .text = codec_kit.textField(event, "delta") orelse "",
        } });
    }
    if (eq(kind, "response.reasoning_summary_text.delta") or eq(kind, "response.reasoning_text.delta")) {
        // 两种 reasoning delta 共用同一映射。
        return singleEvent(allocator, .{ .thinking_delta = .{
            .index = outputIndex(event),
            .text = codec_kit.textField(event, "delta") orelse "",
        } });
    }
    if (eq(kind, "response.output_item.added")) {
        // 只有 `function_call` 携带 IR 需要的身份。
        const item = codec_kit.field(event, "item") orelse .null;
        if (!eq(codec_kit.textField(item, "type") orelse "", "function_call")) return &.{};
        // function_call 条目的起点携带 call_id 与 name —— 它们只在这里出现；丢掉就
        // 只剩没有归属的参数（与 Claude 的 content_block_start 同形状）。
        return singleEvent(allocator, .{ .tool_call_start = .{
            .index = outputIndex(event),
            .id = responses_items.resolveCallId(
                codec_kit.field(item, "call_id"),
                codec_kit.textField(item, "id"),
            ),
            .name = codec_kit.textField(item, "name") orelse "",
        } });
    }
    if (eq(kind, "response.function_call_arguments.delta")) {
        return singleEvent(allocator, .{ .tool_call_delta = .{
            .index = outputIndex(event),
            .arguments_delta = codec_kit.textField(event, "delta") orelse "",
        } });
    }
    if (eq(kind, "response.completed")) return completedEvents(allocator, event, false);
    if (eq(kind, "response.incomplete")) return completedEvents(allocator, event, true);
    if (eq(kind, "response.failed")) {
        const response = codec_kit.field(event, "response") orelse .null;
        const error_body = codec_kit.field(response, "error") orelse .null;
        return singleEvent(allocator, .{ .error_event = .{
            .message = codec_kit.textField(error_body, "message") orelse "responses stream failed",
        } });
    }
    // 其余生命周期事件（item.done / content_part.* / 各种 done）在 IR 里没有对应物 ——
    // IR 用索引与 StreamEvent 类型表达边界。
    return &.{};
}

/// `response.completed` / `response.incomplete`：usage + 停止原因。
///
/// 截断标记来自事件类型本身，不来自快照。
fn completedEvents(allocator: Allocator, event: Value, truncated: bool) Allocator.Error![]const ir.StreamEvent {
    const response = codec_kit.field(event, "response") orelse .null;
    var out = std.ArrayListUnmanaged(ir.StreamEvent).empty;
    errdefer out.deinit(allocator);

    const usage = responses_items.UsageIn.fromValue(codec_kit.field(response, "usage") orelse .null).toUsage();
    // 全零 usage 不携带任何计费事实：发出去会让下游合并把真实 usage 覆盖成 0
    // （旧契约）。
    if (usage.prompt_tokens > 0 or usage.completion_tokens > 0) {
        try out.append(allocator, .{ .message_delta = .{ .usage = usage } });
    }

    var has_tool_call = false;
    if (codec_kit.field(response, "output")) |raw_output| {
        for (codec_kit.items(raw_output)) |item| {
            if (eq(codec_kit.textField(item, "type") orelse "", "function_call")) has_tool_call = true;
        }
    }
    const reason: ir.StopReason = if (truncated)
        .length
    else if (has_tool_call)
        .tool_use
    else
        .stop;
    try out.append(allocator, .{ .message_stop = .{ .reason = reason } });
    return out.toOwnedSlice(allocator);
}

const __colocated_test_namespace = @This();

// ---- 合并自 protocol_bridge/tests/responses.zig ----
const test_protocol_bridge_tests_responses = struct {
    // `OpenAI` Responses 编解码器的行为测试。
    //
    // 三件事最关键：三种输入形状（Responses 的 `input` 可以是字符串、消息数组或条目
    // 数组）、扁平工具形状（不像 Chat 的 `function` 子对象）、以及流式事件的**生命周期
    // 顺序** —— Responses 客户端解析器严格依赖
    // `response.created` → `output_item.added` → delta → `response.completed`；顺序错误或
    // 缺边界帧会立即失败。

    const std_ct = @import("std");

    const adapter_ct = @import("adapter.zig");

    const claude_ct = @import("claude.zig");

    const ir_ct = @import("ir.zig");

    const responses = __colocated_test_namespace;

    /// 一帧的（事件类型，载荷），便于按顺序断言。
    const Frame = struct {
        kind: []const u8,
        payload: Value,
    };

    fn parseJson(allocator: Allocator, text: []const u8) Value {
        return std_ct.json.parseFromSliceLeaky(Value, allocator, text, .{}) catch unreachable;
    }

    /// 把编码器输出拆成（事件类型，载荷）序列。
    fn frames(allocator: Allocator, raw: []const []const u8) Allocator.Error![]Frame {
        var out = std_ct.ArrayListUnmanaged(Frame).empty;
        for (raw) |frame| {
            var kind: ?[]const u8 = null;
            var payload: ?Value = null;
            var lines = std_ct.mem.splitScalar(u8, frame, '\n');
            while (lines.next()) |line| {
                if (std_ct.mem.startsWith(u8, line, "event: ")) kind = line["event: ".len..];
                if (std_ct.mem.startsWith(u8, line, "data: ")) {
                    payload = parseJson(allocator, line["data: ".len..]);
                }
            }
            if (kind != null and payload != null) {
                try out.append(allocator, .{ .kind = kind.?, .payload = payload.? });
            }
        }
        return out.toOwnedSlice(allocator);
    }

    fn eventKinds(allocator: Allocator, raw: []const []const u8) Allocator.Error![]const []const u8 {
        const pairs = try frames(allocator, raw);
        const kinds = try allocator.alloc([]const u8, pairs.len);
        for (pairs, 0..) |pair, index| kinds[index] = pair.kind;
        return kinds;
    }

    /// 某事件类型的首次出现位置。
    fn firstIndex(kinds: []const []const u8, kind: []const u8) ?usize {
        for (kinds, 0..) |candidate, index| {
            if (std_ct.mem.eql(u8, candidate, kind)) return index;
        }
        return null;
    }

    fn countOf(kinds: []const []const u8, kind: []const u8) usize {
        var total: usize = 0;
        for (kinds) |candidate| {
            if (std_ct.mem.eql(u8, candidate, kind)) total += 1;
        }
        return total;
    }

    fn hasKind(kinds: []const []const u8, kind: []const u8) bool {
        return firstIndex(kinds, kind) != null;
    }

    fn field(value: Value, key: []const u8) Value {
        return ir_ct.valueField(value, key) orelse .null;
    }

    fn stringField(value: Value, key: []const u8) []const u8 {
        return ir_ct.valueString(value, key) orelse "";
    }

    fn intField(value: Value, key: []const u8) i64 {
        return ir_ct.valueInt(value, key) orelse 0;
    }

    fn arrayField(value: Value, key: []const u8) []const Value {
        const list = ir_ct.valueArray(value, key) orelse return &.{};
        return list.items;
    }

    // ---------- 三种输入形状 ----------

    // 形状一：裸字符串输入解码成单条 user 消息。
    test "responses 裸字符串输入解码为单条 user 消息" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = responses.codec();

        const decoded = try codec_ct.decodeRequest(allocator,
            \\{"model":"gpt-5","input":"hello there"}
        );
        try std_ct.testing.expectEqual(@as(usize, 1), decoded.messages.len);
        try std_ct.testing.expectEqual(ir_ct.Role.user, decoded.messages[0].role);
        try std_ct.testing.expect(decoded.messages[0].content.len != 0);
        const block = decoded.messages[0].content[0];
        try std_ct.testing.expect(block == .text);
        try std_ct.testing.expectEqualStrings("hello there", block.text);
    }

    // 形状二：消息数组（role + 由 input_text part 组成的 content 数组）。
    test "responses 消息数组解析 content 部分" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = responses.codec();

        const decoded = try codec_ct.decodeRequest(allocator,
            \\{"model":"gpt-5","instructions":"be terse","input":[
            \\{"role":"user","content":[{"type":"input_text","text":"ping"}]},
            \\{"role":"assistant","content":[{"type":"output_text","text":"pong"}]}]}
        );
        try std_ct.testing.expectEqual(@as(usize, 1), decoded.system.len);
        try std_ct.testing.expectEqualStrings("be terse", decoded.system[0].text);
        try std_ct.testing.expectEqual(@as(usize, 2), decoded.messages.len);
        try std_ct.testing.expectEqual(ir_ct.Role.user, decoded.messages[0].role);
        try std_ct.testing.expectEqual(ir_ct.Role.assistant, decoded.messages[1].role);
        const block = decoded.messages[1].content[0];
        try std_ct.testing.expect(block == .text);
        try std_ct.testing.expectEqualStrings("pong", block.text);
    }

    // 形状三：条目数组（function_call / function_call_output）。
    // 两者必须映射到 ToolUse / ToolResult 并保留 call_id 关联 —— 没有它，多轮工具调用
    // 无法把结果匹配回产生它的那次调用。
    test "responses 条目数组映射 function_call 与 function_call_output" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = responses.codec();

        const decoded = try codec_ct.decodeRequest(allocator,
            \\{"model":"gpt-5","input":[
            \\{"role":"user","content":"search for ferrite"},
            \\{"type":"function_call","call_id":"call_1","name":"search","arguments":"{\"q\":\"ferrite\"}"},
            \\{"type":"function_call_output","call_id":"call_1","output":"3 hits"}]}
        );
        try std_ct.testing.expectEqual(@as(usize, 3), decoded.messages.len);

        var saw_tool_use = false;
        for (decoded.messages[1].content) |block| {
            switch (block) {
                .tool_use => |tool| {
                    try std_ct.testing.expectEqualStrings("call_1", tool.id);
                    try std_ct.testing.expectEqualStrings("search", tool.name);
                    // arguments 字符串必须被解析成 JSON。
                    try std_ct.testing.expectEqualStrings("ferrite", ir_ct.valueString(tool.input, "q").?);
                    saw_tool_use = true;
                },
                else => {},
            }
        }
        try std_ct.testing.expect(saw_tool_use);

        try std_ct.testing.expectEqual(ir_ct.Role.tool, decoded.messages[2].role);
        var saw_result = false;
        for (decoded.messages[2].content) |block| {
            switch (block) {
                .tool_result => |result| {
                    if (std_ct.mem.eql(u8, result.tool_use_id, "call_1") and
                        std_ct.mem.eql(u8, result.content, "3 hits")) saw_result = true;
                },
                else => {},
            }
        }
        try std_ct.testing.expect(saw_result);
    }

    // Responses 工具是扁平的（name/parameters 在顶层），不像 Chat 包在 function 里。
    // 按 Chat 形状解析会静默得到零个工具。
    test "responses 解析扁平工具结构" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = responses.codec();

        const decoded = try codec_ct.decodeRequest(allocator,
            \\{"model":"gpt-5","input":"hi","tools":[{
            \\"type":"function","name":"search","description":"find things",
            \\"parameters":{"type":"object","properties":{"q":{"type":"string"}}}}]}
        );
        try std_ct.testing.expectEqual(@as(usize, 1), decoded.tools.len);
        try std_ct.testing.expectEqualStrings("search", decoded.tools[0].name);
        try std_ct.testing.expectEqualStrings("find things", decoded.tools[0].description.?);
        // parameters 必须进入 input_schema。
        try std_ct.testing.expectEqualStrings(
            "string",
            ir_ct.valueString(field(field(decoded.tools[0].input_schema, "properties"), "q"), "type").?,
        );

        // 编码输出也必须用扁平形状。
        const back = try codec_ct.encodeRequest(allocator, &decoded);
        const out = parseJson(allocator, back);
        const tools = arrayField(out, "tools");
        try std_ct.testing.expectEqual(@as(usize, 1), tools.len);
        try std_ct.testing.expectEqualStrings("search", stringField(tools[0], "name"));
        try std_ct.testing.expect(ir_ct.valueField(tools[0], "function") == null);
    }

    // instructions 要写回 instructions，而不是重新插成一条 system 消息。
    test "responses 请求编码使用 instructions 与 input" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = responses.codec();

        const decoded = try codec_ct.decodeRequest(allocator,
            \\{"model":"gpt-5","instructions":"be brief","input":"hello","max_output_tokens":128}
        );
        const out = parseJson(allocator, try codec_ct.encodeRequest(allocator, &decoded));

        try std_ct.testing.expectEqualStrings("be brief", stringField(out, "instructions"));
        try std_ct.testing.expect(ir_ct.valueField(out, "messages") == null);
        try std_ct.testing.expectEqualStrings("user", stringField(arrayField(out, "input")[0], "role"));
        try std_ct.testing.expectEqual(@as(i64, 128), intField(out, "max_output_tokens"));
    }

    // Claude 的多个 `tool_result` 块必须各自展开成一个 `function_call_output` 条目：
    // 只发第一个会让并行工具调用的其余结果凭空消失；同一 user 消息里的正文也必须
    // 保留成一条 message 条目。
    test "claude 多个 tool_result 各展开为一个 function_call_output" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = responses.codec();

        const body =
            \\{"model":"claude-x","max_tokens":64,"messages":[
            \\{"role":"user","content":[
            \\  {"type":"tool_result","tool_use_id":"tu_1","content":"first"},
            \\  {"type":"tool_result","tool_use_id":"tu_2","content":"second"},
            \\  {"type":"text","text":"and carry on"}]}]}
        ;

        const decoded = try claude_ct.codec().decodeRequest(allocator, body);
        const out = parseJson(allocator, try codec_ct.encodeRequest(allocator, &decoded));
        const input = arrayField(out, "input");

        // 两条工具结果 + 一条正文消息。
        try std_ct.testing.expectEqual(@as(usize, 3), input.len);
        try std_ct.testing.expectEqualStrings("function_call_output", stringField(input[0], "type"));
        try std_ct.testing.expectEqualStrings("tu_1", stringField(input[0], "call_id"));
        try std_ct.testing.expectEqualStrings("first", stringField(input[0], "output"));
        try std_ct.testing.expectEqualStrings("function_call_output", stringField(input[1], "type"));
        try std_ct.testing.expectEqualStrings("tu_2", stringField(input[1], "call_id"));
        try std_ct.testing.expectEqualStrings("second", stringField(input[1], "output"));
        try std_ct.testing.expectEqualStrings("message", stringField(input[2], "type"));
        try std_ct.testing.expectEqualStrings("user", stringField(input[2], "role"));
        const text_parts = arrayField(input[2], "content");
        try std_ct.testing.expectEqual(@as(usize, 1), text_parts.len);
        try std_ct.testing.expectEqualStrings("and carry on", stringField(text_parts[0], "text"));

        // 纯工具结果消息只产出工具条目，不再补一条空文本 message。
        const pure = try claude_ct.codec().decodeRequest(allocator,
            \\{"model":"claude-x","max_tokens":64,"messages":[
            \\{"role":"user","content":[
            \\  {"type":"tool_result","tool_use_id":"tu_1","content":"only"}]}]}
        );
        const pure_out = parseJson(allocator, try codec_ct.encodeRequest(allocator, &pure));
        const pure_input = arrayField(pure_out, "input");
        try std_ct.testing.expectEqual(@as(usize, 1), pure_input.len);
        try std_ct.testing.expectEqualStrings("function_call_output", stringField(pure_input[0], "type"));
        try std_ct.testing.expectEqualStrings("only", stringField(pure_input[0], "output"));
    }

    // ---------- 非流式响应 ----------

    // output 里 function_call 的 arguments 是 JSON 字符串，必须解析成对象。不解析的话，
    // 下游编解码器拿到一坨字符串，转成其他格式会产出转义文本。
    test "responses 响应解码解析 function_call 的 arguments" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = responses.codec();

        const resp = try codec_ct.decodeResponse(allocator,
            \\{"id":"resp_1","object":"response","status":"completed","model":"gpt-5","output":[
            \\{"type":"message","content":[{"type":"output_text","text":"calling"}]},
            \\{"type":"function_call","call_id":"call_7","name":"search","arguments":"{\"q\":\"x\"}"}],
            \\"usage":{"input_tokens":10,"output_tokens":3,
            \\"input_tokens_details":{"cached_tokens":2}}}
        );
        try std_ct.testing.expectEqualStrings("resp_1", resp.id);
        try std_ct.testing.expectEqual(ir_ct.StopReason.tool_use, resp.stop_reason);
        try std_ct.testing.expectEqual(@as(u64, 10), resp.usage.prompt_tokens);
        try std_ct.testing.expectEqual(@as(u64, 3), resp.usage.completion_tokens);
        try std_ct.testing.expectEqual(@as(?u64, 2), resp.usage.cached_tokens);

        var saw_text = false;
        var saw_tool = false;
        for (resp.outputs) |block| {
            switch (block) {
                .text => |text| {
                    if (std_ct.mem.eql(u8, text, "calling")) saw_text = true;
                },
                .tool_use => |tool| {
                    try std_ct.testing.expectEqualStrings("call_7", tool.id);
                    try std_ct.testing.expectEqualStrings("search", tool.name);
                    try std_ct.testing.expectEqualStrings("x", ir_ct.valueString(tool.input, "q").?);
                    saw_tool = true;
                },
                else => {},
            }
        }
        try std_ct.testing.expect(saw_text);
        try std_ct.testing.expect(saw_tool);
    }

    // status=incomplete 表达截断，必须映射到 Length 而不是 Stop。
    test "responses 将 incomplete 状态映射为 .length" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = responses.codec();

        const resp = try codec_ct.decodeResponse(allocator,
            \\{"id":"resp_2","status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},
            \\"output":[{"type":"message","content":[{"type":"output_text","text":"partial"}]}],
            \\"usage":{"input_tokens":1,"output_tokens":2}}
        );
        // incomplete 必须是 Length，否则上游会当成正常完成。
        try std_ct.testing.expectEqual(ir_ct.StopReason.length, resp.stop_reason);
    }

    // ---------- 流式解码 ----------

    // output_item.added(function_call) 携带 call_id/name —— 它们只在这里出现。
    test "responses 事件解码读取 function_call 起始帧" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = responses.codec();

        const frame =
            \\{"type":"response.output_item.added","output_index":1,
            \\"item":{"type":"function_call","id":"fc_1","call_id":"call_1",
            \\"name":"search","arguments":"","status":"in_progress"}}
        ;
        const events = try codec_ct.decodeEvent(allocator, frame);
        var found = false;
        for (events) |event| {
            switch (event) {
                .tool_call_start => |start| {
                    // index 应取 output_index。
                    try std_ct.testing.expectEqual(@as(u32, 1), start.index);
                    try std_ct.testing.expectEqualStrings("call_1", start.id);
                    try std_ct.testing.expectEqualStrings("search", start.name);
                    found = true;
                },
                else => {},
            }
        }
        try std_ct.testing.expect(found);
    }

    // 生命周期控制帧不产生 IR 事件，但也不能报错。
    test "responses 事件解码忽略生命周期噪声帧" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = responses.codec();

        const noise = [_][]const u8{
            "{\"type\":\"response.content_part.added\"}",
            "{\"type\":\"response.output_item.done\"}",
            "{\"type\":\"response.output_text.done\"}",
            "not json",
            "",
        };
        for (noise) |frame| {
            const events = try codec_ct.decodeEvent(allocator, frame);
            try std_ct.testing.expectEqual(@as(usize, 0), events.len);
        }
    }

    // response.failed 是终态错误，必须变成 Error 而不是被静默忽略。
    test "responses 事件解码报告失败" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = responses.codec();

        const frame =
            \\{"type":"response.failed","response":{"id":"resp_x","status":"failed",
            \\"error":{"code":"server_error","message":"boom"}}}
        ;
        const events = try codec_ct.decodeEvent(allocator, frame);
        var found = false;
        for (events) |event| {
            switch (event) {
                .error_event => |err| {
                    if (std_ct.mem.eql(u8, err.message, "boom")) found = true;
                },
                else => {},
            }
        }
        try std_ct.testing.expect(found);
    }

    // ---------- 流式编码：事件生命周期 ----------

    // **硬反例**：`response.created` 必须在第一个内容帧之前，且
    // `response.output_item.added` 必须在文本 delta 之前。缺任何一个，Responses 客户端
    // 解析器会立即失败。
    test "responses 编码器在文本前发送生命周期前导帧" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = responses.codec();

        var encoder = try codec_ct.streamEncoder(allocator);
        defer encoder.deinit();

        const delta_event: ir_ct.StreamEvent = .{ .text_delta = .{ .index = 0, .text = "hi" } };
        const out = try encoder.encodeEvent(allocator, &delta_event);

        const kinds = try eventKinds(allocator, out);
        const created = firstIndex(kinds, "response.created");
        const item_added = firstIndex(kinds, "response.output_item.added");
        const delta = firstIndex(kinds, "response.output_text.delta");

        try std_ct.testing.expect(created != null);
        try std_ct.testing.expect(item_added != null);
        try std_ct.testing.expect(delta != null);
        try std_ct.testing.expect(created.? < item_added.?);
        try std_ct.testing.expect(item_added.? < delta.?);

        // created 只发一次。
        var all = std_ct.ArrayListUnmanaged([]const u8).empty;
        try all.appendSlice(allocator, out);
        const again_event: ir_ct.StreamEvent = .{ .text_delta = .{ .index = 0, .text = " again" } };
        try all.appendSlice(allocator, try encoder.encodeEvent(allocator, &again_event));
        const all_kinds = try eventKinds(allocator, all.items);
        try std_ct.testing.expectEqual(@as(usize, 1), countOf(all_kinds, "response.created"));
    }

    // 工具调用必须产出 added(function_call) → arguments.delta，最后以 completed 收尾。
    test "responses 编码器发送工具调用生命周期帧" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = responses.codec();

        var encoder = try codec_ct.streamEncoder(allocator);
        defer encoder.deinit();

        var out = std_ct.ArrayListUnmanaged([]const u8).empty;
        const start_event: ir_ct.StreamEvent = .{ .tool_call_start = .{ .index = 1, .id = "call_1", .name = "search" } };
        try out.appendSlice(allocator, try encoder.encodeEvent(allocator, &start_event));
        const delta_one: ir_ct.StreamEvent = .{ .tool_call_delta = .{ .index = 1, .arguments_delta = "{\"q\":" } };
        try out.appendSlice(allocator, try encoder.encodeEvent(allocator, &delta_one));
        const delta_two: ir_ct.StreamEvent = .{ .tool_call_delta = .{ .index = 1, .arguments_delta = "\"y\"}" } };
        try out.appendSlice(allocator, try encoder.encodeEvent(allocator, &delta_two));
        const stop_event: ir_ct.StreamEvent = .{ .message_stop = .{ .reason = .tool_use } };
        try out.appendSlice(allocator, try encoder.encodeEvent(allocator, &stop_event));

        const pairs = try frames(allocator, out.items);

        var added: ?Value = null;
        for (pairs) |pair| {
            if (std_ct.mem.eql(u8, pair.kind, "response.output_item.added")) added = pair.payload;
        }
        try std_ct.testing.expect(added != null);
        try std_ct.testing.expectEqualStrings("function_call", stringField(field(added.?, "item"), "type"));
        try std_ct.testing.expectEqualStrings("call_1", stringField(field(added.?, "item"), "call_id"));
        try std_ct.testing.expectEqualStrings("search", stringField(field(added.?, "item"), "name"));

        var deltas = std_ct.ArrayListUnmanaged([]const u8).empty;
        for (pairs) |pair| {
            if (std_ct.mem.eql(u8, pair.kind, "response.function_call_arguments.delta")) {
                try deltas.append(allocator, stringField(pair.payload, "delta"));
            }
        }
        try std_ct.testing.expectEqual(@as(usize, 2), deltas.items.len);
        try std_ct.testing.expectEqualStrings("{\"q\":\"y\"}", try std_ct.mem.concat(allocator, u8, deltas.items));

        // 收尾：一个 arguments done 帧加 completed，completed 的 output 携带完整参数。
        const kinds = try eventKinds(allocator, out.items);
        try std_ct.testing.expect(hasKind(kinds, "response.function_call_arguments.done"));

        var completed: ?Value = null;
        for (pairs) |pair| {
            if (std_ct.mem.eql(u8, pair.kind, "response.completed")) completed = pair.payload;
        }
        try std_ct.testing.expect(completed != null);
        const items = arrayField(field(completed.?, "response"), "output");
        var saw_call = false;
        for (items) |item| {
            if (std_ct.mem.eql(u8, stringField(item, "type"), "function_call") and
                std_ct.mem.eql(u8, stringField(item, "arguments"), "{\"q\":\"y\"}") and
                std_ct.mem.eql(u8, stringField(item, "call_id"), "call_1"))
            {
                saw_call = true;
            }
        }
        try std_ct.testing.expect(saw_call);
    }

    // 截断（Length）必须以 response.incomplete 结束，而不是声称 completed。
    // 否则客户端会以为自己收到了完整答案。
    test "responses 编码器以 response.incomplete 结束截断" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = responses.codec();

        var encoder = try codec_ct.streamEncoder(allocator);
        defer encoder.deinit();

        const delta_event: ir_ct.StreamEvent = .{ .text_delta = .{ .index = 0, .text = "partial" } };
        _ = try encoder.encodeEvent(allocator, &delta_event);
        const stop_event: ir_ct.StreamEvent = .{ .message_stop = .{ .reason = .length } };
        const out = try encoder.encodeEvent(allocator, &stop_event);

        const kinds = try eventKinds(allocator, out);
        try std_ct.testing.expect(hasKind(kinds, "response.incomplete"));
        try std_ct.testing.expect(!hasKind(kinds, "response.completed"));
    }

    // 流断掉时，finish 必须补齐收尾事件；重复调用幂等。
    test "responses 编码器 finish 补齐收尾且幂等" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = responses.codec();

        var encoder = try codec_ct.streamEncoder(allocator);
        defer encoder.deinit();

        const delta_event: ir_ct.StreamEvent = .{ .text_delta = .{ .index = 0, .text = "x" } };
        _ = try encoder.encodeEvent(allocator, &delta_event);

        const out = try encoder.finish(allocator);
        const kinds = try eventKinds(allocator, out);
        try std_ct.testing.expect(hasKind(kinds, "response.completed"));

        const again = try encoder.finish(allocator);
        try std_ct.testing.expectEqual(@as(usize, 0), again.len);
    }

    // 失败是终态：response.failed 之后不得再追加 response.completed。
    test "responses 编码器将错误事件作为终态" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = responses.codec();

        var encoder = try codec_ct.streamEncoder(allocator);
        defer encoder.deinit();

        const error_event: ir_ct.StreamEvent = .{ .error_event = .{ .message = "boom" } };
        const out = try encoder.encodeEvent(allocator, &error_event);
        try std_ct.testing.expect(hasKind(try eventKinds(allocator, out), "response.failed"));

        const after = try encoder.finish(allocator);
        try std_ct.testing.expect(!hasKind(try eventKinds(allocator, after), "response.completed"));
    }

    // 文本条目与工具条目不得共用 output_index（两者共用一个自增序列）。碰撞会让客户端
    // 把工具条目当成文本条目的一部分，静默拼错输出。
    test "responses 编码器的文本与工具索引不冲突" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = responses.codec();

        var encoder = try codec_ct.streamEncoder(allocator);
        defer encoder.deinit();

        var out = std_ct.ArrayListUnmanaged([]const u8).empty;
        const delta_event: ir_ct.StreamEvent = .{ .text_delta = .{ .index = 0, .text = "hi" } };
        try out.appendSlice(allocator, try encoder.encodeEvent(allocator, &delta_event));
        const start_event: ir_ct.StreamEvent = .{ .tool_call_start = .{ .index = 1, .id = "call_1", .name = "search" } };
        try out.appendSlice(allocator, try encoder.encodeEvent(allocator, &start_event));

        var added_indices = std_ct.ArrayListUnmanaged(i64).empty;
        for (try frames(allocator, out.items)) |pair| {
            if (std_ct.mem.eql(u8, pair.kind, "response.output_item.added")) {
                try added_indices.append(allocator, intField(pair.payload, "output_index"));
            }
        }

        try std_ct.testing.expectEqual(@as(usize, 2), added_indices.items.len);
        try std_ct.testing.expect(added_indices.items[0] != added_indices.items[1]);
    }

    test "responses 编解码器报告 responses 格式" {
        const codec_ct = responses.codec();
        try std_ct.testing.expectEqual(adapter_ct.Protocol.openai_responses, codec_ct.format());
    }

    // 两跳：即使 IR 没有输入，输出也必须是合法数组（绝不是 null，那会让上游 400）。
    test "responses 请求编码始终输出 input 数组" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = responses.codec();

        var decoded = try codec_ct.decodeRequest(allocator, "{\"model\":\"gpt-5\",\"input\":\"hi\"}");
        decoded.messages = &.{};

        const out = parseJson(allocator, try codec_ct.encodeRequest(allocator, &decoded));
        try std_ct.testing.expectEqual(@as(usize, 0), arrayField(out, "input").len);
    }

    test "usage 往返保留 reasoning_tokens" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const codec_ct = responses.codec();

        const resp = try codec_ct.decodeResponse(allocator,
            \\{"id":"resp_u","object":"response","status":"completed","model":"gpt-x","output":[{
            \\"type":"message","content":[{"type":"output_text","text":"hi"}]}],
            \\"usage":{"input_tokens":10,"output_tokens":20,
            \\"output_tokens_details":{"reasoning_tokens":5}}}
        );
        try std_ct.testing.expectEqual(@as(?u64, 5), resp.usage.reasoning_tokens);

        const out = parseJson(allocator, try codec_ct.encodeResponse(allocator, &resp));
        try std_ct.testing.expectEqual(
            @as(i64, 5),
            intField(field(field(out, "usage"), "output_tokens_details"), "reasoning_tokens"),
        );
    }
};
test {
    std.testing.refAllDecls(test_protocol_bridge_tests_responses);
}
