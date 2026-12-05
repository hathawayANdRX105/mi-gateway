//! 每个格式编解码器共同依赖的 JSON 工具包。
//!
//! 宽松解码（`field`/`text`/`uint`… 类型不匹配一律降级为默认值）、字段存在性
//! （`field` 区分 “键缺失” 与 “键存在且为 null”）、逃生舱序列化（`JsonObjectBuilder`/`JsonArrayBuilder`
//! 构造器、`applyExtraMap`），以及字段映射助手（`decodeTextBlocks`、
//! `samplingParams`）。
//!
//! 本模块是 crate 内部实现，刻意与 [`ir`] 的数据模型分开：模型文件保持为
//! `Role`、`ContentBlock`、`LlmRequest` 之类的可读类型目录，而每个编解码器
//! （claude、gemini、openai、responses）都针对同一套宽松/存在性/逃生舱工具编译。
//!
//! [`ir`]: ir.zig

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const Array = std.json.Array;

const adapter = @import("adapter.zig");
const ir = @import("ir.zig");

pub const AdapterError = adapter.AdapterError;

/// 解析 JSON 体（四个编解码器 `decodeRequest`/`decodeResponse` 的共同入口）：
/// 解析失败一律映射为 [`AdapterError.DecodeFailed`]。
pub fn decodeBody(allocator: Allocator, body: []const u8) anyerror!Value {
    return std.json.parseFromSliceLeaky(Value, allocator, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.DecodeFailed,
    };
}

/// 任意 JSON 值序列化为字节（四个编解码器 `encodeResponse` 的共同出口）。
pub fn encodeValue(allocator: Allocator, value: Value) Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(allocator, value, .{});
}

/// `JsonObjectBuilder` 对象序列化为 JSON 字节（四个编解码器 `encodeRequest` 的共同出口）。
pub fn encodeObject(allocator: Allocator, object: ObjectMap) Allocator.Error![]u8 {
    return encodeValue(allocator, .{ .object = object });
}

/// 构造器：可读地拼装一个 JSON 对象。
pub const JsonObjectBuilder = struct {
    allocator: Allocator,
    inner: ObjectMap,

    pub fn init(allocator: Allocator) JsonObjectBuilder {
        return .{ .allocator = allocator, .inner = ObjectMap.empty };
    }

    pub fn value(self: *const JsonObjectBuilder) Value {
        return .{ .object = self.inner };
    }

    pub fn put(self: *JsonObjectBuilder, key: []const u8, item: Value) Allocator.Error!void {
        try self.inner.put(self.allocator, key, item);
    }

    pub fn putDupeValue(self: *JsonObjectBuilder, key: []const u8, item: Value) Allocator.Error!void {
        try ir.putDupeValue(self.allocator, &self.inner, key, item);
    }

    pub fn text(self: *JsonObjectBuilder, key: []const u8, item: []const u8) Allocator.Error!void {
        try self.inner.put(self.allocator, key, .{ .string = item });
    }

    pub fn optText(self: *JsonObjectBuilder, key: []const u8, item: ?[]const u8) Allocator.Error!void {
        if (item) |text_value| try self.inner.put(self.allocator, key, .{ .string = text_value });
    }

    pub fn number(self: *JsonObjectBuilder, key: []const u8, item: i64) Allocator.Error!void {
        try self.inner.put(self.allocator, key, .{ .integer = item });
    }

    pub fn unsigned(self: *JsonObjectBuilder, key: []const u8, item: u64) Allocator.Error!void {
        try self.inner.put(self.allocator, key, .{ .integer = ir.integerFromUnsigned(item) });
    }

    pub fn optUnsigned(self: *JsonObjectBuilder, key: []const u8, item: ?u64) Allocator.Error!void {
        if (item) |number_value| try self.inner.put(self.allocator, key, .{ .integer = ir.integerFromUnsigned(number_value) });
    }

    pub fn real(self: *JsonObjectBuilder, key: []const u8, item: f64) Allocator.Error!void {
        try self.inner.put(self.allocator, key, .{ .float = item });
    }

    pub fn optReal(self: *JsonObjectBuilder, key: []const u8, item: ?f64) Allocator.Error!void {
        if (item) |number_value| try self.inner.put(self.allocator, key, .{ .float = number_value });
    }

    pub fn boolean(self: *JsonObjectBuilder, key: []const u8, item: bool) Allocator.Error!void {
        try self.inner.put(self.allocator, key, .{ .bool = item });
    }

    pub fn nullField(self: *JsonObjectBuilder, key: []const u8) Allocator.Error!void {
        try self.inner.put(self.allocator, key, .null);
    }

    pub fn obj(self: *JsonObjectBuilder, key: []const u8, child: JsonObjectBuilder) Allocator.Error!void {
        try self.inner.put(self.allocator, key, child.value());
    }

    pub fn arr(self: *JsonObjectBuilder, key: []const u8, child: JsonArrayBuilder) Allocator.Error!void {
        try self.inner.put(self.allocator, key, child.value());
    }
};

