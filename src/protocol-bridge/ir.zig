//! 提供方无关的中间表示（IR）—— 两跳转换的枢纽。
//!
//! 所有格式编解码器只与本模块互转：`decode(某格式 JSON) → IR → encode(另一格式 JSON)`；
//! N 种格式只需 N 个编解码器，而不是 N×M。
//!
//! ## 逃生舱（无损往返）
//!
//! - 未知块类型经 [`ContentBlock.unknown`] 原样保留（自定义 JSON 映射：解析时把未知
//!   `type` 整体放进 `raw`，序列化时原样输出 `raw`，不重新打标签）；
//! - 未知顶层/嵌套字段经 [`LlmRequest.extra`] / [`ToolDef.extra`] /
//!   [`SamplingParams.extra`] 保留（平铺收纳未知键，序列化时原样带回）。
//!
//! 图像（[`ContentBlock.image`]）已建模；音频/文件等其他多模态块仍未建模，一律落入
//! [`ContentBlock.unknown`]。
//!
//! ## 分配与释放
//!
//! 解码得到的所有字符串都由调用方提供的 allocator 持有；
//! 编码只引用这些字符串。生产路径与测试都用 arena 分配器，逐字段释放不必要。

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const Array = std.json.Array;

/// 对话角色（无标签，序列化为 `"user"` / `"assistant"` / `"tool"`）。
pub const Role = enum {
    user,
    assistant,
    tool,

    pub fn text(self: Role) []const u8 {
        return @tagName(self);
    }

    pub fn fromText(text_value: []const u8) Role {
        inline for (@typeInfo(Role).@"enum".field_names, @typeInfo(Role).@"enum".field_values) |name, value| {
            if (std.mem.eql(u8, name, text_value)) return @fromBackingInt(value);
        }
        return .user;
    }
};

/// 系统提示文本块。
pub const TextBlock = struct {
    text: []const u8,
};

const ToolUseBlock = struct {
    id: []const u8,
    name: []const u8,
    input: Value,
};

const ToolResultBlock = struct {
    tool_use_id: []const u8,
    content: []const u8,
};

const ImageBlock = struct {
    media_type: []const u8,
    data: []const u8,
};

/// 内容块：由 `type` 标签区分的多态枚举。
///
/// 已知变体序列化为 `{"type":"text","text":"..."}` 形状；未知类型经
/// [`ContentBlock.unknown`] 原样保留（见模块文档）。
pub const ContentBlock = union(enum) {
    text: []const u8,
    tool_use: ToolUseBlock,
    tool_result: ToolResultBlock,
    thinking: []const u8,
    refusal: []const u8,
    /// 图像块。`data` 是 **base64 载荷**（不含 `data:<mime>;base64,` 前缀）；
    /// `media_type` 形如 `image/png`。远程 http(s) URL 无法用此形状表达 —— 这类输入
    /// 仍走 [`ContentBlock.unknown`]，由各编解码器自行决定是否降级。
    image: ImageBlock,
    /// 未知块类型的逃生舱：`raw` 保留整份原始 JSON，往返无损。
    unknown: Value,
};

/// 单条消息。
pub const Message = struct {
    role: Role,
    content: []const ContentBlock = &.{},
};

/// 工具定义。
pub const ToolDef = struct {
    name: []const u8,
    description: ?[]const u8 = null,
    input_schema: Value = .null,
    extra: ObjectMap,
};

/// 工具选择策略。`raw` 是未知形状（如厂商私有结构）的逃生舱。
pub const ToolChoice = union(enum) {
    auto,
    none,
    required,
    /// 指定单个工具。
    specific: []const u8,
    /// 未知形状原样保留。
    raw: Value,
};

/// 采样参数。
pub const SamplingParams = struct {
    temperature: ?f64 = null,
    top_p: ?f64 = null,
    max_tokens: ?u64 = null,
    extra: ObjectMap,
};

/// 提供方无关的 LLM 请求。
pub const LlmRequest = struct {
    model: []const u8,
    messages: []const Message = &.{},
    system: []const TextBlock = &.{},
    tools: []const ToolDef = &.{},
    tool_choice: ?ToolChoice = null,
    sampling: ?SamplingParams = null,
    stream: bool = false,
    /// 未知顶层字段的逃生舱；原样收下、原样输出。
    extra: ObjectMap,
};

/// 非流式响应。
pub const LlmResponse = struct {
    id: []const u8,
    model: []const u8,
    outputs: []const ContentBlock = &.{},
    usage: Usage,
    stop_reason: StopReason,
};

/// 停止原因：**所有变体都序列化为裸字符串**（`"stop"` / `"length"` / 未分类原因原样）。
///
/// 刻意不用内部标签：下游编解码器（claude/gemini/openai）按字符串消费原因
/// （`other => s`）。若 `other` 序列化成 `{"other":"…"}`，会把非法形状注入 IR JSON。
pub const StopReason = union(enum) {
    stop,
    length,
    content_filter,
    tool_use,
    error_event,
    /// 未分类的厂商原因，原样保留（两个方向都是裸字符串）。
    other: []const u8,

    pub fn text(self: StopReason) []const u8 {
        return switch (self) {
            .stop => "stop",
            .length => "length",
            .content_filter => "content_filter",
            .tool_use => "tool_use",
            .error_event => "error",
            .other => |reason| reason,
        };
    }

    pub fn fromText(text_value: []const u8) StopReason {
        if (std.mem.eql(u8, text_value, "stop")) return .stop;
        if (std.mem.eql(u8, text_value, "length")) return .length;
        if (std.mem.eql(u8, text_value, "content_filter")) return .content_filter;
        if (std.mem.eql(u8, text_value, "tool_use")) return .tool_use;
        if (std.mem.eql(u8, text_value, "error")) return .error_event;
        return .{ .other = text_value };
    }
};

/// Token 用量 —— 归一化到一种记账约定。
///
/// 数量是提供方无关的计数，不是价格：本结构刻意不带任何成本/计费字段。
///
/// **约定（子集语义，与 `OpenAI` 一致）：**
/// - `prompt_tokens` / `completion_tokens` 是**总量**；
/// - `cached_tokens`、`cache_creation_tokens` 是 **`prompt_tokens` 的子集**；
/// - `reasoning_tokens` 是 **`completion_tokens` 的子集**。
///
/// 各编解码器自行与厂商形状互转：Claude 把缓存 token 报在 `input_tokens` *之外*，
/// Gemini 把 thinking 报在 `candidatesTokenCount` *之外*，所以解码时相加、编码时相减；
/// `OpenAI` Chat / Responses 本就符合约定。
pub const Usage = struct {
    prompt_tokens: u64 = 0,
    completion_tokens: u64 = 0,
    /// 缓存读 token —— **`prompt_tokens` 的子集**（Claude `cache_read_input_tokens`、
    /// `OpenAI` `prompt_tokens_details.cached_tokens`、Gemini `cachedContentTokenCount`）。
    cached_tokens: ?u64 = null,
    /// 缓存写 token —— 也是 **`prompt_tokens` 的子集**（Claude
    /// `cache_creation_input_tokens`、`OpenAI` `prompt_tokens_details.cache_write_tokens`）。
    cache_creation_tokens: ?u64 = null,
    /// 已计入 `completion_tokens` 的推理/思考 token（`OpenAI`
    /// `completion_tokens_details.reasoning_tokens`、Gemini `thoughtsTokenCount`）。
    reasoning_tokens: ?u64 = null,
};

const MessageStart = struct {
    id: []const u8,
    model: []const u8,
};

const TextDelta = struct {
    index: u32,
    text: []const u8,
};

const ToolCallStart = struct {
    index: u32,
    id: []const u8,
    name: []const u8,
};

const ToolCallDelta = struct {
    index: u32,
    arguments_delta: []const u8,
};

const ThinkingDelta = struct {
    index: u32,
    text: []const u8,
};

const MessageDelta = struct {
    usage: ?Usage = null,
};

const MessageStop = struct {
    reason: StopReason,
};

const RawStreamEvent = struct {
    data: Value,
};

const StreamErrorEvent = struct {
    message: []const u8,
};

/// 流式事件（带标签：`{"type":"text_delta", ...}`）。
///
/// 每个内容增量都带 `index` —— 这是工具片段拼装修复的关键：编解码器按 index 归属
/// 同一块的片段，而不是猜测。
pub const StreamEvent = union(enum) {
    message_start: MessageStart,
    text_delta: TextDelta,
    tool_call_start: ToolCallStart,
    tool_call_delta: ToolCallDelta,
    thinking_delta: ThinkingDelta,
    message_delta: MessageDelta,
    message_stop: MessageStop,
    /// 原样保留的不透明上游事件：IR 未建模的厂商事件类型（例如 Claude 的
    /// `citations_delta` 或未来的增量种类）。同协议编码器原样重发；其他协议可以忽略，
    /// 而不是静默丢掉整个事件。
    raw: RawStreamEvent,
    error_event: StreamErrorEvent,
};

// ============================================================================
// JSON 映射
// ============================================================================

/// 空对象（带 allocator 的 `ObjectMap`）。
pub fn emptyObject(allocator: Allocator) ObjectMap {
    _ = allocator;
    return ObjectMap.empty;
}

pub fn deinitValue(allocator: Allocator, value: Value) void {
    switch (value) {
        .number_string, .string => |text| allocator.free(text),
        .array => |array| {
            var owned = array;
            for (owned.items) |item| deinitValue(allocator, item);
            owned.deinit();
        },
        .object => |object| {
            var owned = object;
            var it = owned.iterator();
            while (it.next()) |entry| {
                allocator.free(entry.key_ptr.*);
                deinitValue(allocator, entry.value_ptr.*);
            }
            owned.deinit(allocator);
        },
        else => {},
    }
}

/// 深拷贝一个 JSON 值到 `allocator`（字符串也复制）。
pub fn deepDupe(allocator: Allocator, value: Value) Allocator.Error!Value {
    return switch (value) {
        .null => .null,
        .bool => |b| .{ .bool = b },
        .integer => |i| .{ .integer = i },
        .float => |f| .{ .float = f },
        .number_string => |s| .{ .number_string = try allocator.dupe(u8, s) },
        .string => |s| .{ .string = try allocator.dupe(u8, s) },
        .array => |array| blk: {
            var out = Array.init(allocator);
            errdefer deinitValue(allocator, .{ .array = out });
            try out.ensureTotalCapacity(array.items.len);
            for (array.items) |item| out.appendAssumeCapacity(try deepDupe(allocator, item));
            break :blk .{ .array = out };
        },
        .object => |object| blk: {
            var out = ObjectMap.empty;
            errdefer deinitValue(allocator, .{ .object = out });
            try out.ensureTotalCapacity(allocator, @intCast(object.count()));

            var it = object.iterator();
            while (it.next()) |entry| {
                const key = try allocator.dupe(u8, entry.key_ptr.*);
                errdefer allocator.free(key);

                const copied = try deepDupe(allocator, entry.value_ptr.*);
                errdefer deinitValue(allocator, copied);

                out.putAssumeCapacity(key, copied);
            }
            break :blk .{ .object = out };
        },
    };
}

/// 深拷贝值后写入对象；键由调用方持有。
pub fn putDupeValue(allocator: Allocator, out: *ObjectMap, key: []const u8, value: Value) Allocator.Error!void {
    const copied = try deepDupe(allocator, value);
    errdefer deinitValue(allocator, copied);
    try out.put(allocator, key, copied);
}

/// 深拷贝键和值后写入对象；插入失败时释放两者。
pub fn putDupeEntry(allocator: Allocator, out: *ObjectMap, key: []const u8, value: Value) Allocator.Error!void {
    const owned_key = try allocator.dupe(u8, key);
    errdefer allocator.free(owned_key);
    const copied = try deepDupe(allocator, value);
    errdefer deinitValue(allocator, copied);
    try out.put(allocator, owned_key, copied);
}

/// 语义相等：对象按 key 比较、与插入顺序无关；数组按下标；标量按标签与值。
pub fn valueEql(a: Value, b: Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .null => true,
        .bool => |left| left == b.bool,
        .integer => |left| left == b.integer,
        .float => |left| left == b.float,
        .number_string => |left| std.mem.eql(u8, left, b.number_string),
        .string => |left| std.mem.eql(u8, left, b.string),
        .array => |left| blk: {
            const right = b.array;
            if (left.items.len != right.items.len) break :blk false;
            for (left.items, right.items) |li, ri| {
                if (!valueEql(li, ri)) break :blk false;
            }
            break :blk true;
        },
        .object => |left| blk: {
            const right = b.object;
            if (left.count() != right.count()) break :blk false;
            var it = left.iterator();
            while (it.next()) |entry| {
                const other = right.get(entry.key_ptr.*) orelse break :blk false;
                if (!valueEql(entry.value_ptr.*, other)) break :blk false;
            }
            break :blk true;
        },
    };
}