/// 构造器：可读地拼装一个 JSON 数组。
pub const JsonArrayBuilder = struct {
    inner: Array,

    pub fn init(allocator: Allocator) JsonArrayBuilder {
        return .{ .inner = Array.init(allocator) };
    }

    pub fn value(self: *const JsonArrayBuilder) Value {
        return .{ .array = self.inner };
    }

    pub fn append(self: *JsonArrayBuilder, item: Value) Allocator.Error!void {
        try self.inner.append(item);
    }

    pub fn text(self: *JsonArrayBuilder, item: []const u8) Allocator.Error!void {
        try self.inner.append(.{ .string = item });
    }

    pub fn map(self: *JsonArrayBuilder, item: JsonObjectBuilder) Allocator.Error!void {
        try self.inner.append(item.value());
    }

    pub fn count(self: *const JsonArrayBuilder) usize {
        return self.inner.items.len;
    }
};

// ============================================================================
// 宽松读取器
// ============================================================================

/// 对象字段（键缺失时 null；键存在但为 JSON null 时返回 `.null`）。
pub fn field(value: Value, key: []const u8) ?Value {
    return switch (value) {
        .object => |object| object.get(key),
        else => null,
    };
}

/// 字段的字符串内容（类型不匹配时 null）。
pub fn textField(value: Value, key: []const u8) ?[]const u8 {
    const item = field(value, key) orelse return null;
    return text(item);
}

/// 值本身是字符串时返回它。
pub fn text(value: Value) ?[]const u8 {
    return switch (value) {
        .string => |string| string,
        else => null,
    };
}

/// 字段的整数内容（浮点截断、数字字符串解析；类型不匹配时 null）。
pub fn intField(value: Value, key: []const u8) ?i64 {
    const item = field(value, key) orelse return null;
    return integer(item);
}

pub fn integer(value: Value) ?i64 {
    return switch (value) {
        .integer => |number| number,
        // 浮点转换统一走 `ir.floatToInt`（isFinite + 范围检查）：敌意载荷的
        // `1e308` / `inf` 绝不进入 `@trunc` 的越界路径。
        .float => |number| ir.floatToInt(number),
        .number_string => |string| std.fmt.parseInt(i64, string, 10) catch null,
        else => null,
    };
}

/// 非负整数字段（负值钳到 0）。
pub fn uintField(value: Value, key: []const u8) ?u64 {
    const number = intField(value, key) orelse return null;
    return @intCast(@max(number, 0));
}

pub fn uint(value: Value) ?u64 {
    const number = integer(value) orelse return null;
    return @intCast(@max(number, 0));
}

/// 浮点字段（整数会提升）。
pub fn floatField(value: Value, key: []const u8) ?f64 {
    const item = field(value, key) orelse return null;
    return switch (item) {
        .float => |number| number,
        .integer => |number| @floatFromInt(number),
        .number_string => |string| std.fmt.parseFloat(f64, string) catch null,
        else => null,
    };
}

/// 布尔字段（类型不匹配时 null）。
pub fn boolField(value: Value, key: []const u8) ?bool {
    const item = field(value, key) orelse return null;
    return switch (item) {
        .bool => |flag| flag,
        else => null,
    };
}