fn putString(allocator: Allocator, map: *ObjectMap, key: []const u8, value: []const u8) Allocator.Error!void {
    try map.put(allocator, key, .{ .string = value });
}

/// `ContentBlock` → 带标签的 JSON 形状。
pub fn contentBlockToValue(allocator: Allocator, block: ContentBlock) Allocator.Error!Value {
    return switch (block) {
        .text => |text| {
            var map = ObjectMap.empty;
            try putString(allocator, &map, "type", "text");
            try putString(allocator, &map, "text", text);
            return .{ .object = map };
        },
        .tool_use => |tool| {
            var map = ObjectMap.empty;
            try putString(allocator, &map, "type", "tool_use");
            try putString(allocator, &map, "id", tool.id);
            try putString(allocator, &map, "name", tool.name);
            try putDupeValue(allocator, &map, "input", tool.input);
            return .{ .object = map };
        },
        .tool_result => |result| {
            var map = ObjectMap.empty;
            try putString(allocator, &map, "type", "tool_result");
            try putString(allocator, &map, "tool_use_id", result.tool_use_id);
            try putString(allocator, &map, "content", result.content);
            return .{ .object = map };
        },
        .thinking => |text| {
            var map = ObjectMap.empty;
            try putString(allocator, &map, "type", "thinking");
            try putString(allocator, &map, "text", text);
            return .{ .object = map };
        },
        .refusal => |text| {
            var map = ObjectMap.empty;
            try putString(allocator, &map, "type", "refusal");
            try putString(allocator, &map, "text", text);
            return .{ .object = map };
        },
        .image => |image| {
            var map = ObjectMap.empty;
            try putString(allocator, &map, "type", "image");
            try putString(allocator, &map, "media_type", image.media_type);
            try putString(allocator, &map, "data", image.data);
            return .{ .object = map };
        },
        // 逃生舱：原样输出，不重新打标签 —— 未知类型往返无损。
        .unknown => |raw| try deepDupe(allocator, raw),
    };
}

/// JSON 形状 → `ContentBlock`。
pub fn contentBlockFromValue(allocator: Allocator, value: Value) Allocator.Error!ContentBlock {
    const kind = valueString(value, "type") orelse
        return .{ .unknown = try deepDupe(allocator, value) };
    if (std.mem.eql(u8, kind, "text")) {
        return .{ .text = try dupeString(allocator, valueString(value, "text") orelse "") };
    }
    if (std.mem.eql(u8, kind, "tool_use")) {
        return .{ .tool_use = .{
            .id = try dupeString(allocator, valueString(value, "id") orelse ""),
            .name = try dupeString(allocator, valueString(value, "name") orelse ""),
            .input = try deepDupe(allocator, valueField(value, "input") orelse .null),
        } };
    }
    if (std.mem.eql(u8, kind, "tool_result")) {
        return .{ .tool_result = .{
            .tool_use_id = try dupeString(allocator, valueString(value, "tool_use_id") orelse ""),
            .content = try dupeString(allocator, valueString(value, "content") orelse ""),
        } };
    }
    if (std.mem.eql(u8, kind, "thinking")) {
        return .{ .thinking = try dupeString(allocator, valueString(value, "text") orelse "") };
    }
    if (std.mem.eql(u8, kind, "refusal")) {
        return .{ .refusal = try dupeString(allocator, valueString(value, "text") orelse "") };
    }
    if (std.mem.eql(u8, kind, "image")) {
        return .{ .image = .{
            .media_type = try dupeString(allocator, valueString(value, "media_type") orelse ""),
            .data = try dupeString(allocator, valueString(value, "data") orelse ""),
        } };
    }
    return .{ .unknown = try deepDupe(allocator, value) };
}

fn dupeString(allocator: Allocator, text_value: []const u8) Allocator.Error![]const u8 {
    return allocator.dupe(u8, text_value);
}

/// 对象字段查找。
pub fn valueField(value: Value, key: []const u8) ?Value {
    return switch (value) {
        .object => |object| object.get(key),
        else => null,
    };
}

/// 字段的字符串内容（类型不匹配时 null）。
pub fn valueString(value: Value, key: []const u8) ?[]const u8 {
    const field = valueField(value, key) orelse return null;
    return switch (field) {
        .string => |text| text,
        else => null,
    };
}

/// 顶层值本身是字符串时返回它。
pub fn asString(value: Value) ?[]const u8 {
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

/// 整数字段（浮点截断、数字字符串解析；类型不匹配时 null）。
pub fn valueInt(value: Value, key: []const u8) ?i64 {
    const field = valueField(value, key) orelse return null;
    return asInt(field);
}

pub fn asInt(value: Value) ?i64 {
    return switch (value) {
        .integer => |number| number,
        .float => |number| floatToInt(number),
        .number_string => |text| std.fmt.parseInt(i64, text, 10) catch null,
        else => null,
    };
}

/// 浮点 → `i64`：非有限值（`1e400` 一类载荷解析后可能成为 `inf`，构造值也可能是
/// `NaN`）与超出 `i64` 的值都降级为 `null`。`@trunc` 到整数在越界时是非法行为，
/// 敌意上游用 `1e308` 就能触发，因此范围检查必须在转换之前完成。
pub fn floatToInt(number: f64) ?i64 {
    if (!std.math.isFinite(number)) return null;
    // 2^63 是 f64 能精确表示的 `i64` 边界；`maxInt(i64)` 本身不能精确表示，
    // 用它比较会放过恰好等于 2^63 的值。
    const limit: f64 = 9_223_372_036_854_775_808.0;
    if (number >= limit or number <= -limit) return null;
    const truncated: i64 = @trunc(number);
    return truncated;
}

/// `u64` 计数 → 线上 JSON 整数：超出 `i64` 的计数饱和到上界，而不是让 `@intCast`
/// 在敌意计数（或饱和求和的结果）上崩溃。
pub fn integerFromUnsigned(number: u64) i64 {
    return std.math.cast(i64, number) orelse std.math.maxInt(i64);
}

pub fn valueFloat(value: Value, key: []const u8) ?f64 {
    const field = valueField(value, key) orelse return null;
    return switch (field) {
        .float => |number| number,
        .integer => |number| @floatFromInt(number),
        .number_string => |text| std.fmt.parseFloat(f64, text) catch null,
        else => null,
    };
}

pub fn valueBool(value: Value, key: []const u8) ?bool {
    const field = valueField(value, key) orelse return null;
    return switch (field) {
        .bool => |flag| flag,
        else => null,
    };
}

pub fn valueArray(value: Value, key: []const u8) ?Array {
    const field = valueField(value, key) orelse return null;
    return switch (field) {
        .array => |array| array,
        else => null,
    };
}

pub fn valueObject(value: Value, key: []const u8) ?ObjectMap {
    const field = valueField(value, key) orelse return null;
    return switch (field) {
        .object => |object| object,
        else => null,
    };
}

/// `Message` → JSON。
pub fn messageToValue(allocator: Allocator, message: Message) Allocator.Error!Value {
    var map = ObjectMap.empty;
    try putString(allocator, &map, "role", message.role.text());
    if (message.content.len != 0) {
        var array = Array.init(allocator);
        try array.ensureTotalCapacity(message.content.len);
        for (message.content) |block| {
            array.appendAssumeCapacity(try contentBlockToValue(allocator, block));
        }
        try map.put(allocator, "content", .{ .array = array });
    }
    return .{ .object = map };
}

/// JSON → `Message`。
pub fn messageFromValue(allocator: Allocator, value: Value) Allocator.Error!Message {
    const role = Role.fromText(valueString(value, "role") orelse "user");
    const content_value = valueField(value, "content");
    var blocks = std.ArrayListUnmanaged(ContentBlock).empty;
    if (content_value) |content| switch (content) {
        .array => |array| {
            try blocks.ensureTotalCapacity(allocator, array.items.len);
            for (array.items) |item| {
                blocks.appendAssumeCapacity(try contentBlockFromValue(allocator, item));
            }
        },
        else => {},
    };
    return .{ .role = role, .content = try blocks.toOwnedSlice(allocator) };
}

/// `Usage` → JSON（总量字段始终输出）。
///
/// 计数是 `u64`，wire 整数是 `i64`：超出上界的敌意计数饱和而不是崩溃。
pub fn usageToValue(allocator: Allocator, usage: Usage) Allocator.Error!Value {
    var map = ObjectMap.empty;
    try map.put(allocator, "prompt_tokens", .{ .integer = integerFromUnsigned(usage.prompt_tokens) });
    try map.put(allocator, "completion_tokens", .{ .integer = integerFromUnsigned(usage.completion_tokens) });
    if (usage.cached_tokens) |cached| try map.put(allocator, "cached_tokens", .{ .integer = integerFromUnsigned(cached) });
    if (usage.cache_creation_tokens) |created| try map.put(allocator, "cache_creation_tokens", .{ .integer = integerFromUnsigned(created) });
    if (usage.reasoning_tokens) |reasoning| try map.put(allocator, "reasoning_tokens", .{ .integer = integerFromUnsigned(reasoning) });
    return .{ .object = map };
}

/// JSON → `Usage`。
pub fn usageFromValue(value: Value) Usage {
    const prompt: u64 = if (valueInt(value, "prompt_tokens")) |n| @intCast(@max(n, 0)) else 0;
    const completion: u64 = if (valueInt(value, "completion_tokens")) |n| @intCast(@max(n, 0)) else 0;
    return .{
        .prompt_tokens = prompt,
        .completion_tokens = completion,
        .cached_tokens = optionalUnsigned(valueInt(value, "cached_tokens")),
        .cache_creation_tokens = optionalUnsigned(valueInt(value, "cache_creation_tokens")),
        .reasoning_tokens = optionalUnsigned(valueInt(value, "reasoning_tokens")),
    };
}

fn optionalUnsigned(raw: ?i64) ?u64 {
    const number = raw orelse return null;
    return @intCast(@max(number, 0));
}

/// `StopReason` → 裸字符串 JSON。
pub fn stopReasonToValue(reason: StopReason) Value {
    return .{ .string = reason.text() };
}

/// JSON → `StopReason`。
pub fn stopReasonFromValue(value: Value) StopReason {
    return switch (value) {
        .string => |text| StopReason.fromText(text),
        else => .{ .other = "" },
    };
}

/// `ToolDef` → JSON。
pub fn toolDefToValue(allocator: Allocator, tool: ToolDef) Allocator.Error!Value {
    var map = ObjectMap.empty;
    try putString(allocator, &map, "name", tool.name);
    if (tool.description) |description| try putString(allocator, &map, "description", description);
    try putDupeValue(allocator, &map, "input_schema", tool.input_schema);
    var it = tool.extra.iterator();
    while (it.next()) |entry| {
        if (!map.contains(entry.key_ptr.*)) {
            try putDupeEntry(allocator, &map, entry.key_ptr.*, entry.value_ptr.*);
        }
    }
    return .{ .object = map };
}

/// JSON → `ToolDef`。
pub fn toolDefFromValue(allocator: Allocator, value: Value) Allocator.Error!ToolDef {
    var extra = ObjectMap.empty;
    if (value == .object) {
        var it = value.object.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            if (std.mem.eql(u8, key, "name") or std.mem.eql(u8, key, "description") or
                std.mem.eql(u8, key, "input_schema")) continue;
            try putDupeEntry(allocator, &extra, key, entry.value_ptr.*);
        }
    }
    return .{
        .name = try dupeString(allocator, valueString(value, "name") orelse ""),
        .description = if (valueString(value, "description")) |text| try dupeString(allocator, text) else null,
        .input_schema = try deepDupe(allocator, valueField(value, "input_schema") orelse .null),
        .extra = extra,
    };
}

/// `ToolChoice` → JSON（外部标签形状）。
pub fn toolChoiceToValue(allocator: Allocator, choice: ToolChoice) Allocator.Error!Value {
    switch (choice) {
        .auto => return .{ .string = "auto" },
        .none => return .{ .string = "none" },
        .required => return .{ .string = "required" },
        .specific => |name| {
            var map = ObjectMap.empty;
            try putString(allocator, &map, "specific", name);
            return .{ .object = map };
        },
        .raw => |raw| {
            var map = ObjectMap.empty;
            try putDupeValue(allocator, &map, "raw", raw);
            return .{ .object = map };
        },
    }
}