/// 数组字段（类型不匹配时 null）。
pub fn arrayField(value: Value, key: []const u8) ?Array {
    const item = field(value, key) orelse return null;
    return switch (item) {
        .array => |list| list,
        else => null,
    };
}

/// 对象字段（类型不匹配时 null）。
pub fn objectField(value: Value, key: []const u8) ?ObjectMap {
    const item = field(value, key) orelse return null;
    return switch (item) {
        .object => |object| object,
        else => null,
    };
}

/// 值的数组内容（类型不匹配时 null）。
pub fn array(value: Value) ?Array {
    return switch (value) {
        .array => |list| list,
        else => null,
    };
}

/// 数组项；非数组时返回空切片（宽松遍历）。
pub fn items(value: Value) []const Value {
    return switch (value) {
        .array => |list| list.items,
        else => &.{},
    };
}

/// 复制字符串到 `allocator`。
pub fn dupe(allocator: Allocator, string: []const u8) Allocator.Error![]const u8 {
    return allocator.dupe(u8, string);
}

// ============================================================================
// 字段映射助手
// ============================================================================

/// 系统提示槽位（字符串或 `{"text": ...}` part 数组）→ IR 文本块。
///
/// 空字符串不产生块（既有 `OpenAI` / Responses 语义）；Claude 的 `system` 允许空字符串
/// 作为独立块，所以那条路径不用本助手。
pub fn decodeTextBlocks(allocator: Allocator, content: ?Value) Allocator.Error![]ir.TextBlock {
    const value = content orelse return &.{};
    switch (value) {
        .string => |string| {
            if (string.len == 0) return &.{};
            const owned_text = try dupe(allocator, string);
            errdefer allocator.free(owned_text);
            const blocks = try allocator.alloc(ir.TextBlock, 1);
            blocks[0] = .{ .text = owned_text };
            return blocks;
        },
        .array => |array_value| {
            var blocks = std.ArrayListUnmanaged(ir.TextBlock).empty;
            errdefer {
                for (blocks.items) |block| allocator.free(block.text);
                blocks.deinit(allocator);
            }

            for (array_value.items) |part| {
                const part_text = textField(part, "text") orelse continue;
                const owned_text = try dupe(allocator, part_text);
                errdefer allocator.free(owned_text);
                try blocks.append(allocator, .{ .text = owned_text });
            }

            return blocks.toOwnedSlice(allocator);
        },
        else => return &.{},
    }
}

/// 通用采样参数 + 格式私有 extras → [`ir.SamplingParams`]；全空时返回 null
/// （IR 用 null 表示 “请求没有设置采样参数”，区别于 “全用默认值”）。
pub fn samplingParams(
    temperature: ?f64,
    top_p: ?f64,
    max_tokens: ?u64,
    extra: ObjectMap,
) Allocator.Error!?ir.SamplingParams {
    if (temperature == null and top_p == null and max_tokens == null and extra.count() == 0) return null;
    return .{
        .temperature = temperature,
        .top_p = top_p,
        .max_tokens = max_tokens,
        .extra = extra,
    };
}

/// 把未建模的请求侧字段原样带回：显式客户端字段优先，不覆盖。
pub fn applyExtraFields(allocator: Allocator, out: *ObjectMap, request: *const ir.LlmRequest) Allocator.Error!void {
    try applyExtraMap(allocator, out, &request.extra);
}

/// 把一组未建模字段加入 `out`：已有键保留原值，只补缺失键。
pub fn applyExtraMap(allocator: Allocator, out: *ObjectMap, extra: *const ObjectMap) Allocator.Error!void {
    var iterator = extra.iterator();
    while (iterator.next()) |entry| {
        if (out.contains(entry.key_ptr.*)) continue;
        try ir.putDupeEntry(allocator, out, entry.key_ptr.*, entry.value_ptr.*);
    }
}