/// JSON → `ToolChoice`。
pub fn toolChoiceFromValue(allocator: Allocator, value: Value) Allocator.Error!ToolChoice {
    switch (value) {
        .string => |text| {
            if (std.mem.eql(u8, text, "auto")) return .auto;
            if (std.mem.eql(u8, text, "none")) return .none;
            if (std.mem.eql(u8, text, "required")) return .required;
            return .{ .raw = try deepDupe(allocator, value) };
        },
        .object => |object| {
            if (object.get("specific")) |specific| {
                if (asString(specific)) |name| return .{ .specific = try dupeString(allocator, name) };
            }
            if (object.get("raw")) |raw| return .{ .raw = try deepDupe(allocator, raw) };
            return .{ .raw = try deepDupe(allocator, value) };
        },
        else => return .{ .raw = try deepDupe(allocator, value) },
    }
}

/// `SamplingParams` → JSON。
pub fn samplingToValue(allocator: Allocator, sampling: SamplingParams) Allocator.Error!Value {
    var map = ObjectMap.empty;
    if (sampling.temperature) |temperature| try map.put(allocator, "temperature", .{ .float = temperature });
    if (sampling.top_p) |top_p| try map.put(allocator, "top_p", .{ .float = top_p });
    if (sampling.max_tokens) |max_tokens| try map.put(allocator, "max_tokens", .{ .integer = integerFromUnsigned(max_tokens) });
    var it = sampling.extra.iterator();
    while (it.next()) |entry| {
        if (!map.contains(entry.key_ptr.*)) {
            try putDupeEntry(allocator, &map, entry.key_ptr.*, entry.value_ptr.*);
        }
    }
    return .{ .object = map };
}

/// JSON → `SamplingParams`。
pub fn samplingFromValue(allocator: Allocator, value: Value) Allocator.Error!SamplingParams {
    var extra = ObjectMap.empty;
    if (value == .object) {
        var it = value.object.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            if (std.mem.eql(u8, key, "temperature") or std.mem.eql(u8, key, "top_p") or
                std.mem.eql(u8, key, "max_tokens")) continue;
            try putDupeEntry(allocator, &extra, key, entry.value_ptr.*);
        }
    }
    const max_tokens: ?u64 = if (valueInt(value, "max_tokens")) |n| @intCast(@max(n, 0)) else null;
    return .{
        .temperature = valueFloat(value, "temperature"),
        .top_p = valueFloat(value, "top_p"),
        .max_tokens = max_tokens,
        .extra = extra,
    };
}

/// `LlmRequest` → JSON。
pub fn requestToValue(allocator: Allocator, request: *const LlmRequest) Allocator.Error!Value {
    var map = ObjectMap.empty;
    try putString(allocator, &map, "model", request.model);

    if (request.messages.len != 0) {
        var messages = Array.init(allocator);
        try messages.ensureTotalCapacity(request.messages.len);
        for (request.messages) |message| {
            messages.appendAssumeCapacity(try messageToValue(allocator, message));
        }
        try map.put(allocator, "messages", .{ .array = messages });
    }

    if (request.system.len != 0) {
        var system = Array.init(allocator);
        try system.ensureTotalCapacity(request.system.len);
        for (request.system) |block| {
            var item = ObjectMap.empty;
            try putString(allocator, &item, "text", block.text);
            system.appendAssumeCapacity(.{ .object = item });
        }
        try map.put(allocator, "system", .{ .array = system });
    }

    if (request.tools.len != 0) {
        var tools = Array.init(allocator);
        try tools.ensureTotalCapacity(request.tools.len);
        for (request.tools) |tool| {
            tools.appendAssumeCapacity(try toolDefToValue(allocator, tool));
        }
        try map.put(allocator, "tools", .{ .array = tools });
    }

    if (request.tool_choice) |choice| {
        try map.put(allocator, "tool_choice", try toolChoiceToValue(allocator, choice));
    }

    if (request.sampling) |sampling| {
        try map.put(allocator, "sampling", try samplingToValue(allocator, sampling));
    }

    try map.put(allocator, "stream", .{ .bool = request.stream });

    var it = request.extra.iterator();
    while (it.next()) |entry| {
        if (!map.contains(entry.key_ptr.*)) {
            try putDupeEntry(allocator, &map, entry.key_ptr.*, entry.value_ptr.*);
        }
    }

    return .{ .object = map };
}

/// JSON → `LlmRequest`。
pub fn requestFromValue(allocator: Allocator, value: Value) Allocator.Error!LlmRequest {
    var messages = std.ArrayListUnmanaged(Message).empty;
    if (valueArray(value, "messages")) |array| {
        try messages.ensureTotalCapacity(allocator, array.items.len);
        for (array.items) |item| {
            messages.appendAssumeCapacity(try messageFromValue(allocator, item));
        }
    }

    var system = std.ArrayListUnmanaged(TextBlock).empty;
    if (valueArray(value, "system")) |array| {
        try system.ensureTotalCapacity(allocator, array.items.len);
        for (array.items) |item| {
            const text = valueString(item, "text") orelse "";
            system.appendAssumeCapacity(.{ .text = try dupeString(allocator, text) });
        }
    }

    var tools = std.ArrayListUnmanaged(ToolDef).empty;
    if (valueArray(value, "tools")) |array| {
        try tools.ensureTotalCapacity(allocator, array.items.len);
        for (array.items) |item| {
            tools.appendAssumeCapacity(try toolDefFromValue(allocator, item));
        }
    }

    var extra = ObjectMap.empty;
    if (value == .object) {
        var it = value.object.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            if (std.mem.eql(u8, key, "model") or std.mem.eql(u8, key, "messages") or
                std.mem.eql(u8, key, "system") or std.mem.eql(u8, key, "tools") or
                std.mem.eql(u8, key, "tool_choice") or std.mem.eql(u8, key, "sampling") or
                std.mem.eql(u8, key, "stream")) continue;
            try putDupeEntry(allocator, &extra, key, entry.value_ptr.*);
        }
    }

    return .{
        .model = try dupeString(allocator, valueString(value, "model") orelse ""),
        .messages = try messages.toOwnedSlice(allocator),
        .system = try system.toOwnedSlice(allocator),
        .tools = try tools.toOwnedSlice(allocator),
        .tool_choice = if (valueField(value, "tool_choice")) |choice| try toolChoiceFromValue(allocator, choice) else null,
        .sampling = if (valueField(value, "sampling")) |sampling| try samplingFromValue(allocator, sampling) else null,
        .stream = valueBool(value, "stream") orelse false,
        .extra = extra,
    };
}

/// `LlmResponse` → JSON。
pub fn responseToValue(allocator: Allocator, response: *const LlmResponse) Allocator.Error!Value {
    var map = ObjectMap.empty;
    try putString(allocator, &map, "id", response.id);
    try putString(allocator, &map, "model", response.model);

    if (response.outputs.len != 0) {
        var outputs = Array.init(allocator);
        try outputs.ensureTotalCapacity(response.outputs.len);
        for (response.outputs) |block| {
            outputs.appendAssumeCapacity(try contentBlockToValue(allocator, block));
        }
        try map.put(allocator, "outputs", .{ .array = outputs });
    }

    try map.put(allocator, "usage", try usageToValue(allocator, response.usage));
    try map.put(allocator, "stop_reason", stopReasonToValue(response.stop_reason));

    return .{ .object = map };
}

/// JSON → `LlmResponse`。
pub fn responseFromValue(allocator: Allocator, value: Value) Allocator.Error!LlmResponse {
    var outputs = std.ArrayListUnmanaged(ContentBlock).empty;
    if (valueArray(value, "outputs")) |array| {
        try outputs.ensureTotalCapacity(allocator, array.items.len);
        for (array.items) |item| {
            outputs.appendAssumeCapacity(try contentBlockFromValue(allocator, item));
        }
    }

    return .{
        .id = try dupeString(allocator, valueString(value, "id") orelse ""),
        .model = try dupeString(allocator, valueString(value, "model") orelse ""),
        .outputs = try outputs.toOwnedSlice(allocator),
        .usage = if (valueField(value, "usage")) |usage| usageFromValue(usage) else .{},
        .stop_reason = if (valueField(value, "stop_reason")) |reason| stopReasonFromValue(reason) else .stop,
    };
}

/// `StreamEvent` → 带 `type` 标签的 JSON。
pub fn streamEventToValue(allocator: Allocator, event: StreamEvent) Allocator.Error!Value {
    var map = ObjectMap.empty;
    switch (event) {
        .message_start => |start| {
            try putString(allocator, &map, "type", "message_start");
            try putString(allocator, &map, "id", start.id);
            try putString(allocator, &map, "model", start.model);
        },
        .text_delta => |delta| {
            try putString(allocator, &map, "type", "text_delta");
            try map.put(allocator, "index", .{ .integer = @intCast(delta.index) });
            try putString(allocator, &map, "text", delta.text);
        },
        .tool_call_start => |start| {
            try putString(allocator, &map, "type", "tool_call_start");
            try map.put(allocator, "index", .{ .integer = @intCast(start.index) });
            try putString(allocator, &map, "id", start.id);
            try putString(allocator, &map, "name", start.name);
        },
        .tool_call_delta => |delta| {
            try putString(allocator, &map, "type", "tool_call_delta");
            try map.put(allocator, "index", .{ .integer = @intCast(delta.index) });
            try putString(allocator, &map, "arguments_delta", delta.arguments_delta);
        },
        .thinking_delta => |delta| {
            try putString(allocator, &map, "type", "thinking_delta");
            try map.put(allocator, "index", .{ .integer = @intCast(delta.index) });
            try putString(allocator, &map, "text", delta.text);
        },
        .message_delta => |delta| {
            try putString(allocator, &map, "type", "message_delta");
            if (delta.usage) |usage| try map.put(allocator, "usage", try usageToValue(allocator, usage));
        },
        .message_stop => |stop| {
            try putString(allocator, &map, "type", "message_stop");
            try map.put(allocator, "reason", stopReasonToValue(stop.reason));
        },
        .raw => |raw| {
            try putString(allocator, &map, "type", "raw");
            try putDupeValue(allocator, &map, "data", raw.data);
        },
        .error_event => |event_error| {
            try putString(allocator, &map, "type", "error");
            try putString(allocator, &map, "message", event_error.message);
        },
    }
    return .{ .object = map };
}

/// JSON → `StreamEvent`（未知 `type` 落入 `raw`，不丢事件）。
pub fn streamEventFromValue(allocator: Allocator, value: Value) Allocator.Error!StreamEvent {
    const kind = valueString(value, "type") orelse "";
    if (std.mem.eql(u8, kind, "message_start")) {
        return .{ .message_start = .{
            .id = try dupeString(allocator, valueString(value, "id") orelse ""),
            .model = try dupeString(allocator, valueString(value, "model") orelse ""),
        } };
    }
    if (std.mem.eql(u8, kind, "text_delta")) {
        return .{ .text_delta = .{
            .index = eventIndex(valueInt(value, "index")),
            .text = try dupeString(allocator, valueString(value, "text") orelse ""),
        } };
    }
    if (std.mem.eql(u8, kind, "tool_call_start")) {
        return .{ .tool_call_start = .{
            .index = eventIndex(valueInt(value, "index")),
            .id = try dupeString(allocator, valueString(value, "id") orelse ""),
            .name = try dupeString(allocator, valueString(value, "name") orelse ""),
        } };
    }
    if (std.mem.eql(u8, kind, "tool_call_delta")) {
        return .{ .tool_call_delta = .{
            .index = eventIndex(valueInt(value, "index")),
            .arguments_delta = try dupeString(allocator, valueString(value, "arguments_delta") orelse ""),
        } };
    }
    if (std.mem.eql(u8, kind, "thinking_delta")) {
        return .{ .thinking_delta = .{
            .index = eventIndex(valueInt(value, "index")),
            .text = try dupeString(allocator, valueString(value, "text") orelse ""),
        } };
    }
    if (std.mem.eql(u8, kind, "message_delta")) {
        return .{ .message_delta = .{
            .usage = if (valueField(value, "usage")) |usage| usageFromValue(usage) else null,
        } };
    }
    if (std.mem.eql(u8, kind, "message_stop")) {
        return .{ .message_stop = .{
            .reason = if (valueField(value, "reason")) |reason| stopReasonFromValue(reason) else .stop,
        } };
    }
    if (std.mem.eql(u8, kind, "error")) {
        return .{ .error_event = .{
            .message = try dupeString(allocator, valueString(value, "message") orelse ""),
        } };
    }
    return .{ .raw = .{ .data = try deepDupe(allocator, value) } };
}

/// wire 块索引（`u64`）→ IR `u32`：缺失/类型错读 0，超出 `u32` 饱和而非回绕。
pub fn eventIndex(raw: ?i64) u32 {
    const value = raw orelse return 0;
    if (value <= 0) return 0;
    if (value > std.math.maxInt(u32)) return std.math.maxInt(u32);
    return @intCast(value);
}

const __colocated_test_namespace = @This();