/// 把字符串数组塞进 `out[key]`（空数组时不写入）。
pub fn putTextArray(allocator: Allocator, out: *ObjectMap, key: []const u8, values: []const []const u8) Allocator.Error!void {
    if (values.len == 0) return;
    var list = JsonArrayBuilder.init(allocator);
    for (values) |item| try list.text(item);
    try out.put(allocator, key, list.value());
}

/// `[DONE]` / 空行等控制帧判定。
pub fn isControlFrame(trimmed: []const u8) bool {
    return trimmed.len == 0 or std.mem.eql(u8, trimmed, "[DONE]");
}

test "宽松读取器在类型不匹配时降级" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const parsed = try std.json.parseFromSliceLeaky(Value, allocator,
        \\{"s":"x","n":3,"f":1.5,"b":true,"a":[1,2],"o":{"k":1},"null":null,"bad":[]}
    , .{});
    try std.testing.expectEqualStrings("x", textField(parsed, "s").?);
    try std.testing.expectEqual(@as(i64, 3), intField(parsed, "n").?);
    try std.testing.expectEqual(@as(f64, 1.5), floatField(parsed, "f").?);
    try std.testing.expect(boolField(parsed, "b").?);
    try std.testing.expectEqual(@as(usize, 2), arrayField(parsed, "a").?.items.len);
    try std.testing.expect(textField(parsed, "n") == null);
    try std.testing.expect(intField(parsed, "s") == null);
    try std.testing.expect(field(parsed, "null") != null);
    try std.testing.expect(field(parsed, "missing") == null);
}

test "文本块接受字符串与 part 数组" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const string_form = try std.json.parseFromSliceLeaky(Value, allocator, "\"hello\"", .{});
    const blocks = try decodeTextBlocks(allocator, string_form);
    try std.testing.expectEqual(@as(usize, 1), blocks.len);
    try std.testing.expectEqualStrings("hello", blocks[0].text);

    const empty = try std.json.parseFromSliceLeaky(Value, allocator, "\"\"", .{});
    try std.testing.expectEqual(@as(usize, 0), (try decodeTextBlocks(allocator, empty)).len);

    const parts = try std.json.parseFromSliceLeaky(Value, allocator, "[{\"text\":\"a\"},{\"x\":1},{\"text\":\"b\"}]", .{});
    const part_blocks = try decodeTextBlocks(allocator, parts);
    try std.testing.expectEqual(@as(usize, 2), part_blocks.len);
    try std.testing.expectEqualStrings("b", part_blocks[1].text);
}

// 敌意数值必须降级，不能让 `@trunc` 在越界浮点上触发非法行为：
// `1e308` 是合法 f64 但远超 i64，`1e400` 在动态 JSON 里落成 number_string。
test "极端数值降级而非触发陷阱" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const parsed = try std.json.parseFromSliceLeaky(Value, allocator,
        \\{"big":1e308,"negative_big":-1e308,"huge":1e400,"negative":-42}
    , .{});
    try std.testing.expect(integer(field(parsed, "big").?) == null);
    try std.testing.expect(integer(field(parsed, "negative_big").?) == null);
    try std.testing.expect(integer(field(parsed, "huge").?) == null);

    // 负值仍是合法整数，`uint` 读取才钳到 0。
    try std.testing.expectEqual(@as(i64, -42), integer(field(parsed, "negative").?).?);
    try std.testing.expectEqual(@as(?u64, 0), uint(field(parsed, "negative").?));

    // 非有限浮点无法用 JSON 表达，只能来自构造值，同样要降级。
    try std.testing.expect(integer(.{ .float = std.math.inf(f64) }) == null);
    try std.testing.expect(integer(.{ .float = std.math.nan(f64) }) == null);
}

// `u64` → wire `i64` 必须饱和：`maxInt(u64)` 直接 `@intCast` 会崩溃。
test "无符号构建器饱和处理超大值" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var out = JsonObjectBuilder.init(allocator);
    try out.unsigned("huge", std.math.maxInt(u64));
    try out.unsigned("small", 5);
    const value = out.value();
    try std.testing.expectEqual(@as(i64, std.math.maxInt(i64)), intField(value, "huge").?);
    try std.testing.expectEqual(@as(i64, 5), intField(value, "small").?);
}