// ---- 合并自 protocol-bridge/tests/ir.zig ----
pub const test_protocol_bridge_tests_ir = struct {
    // IR 模块行为测试：无损往返、逃生舱、`skip_serializing_if`、带标签形状。

    const std_ct = @import("std");

    const testing = std_ct.testing;

    const ir = __colocated_test_namespace;

    fn parse(allocator: std_ct.mem.Allocator, text: []const u8) !Value {
        return std_ct.json.parseFromSliceLeaky(Value, allocator, text, .{});
    }

    /// 覆盖每个 `ContentBlock` 变体的往返载荷。
    fn fullRequest(allocator: std_ct.mem.Allocator) !LlmRequest {
        const blocks = try allocator.alloc(ContentBlock, 7);
        blocks[0] = .{ .text = "hi" };
        blocks[1] = .{ .tool_use = .{
            .id = "tu_1",
            .name = "search",
            .input = try parse(allocator, "{\"q\":\"ferrite\"}"),
        } };
        blocks[2] = .{ .tool_result = .{ .tool_use_id = "tu_1", .content = "result" } };
        blocks[3] = .{ .thinking = "hmm" };
        blocks[4] = .{ .refusal = "no" };
        blocks[5] = .{ .image = .{ .media_type = "image/png", .data = "AAAB" } };
        // 未知块类型：逃生舱必须吞下并原样输出。
        blocks[6] = .{ .unknown = try parse(allocator, "{\"type\":\"brand_new_block\",\"foo\":\"bar\"}") };

        const messages = try allocator.alloc(Message, 1);
        messages[0] = .{ .role = .assistant, .content = blocks };

        const system = try allocator.alloc(TextBlock, 1);
        system[0] = .{ .text = "sys" };

        const tools = try allocator.alloc(ToolDef, 1);
        tools[0] = .{
            .name = "search",
            .description = "desc",
            .input_schema = try parse(allocator, "{\"type\":\"object\"}"),
            .extra = ObjectMap.empty,
        };

        return .{
            .model = "gpt-x",
            .messages = messages,
            .system = system,
            .tools = tools,
            .tool_choice = .auto,
            .sampling = .{
                .temperature = 0.7,
                .top_p = 0.9,
                .max_tokens = 128,
                .extra = ObjectMap.empty,
            },
            .stream = true,
            .extra = ObjectMap.empty,
        };
    }

    // 1. 无损往返：每个 ContentBlock 变体（含 Unknown 逃生舱）序列化 → 反序列化后语义
    //    等价。这是 IR 作为中继枢纽的硬契约：任何编解码器经 IR 中转都不得丢信息。
    test "ir 往返对所有内容块无损" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        const request = try fullRequest(allocator);
        const value = try ir.requestToValue(allocator, &request);
        const back = try ir.requestFromValue(allocator, value);
        try testing.expect(ir.valueEql(value, try ir.requestToValue(allocator, &back)));
        try testing.expectEqual(@as(usize, 7), back.messages[0].content.len);
        // Unknown 键顺序无关，语义等价即可。
        const expected_unknown = try parse(allocator, "{\"type\":\"brand_new_block\",\"foo\":\"bar\"}");
        try testing.expect(ir.valueEql(expected_unknown, back.messages[0].content[6].unknown));
    }

    // 2. 未知顶层字段被保留：不在 schema 里的键必须落入 extra，并在重新序列化时原样出现。
    //    逃生舱失效会让新厂商字段在第一跳静默消失，响应无法按原格式写回。
    test "ir 通过 extra 保留未知顶层字段" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        const request = try ir.requestFromValue(allocator, try parse(allocator, "{\"model\":\"x\",\"messages\":[],\"unknown_key\":1}"));
        try testing.expectEqual(@as(i64, 1), request.extra.get("unknown_key").?.integer);

        const again = try std_ct.json.Stringify.valueAlloc(allocator, try ir.requestToValue(allocator, &request), .{});
        try testing.expect(std_ct.mem.indexOf(u8, again, "\"unknown_key\":1") != null);
    }

    // 3. 未知块类型进入 Unknown：解析器遇到无模型的 type 时整份对象落进 raw，
    //    序列化时原样输出（不重新打标签）。
    test "ir 将未知块类型归入 unknown" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        const block = try ir.contentBlockFromValue(allocator, try parse(allocator, "{\"type\":\"brand_new_block\",\"foo\":\"bar\"}"));
        try testing.expect(block == .unknown);
        try testing.expect(ir.valueEql(
            try parse(allocator, "{\"type\":\"brand_new_block\",\"foo\":\"bar\"}"),
            block.unknown,
        ));

        const again = try ir.contentBlockToValue(allocator, block);
        const reparsed = try parse(allocator, try std_ct.json.Stringify.valueAlloc(allocator, again, .{}));
        try testing.expect(ir.valueEql(reparsed, try parse(allocator, "{\"type\":\"brand_new_block\",\"foo\":\"bar\"}")));
    }

    // 3b. 已建模的 image 块必须派发到 image 变体，而不是静默落入 Unknown。
    test "ir 将 image 块分派到 image 变体" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        const block = try ir.contentBlockFromValue(allocator, try parse(allocator, "{\"type\":\"image\",\"media_type\":\"image/png\",\"data\":\"AAAB\"}"));
        try testing.expect(block == .image);
        try testing.expectEqualStrings("image/png", block.image.media_type);
        try testing.expectEqualStrings("AAAB", block.image.data);

        const again = try ir.contentBlockToValue(allocator, block);
        const reparsed = try parse(allocator, try std_ct.json.Stringify.valueAlloc(allocator, again, .{}));
        try testing.expect(ir.valueEql(reparsed, try parse(allocator, "{\"type\":\"image\",\"media_type\":\"image/png\",\"data\":\"AAAB\"}")));
    }

    // 4. skip_serializing_if：空集合不产生噪声键。
    test "ir 不序列化空集合" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        const request = LlmRequest{ .model = "x", .extra = ObjectMap.empty };
        const value = try ir.requestToValue(allocator, &request);
        for ([_][]const u8{ "messages", "system", "tools", "tool_choice", "sampling", "temperature", "top_p", "max_tokens" }) |key| {
            try testing.expect(!value.object.contains(key));
        }
    }

    // 5. StreamEvent 带标签形状：tag = "type" + snake_case，且带 index 字段。
    test "ir 流事件序列化为 type 标签结构" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        const delta = try ir.streamEventToValue(allocator, .{ .text_delta = .{ .index = 1, .text = "hi" } });
        try testing.expect(ir.valueEql(delta, try parse(allocator, "{\"type\":\"text_delta\",\"index\":1,\"text\":\"hi\"}")));

        const start = try ir.streamEventToValue(allocator, .{ .message_start = .{ .id = "msg_1", .model = "m" } });
        try testing.expect(ir.valueEql(start, try parse(allocator, "{\"type\":\"message_start\",\"id\":\"msg_1\",\"model\":\"m\"}")));
    }

    // 逐个变体钉住 wire 形状并往返：新增变体只改枚举不改映射会在这里失败，
    // 也不会在编解码器测试里才暴露。
    test "ir 流事件逐变体钉住 wire 形状并可往返" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        const cases = [_]struct { expected: []const u8, event: ir.StreamEvent }{
            .{
                .expected = "{\"type\":\"tool_call_start\",\"index\":2,\"id\":\"call_1\",\"name\":\"get\"}",
                .event = .{ .tool_call_start = .{ .index = 2, .id = "call_1", .name = "get" } },
            },
            .{
                .expected = "{\"type\":\"tool_call_delta\",\"index\":2,\"arguments_delta\":\"{}\"}",
                .event = .{ .tool_call_delta = .{ .index = 2, .arguments_delta = "{}" } },
            },
            .{
                .expected = "{\"type\":\"thinking_delta\",\"index\":0,\"text\":\"hmm\"}",
                .event = .{ .thinking_delta = .{ .index = 0, .text = "hmm" } },
            },
            .{
                .expected = "{\"type\":\"message_delta\"}",
                .event = .{ .message_delta = .{} },
            },
            .{
                .expected = "{\"type\":\"message_delta\",\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":2}}",
                .event = .{ .message_delta = .{ .usage = .{ .prompt_tokens = 1, .completion_tokens = 2 } } },
            },
            .{
                .expected = "{\"type\":\"message_stop\",\"reason\":\"length\"}",
                .event = .{ .message_stop = .{ .reason = .length } },
            },
            .{
                .expected = "{\"type\":\"error\",\"message\":\"boom\"}",
                .event = .{ .error_event = .{ .message = "boom" } },
            },
        };
        for (cases) |case| {
            const encoded = try ir.streamEventToValue(allocator, case.event);
            try testing.expect(ir.valueEql(encoded, try parse(allocator, case.expected)));

            // 往返后再编码必须等于原编码：raw 之外的变体都能完全重建。
            const round = try ir.streamEventFromValue(allocator, encoded);
            try testing.expect(ir.valueEql(try ir.streamEventToValue(allocator, round), encoded));
        }

        // 不透明事件原样保留整份 JSON。解码侧有意把整个对象收进 raw，因此只钉住编码形状。
        const raw_encoded = try ir.streamEventToValue(allocator, .{ .raw = .{ .data = try parse(allocator, "{\"kind\":\"citations_delta\"}") } });
        try testing.expect(ir.valueEql(raw_encoded, try parse(allocator, "{\"type\":\"raw\",\"data\":{\"kind\":\"citations_delta\"}}")));
    }

    // StopReason 统一序列化为裸字符串，未分类原因原样透传。
    test "ir StopReason 使用 snake_case，other 原样保留" {
        try testing.expectEqualStrings("content_filter", ir.stopReasonToValue(.content_filter).string);
        try testing.expectEqualStrings("tool_use", ir.stopReasonToValue(.tool_use).string);
        try testing.expectEqualStrings("spam", ir.stopReasonToValue(.{ .other = "spam" }).string);

        try testing.expect(ir.stopReasonFromValue(.{ .string = "spam" }) == .other);
        try testing.expectEqualStrings("spam", ir.stopReasonFromValue(.{ .string = "spam" }).other);
        try testing.expect(ir.stopReasonFromValue(.{ .string = "content_filter" }) == .content_filter);
    }

    // Role 无标签、snake_case，避免编解码器各写一份字符串映射。
    test "ir Role 使用 snake_case" {
        try testing.expectEqualStrings("assistant", Role.assistant.text());
        try testing.expectEqual(Role.tool, Role.fromText("tool"));
    }

    // 采样参数是全空时用 null 表示，而不是 “全默认”。
    test "采样参数为空时折叠为 null" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        _ = allocator;
        const absent = try @import("codec_kit.zig").samplingParams(null, null, null, ObjectMap.empty);
        try testing.expect(absent == null);
    }

    // 敌意数值：`1e308` 是合法 f64 但远超 `i64`，`@trunc` 到整数会非法行为；
    // `1e400` 解析成 `number_string` / 构造值可能非有限。两者都必须降级为 null。
    test "极端浮点数降级而非触发陷阱" {
        try testing.expect(asInt(.{ .float = 1e308 }) == null);
        try testing.expect(asInt(.{ .float = -1e308 }) == null);
        try testing.expect(asInt(.{ .float = std.math.inf(f64) }) == null);
        try testing.expect(asInt(.{ .float = std.math.nan(f64) }) == null);
        try testing.expectEqual(@as(i64, -7), asInt(.{ .float = -7.9 }).?);
        try testing.expectEqual(@as(i64, 42), asInt(.{ .float = 42.0 }).?);
        // `1e400` 在动态 JSON 解析里落成 number_string，整数读取同样降级。
        try testing.expect(asInt(.{ .number_string = "1e400" }) == null);
    }

    // `u64` 计数编码成 `i64` wire 整数：敌意计数饱和到上界，绝不崩溃。
    test "usage 编码将超大计数饱和处理" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        const saturated = Usage{
            .prompt_tokens = std.math.maxInt(u64),
            .completion_tokens = std.math.maxInt(u64),
            .cached_tokens = std.math.maxInt(u64),
        };
        const value = try usageToValue(allocator, saturated);
        try testing.expectEqual(@as(i64, std.math.maxInt(i64)), valueInt(value, "prompt_tokens").?);
        try testing.expectEqual(@as(i64, std.math.maxInt(i64)), valueInt(value, "completion_tokens").?);
        try testing.expectEqual(@as(i64, std.math.maxInt(i64)), valueInt(value, "cached_tokens").?);

        // 常规计数原样穿过。
        const normal = try usageToValue(allocator, .{ .prompt_tokens = 7, .completion_tokens = 3 });
        try testing.expectEqual(@as(i64, 7), valueInt(normal, "prompt_tokens").?);
        try testing.expectEqual(@as(i64, 3), valueInt(normal, "completion_tokens").?);
    }
};
