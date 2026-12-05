//! 上游 usage / finish-reason 线上解析 —— 流式（[`scanner`]）与非流式（[`settle`]）两条
//! 路径的唯一归属。每个厂商键集只保留一个读取器，避免新方言只教给一条路径、另一条
//! 静默地继续报告“无 usage”。
//!
//! `protocol_bridge` 拥有方言转换（IR ↔ 厂商负载）；计量只从上游回复里读 usage 键，
//! 从不改写它们。
//!
//! 与 `gateway_protocol_bridge::gemini::gemini_finish_reason` 的名字重叠是刻意的：
//! bridge 的函数把原始 reason 映射为 `StopReason`，这里的函数从线上提取原始字符串。
//! 不要不小心把两者合并。
//!
//! ## Zig 侧的 serde_json 适配
//!
//! Rust 用 `serde_json::from_slice` / `Value::as_u64` 做宽松解析。Zig 侧没有 serde，
//! 由 [`parseJson`] 提供等价语义（见其文档），[`asU64`] 对齐 `Value::as_u64`。
//! 两者都放在这里，因为本文件就是“线上 JSON 的唯一读法”。

const std = @import("std");
const Allocator = std.mem.Allocator;

const scanner = @import("scanner.zig");
const TokenCounts = scanner.TokenCounts;

/// 解析完成的 JSON 文档：arena 拥有整棵树，`deinit` 一次性释放。
pub const ParsedJson = struct {
    arena: std.heap.ArenaAllocator,
    value: std.json.Value,

    pub fn deinit(self: *ParsedJson) void {
        self.arena.deinit();
    }
};

/// `serde_json::from_slice::<Value>` 的 Zig 适配物：单次树遍历、一次 arena 分配。
///
/// 对齐 serde_json 的可观察行为：
///
/// - 输入必须是**恰好一个** JSON 文档（尾随非空白 → 失败，与 `from_slice` 一致）；
/// - 整段必须是合法 UTF-8（RFC 8259 / serde 都要求）；
/// - 重复键取**最后一个**值（`serde_json::Value` 的 Map 语义）；
/// - 数字解析为 `integer`/`float`（`parse_numbers = true`）；超出 i64 的正整数保留
///   原文（[`asU64`] 仍能读出 u64 范围内的值，与 serde 的 u64 分支一致）。
///
/// 语法 / 编码 / 尾随数据 → `null`；OOM → `error.OutOfMemory`。调用方绝不能看到
/// 解析器的断言失败：上游可能发任何字节，宽松失败是本模块的契约。
pub fn parseJson(allocator: Allocator, bytes: []const u8) Allocator.Error!?ParsedJson {
    if (!std.unicode.utf8ValidateSlice(bytes)) return null;

    var arena = std.heap.ArenaAllocator.init(allocator);
    var keep = false;
    defer if (!keep) arena.deinit();
    const arena_allocator = arena.allocator();

    var json_scanner = std.json.Scanner.initCompleteInput(arena_allocator, bytes);
    const value = std.json.Value.jsonParse(arena_allocator, &json_scanner, .{
        .max_value_len = bytes.len,
        .parse_numbers = true,
        .duplicate_field_behavior = .use_last,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };

    // 显式要求文档结束：`parseFromSlice` 在这里用 assert，对任意上游字节不可接受。
    const token = json_scanner.next() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (token != .end_of_document) return null;

    keep = true;
    return .{ .arena = arena, .value = value };
}

/// 帧级 `finish_reason` 提取（与 [`tryExtractUsage`] 同样的宽松风格）：
/// `OpenAI` 流式末帧 `choices[0].finish_reason`（中间帧的 null 会被 `as_str` 自然
/// 过滤）、Claude 流式 `message_delta` 帧 `delta.stop_reason`；顶层 `stop_reason`
/// 覆盖非流式 Claude 形状。非 JSON / 缺字段 / 非字符串 / 空串 → null。
pub fn frameFinishReason(allocator: Allocator, data: []const u8) Allocator.Error!?[]u8 {
    var parsed = (try parseJson(allocator, data)) orelse return null;
    defer parsed.deinit();
    const value = parsed.value;
    const found = choiceFinishReason(value) orelse
        deltaStopReason(value) orelse
        geminiFinishReason(value) orelse
        topStopReason(value) orelse return null;
    return try allocator.dupe(u8, found);
}

/// Gemini `candidates[0].finishReason`（如 STOP / `MAX_TOKENS`）；非字符串 / 空串 → null。
pub fn geminiFinishReason(value: std.json.Value) ?[]const u8 {
    const candidates = objectField(value, "candidates") orelse return null;
    const first = arrayIndex(candidates, 0) orelse return null;
    return nonEmptyStr(objectField(first, "finishReason"));
}

/// 帧级 usage 提取（与 [`frameFinishReason`] 同样的宽松风格）：
///
/// - usage 对象在顶层（`OpenAI` / `DeepSeek` 末帧、Claude `message_delta`），或嵌在
///   `message.usage`（Claude `message_start`），或 Gemini 的 `usageMetadata`；
/// - 非 JSON / 无 usage 对象 / 全零 → null（全零说明该帧没有真实 usage，因此不产出
///   `{0,0,0}` 记录）。
pub fn tryExtractUsage(allocator: Allocator, data: []const u8) Allocator.Error!?TokenCounts {
    var parsed = (try parseJson(allocator, data)) orelse return null;
    defer parsed.deinit();
    const value = parsed.value;
    const usage = objectField(value, "usage") orelse
        (if (objectField(value, "message")) |message| objectField(message, "usage") else null) orelse
        objectField(value, "usageMetadata") orelse return null;
    const counts = countsFromUsage(usage);
    return if (counts.hasPrimaryUsage()) counts else null;
}

/// 把 `usage` 对象解析成计数：`OpenAI` 与 Claude 的 token 键集共存，**第一个出现的**
/// 值获胜；所有缓存位置都被识别（`prompt_tokens_details.cached_tokens` / 顶层
/// `cached_tokens` / `cache_read_input_tokens` / `cachedContentTokenCount`）。
///
/// completion 约定：厂商主计数器，**并入 Gemini 思考**。Gemini 的
/// `thoughtsTokenCount` 在 `candidatesTokenCount` 之外，而思考按输出价计费，故
/// `completion = candidates + thoughts`（与 new-api / sub2api 同规则）。`OpenAI` 的
/// `reasoning_tokens` 已经在 `completion_tokens` 之内，因此只作为明细暴露、绝不重复
/// 相加。缓存写入作为明细收集（`cache_write_tokens` /
/// `cache_creation_input_tokens`）；`price_of` 不消费它。流式与非流式共享。
pub fn countsFromUsage(usage: std.json.Value) TokenCounts {
    const candidates = fieldU64(usage, "candidatesTokenCount");
    const thoughts = fieldU64(usage, "thoughtsTokenCount");
    // 仅 Gemini 形状：思考在 candidatesTokenCount 之外但按输出计费。以
    // `candidatesTokenCount` 存在为前提，避免 OpenAI 形状里同样带 thoughts 字段时
    // 被重复相加。
    const completion: u64 = if (candidates != null and thoughts != null)
        candidates.? +| thoughts.?
    else
        firstU64(usage, &.{ "completion_tokens", "output_tokens", "candidatesTokenCount" });

    // 哪个主键提供了 `prompt` 决定缓存 token 是子集还是加项：`prompt_tokens`
    // （OpenAI Chat）与 `promptTokenCount`（Gemini）是总数；`input_tokens` 被 Claude
    // （不含缓存）与 OpenAI Responses（含缓存）共用，由 Claude 的缓存键消歧。
    const claude_cache_keys = hasField(usage, "cache_read_input_tokens") or
        hasField(usage, "cache_creation_input_tokens");
    const prompt_includes_cache = hasField(usage, "prompt_tokens") or
        hasField(usage, "promptTokenCount") or
        (hasField(usage, "input_tokens") and !claude_cache_keys);

    // 缓存读取：链式“第一个存在的键”，与 serde 的 or_else 形状一致 —— 某个键存在但
    // 不是数字时结果为 0，不会继续落到下一个键（这是 Rust 原实现的细微语义）。
    const cached_value: ?std.json.Value = cached: {
        if (objectField(usage, "prompt_tokens_details")) |details| {
            if (objectField(details, "cached_tokens")) |value| break :cached value;
        }
        // OpenAI Responses 把缓存明细嵌在 input_tokens_details 下。
        if (objectField(usage, "input_tokens_details")) |details| {
            if (objectField(details, "cached_tokens")) |value| break :cached value;
        }
        if (objectField(usage, "cached_tokens")) |value| break :cached value;
        if (objectField(usage, "cache_read_input_tokens")) |value| break :cached value;
        if (objectField(usage, "cachedContentTokenCount")) |value| break :cached value;
        break :cached null;
    };
    const cached: u64 = if (cached_value) |value| asU64(value) orelse 0 else 0;

    // 缓存写入只是诊断明细，不改变 prompt/completion 的主计数。
    const cache_creation_value: ?std.json.Value = cache_creation: {
        if (objectField(usage, "cache_creation_input_tokens")) |value| break :cache_creation value;
        if (objectField(usage, "prompt_tokens_details")) |details| {
            if (objectField(details, "cache_write_tokens")) |value| break :cache_creation value;
        }
        break :cache_creation null;
    };
    const cache_creation: u64 = if (cache_creation_value) |value| asU64(value) orelse 0 else 0;

    // 推理字段取各形状的最大值，但仍只作为 completion 的子集暴露。
    var reasoning = detailU64(usage, "completion_tokens_details", "reasoning_tokens");
    reasoning = @max(reasoning, detailU64(usage, "output_tokens_details", "reasoning_tokens"));
    reasoning = @max(reasoning, fieldU64(usage, "thoughtsTokenCount") orelse 0);
    reasoning = @max(reasoning, fieldU64(usage, "reasoning_tokens") orelse 0);

    return .{
        .prompt = firstU64(usage, &.{ "prompt_tokens", "input_tokens", "promptTokenCount" }),
        .completion = completion,
        .cached = cached,
        .cache_creation = cache_creation,
        .prompt_includes_cache = prompt_includes_cache,
        .reasoning = reasoning,
    };
}

/// `choices[0].finish_reason`（`OpenAI` 形状）；非字符串 / 空串 → null。
pub fn choiceFinishReason(value: std.json.Value) ?[]const u8 {
    const choices = objectField(value, "choices") orelse return null;
    const first = arrayIndex(choices, 0) orelse return null;
    return nonEmptyStr(objectField(first, "finish_reason"));
}

/// `delta.stop_reason`（Claude 流式 `message_delta` 形状）；非字符串 / 空串 → null。
pub fn deltaStopReason(value: std.json.Value) ?[]const u8 {
    const delta = objectField(value, "delta") orelse return null;
    return nonEmptyStr(objectField(delta, "stop_reason"));
}

/// 顶层 `stop_reason`（Claude 非流式形状）；非字符串 / 空串 → null。
pub fn topStopReason(value: std.json.Value) ?[]const u8 {
    return nonEmptyStr(objectField(value, "stop_reason"));
}

/// 从**非流式**响应体（完整 JSON）提取上游 stop reason。
///
/// 支持两种形状：`OpenAI` `choices[0].finish_reason`（stop/length/content_filter/
/// tool_calls）与 Claude 顶层 `stop_reason`（end_turn/max_tokens/stop_sequence）。
/// 值逐字透传、不做跨提供方归一化（离线拟合按值本身分桶）。宽松度与
/// [`extractUsage`] 一致：非 JSON、缺字段、非字符串、空串 → null，让调用方存 NULL
/// 而不是伪造值。
///
/// 返回的字符串归调用方所有（Rust `Option<String>` 的对应物）。
pub fn extractFinishReason(allocator: Allocator, body: []const u8) Allocator.Error!?[]u8 {
    var parsed = (try parseJson(allocator, body)) orelse return null;
    defer parsed.deinit();
    const value = parsed.value;
    const found = choiceFinishReason(value) orelse
        geminiFinishReason(value) orelse
        topStopReason(value) orelse return null;
    return try allocator.dupe(u8, found);
}

/// 从**非流式**响应体（完整 JSON）解析 usage 计数。
///
/// 支持两种形状：`OpenAI`（`prompt_tokens`/`completion_tokens`，缓存位于
/// `prompt_tokens_details.cached_tokens` 或顶层 `cached_tokens`）与 Claude
/// （`input_tokens`/`output_tokens`，缓存在 `cache_read_input_tokens`）。非 JSON、
/// 缺 `usage` 字段、或全零 → null，让调用方回退到估算。
pub fn extractUsage(allocator: Allocator, body: []const u8) Allocator.Error!?TokenCounts {
    var parsed = (try parseJson(allocator, body)) orelse return null;
    defer parsed.deinit();
    const value = parsed.value;
    // OpenAI/Claude 把 usage 嵌在 `usage` 下；Gemini 用 `usageMetadata`。
    const usage = objectField(value, "usage") orelse objectField(value, "usageMetadata") orelse return null;
    const counts = countsFromUsage(usage);
    // 没有主计数器 = 上游没给真实 usage（全零或仅明细）；视为缺失，让调用方的估算
    // 回退生效。与流式路径 `finish()` 同规则。
    return if (counts.hasPrimaryUsage()) counts else null;
}

// ============================================================================
// JSON 读取辅助 —— serde_json::Value 访问器的对应物
// ============================================================================

/// `value.get(key)`：对象取字段，其他类型 → null。
fn objectField(value: std.json.Value, key: []const u8) ?std.json.Value {
    return switch (value) {
        .object => |object| object.get(key),
        else => null,
    };
}

/// `value.get(index)` 的数组分支：越界 / 非数组 → null。
fn arrayIndex(value: std.json.Value, index: usize) ?std.json.Value {
    return switch (value) {
        .array => |array| if (index < array.items.len) array.items[index] else null,
        else => null,
    };
}

/// `value.get(key).is_some()`：键存在即真（哪怕值是 null）。
fn hasField(value: std.json.Value, key: []const u8) bool {
    return switch (value) {
        .object => |object| object.contains(key),
        else => false,
    };
}

/// `serde_json::Value::as_u64` 的对应物。
///
/// serde_json 只把非负整数表示为 u64；浮点表示（含 `1e2`）与负数 → None。Zig 的
/// `Value` 在 i64 溢出时保留 `number_string`，serde 则升级为 f64 —— 对 u64 范围内的
/// 整数两者都给出 `Some`，超出范围都给出 `None`（parseInt 失败）。
fn asU64(value: std.json.Value) ?u64 {
    return switch (value) {
        .integer => |integer| if (integer >= 0) @intCast(integer) else null,
        .number_string => |text| std.fmt.parseInt(u64, text, 10) catch null,
        else => null,
    };
}

/// 字段存在且为 u64 → 值。
fn fieldU64(value: std.json.Value, key: []const u8) ?u64 {
    const inner = objectField(value, key) orelse return null;
    return asU64(inner);
}

/// 嵌套明细字段（`group.key`）的 u64；缺失 / 非数字 → 0。
fn detailU64(value: std.json.Value, group: []const u8, key: []const u8) u64 {
    const inner = objectField(value, group) orelse return 0;
    return fieldU64(inner, key) orelse 0;
}

/// 键集里**第一个存在且为 u64** 的值；都没有 → 0（`find_map` 语义）。
fn firstU64(value: std.json.Value, keys: []const []const u8) u64 {
    for (keys) |key| {
        if (fieldU64(value, key)) |count| return count;
    }
    return 0;
}

/// JSON 字符串查找：非字符串或空串一律视为缺失。
fn nonEmptyStr(value: ?std.json.Value) ?[]const u8 {
    const inner = value orelse return null;
    return switch (inner) {
        .string => |text| if (text.len == 0) null else text,
        else => null,
    };
}

const __colocated_test_namespace = @This();

// ---- 来自 metering/tests/settle_group.zig 的就地测试 ----
const test_metering_tests_settle_group = struct {
    // settle / sink 测试 —— 组感知的计价链，以及落结算产物的通道
    // （`tests/settle_group.rs` 的逐项平移）。
    //
    // 覆盖三种行为：
    // 1. `settleEvent` 把 `group` 透传给 `PriceTable.lookup` 并把 `group_ratio` 乘进
    //    成本（库层证据：此前断开的组倍率链确实接通了）；
    // 2. 未知模型使用默认免费价，但仍产出事件（下界语义）；
    // 3. `SettleSink` 可由应用侧的内存 mock 实现并收到事件。

    const std_ct = @import("std");

    const gateway_core = @import("gateway_core");

    const metering = @import("root.zig");

    const UsageEvent = gateway_core.records.UsageEvent;

    const ModelPrice = metering.pricing.ModelPrice;

    /// 假价格表：同一模型按组返回不同价格 —— 证明 group 真的到达 lookup。
    const GroupTable = struct {
        pub fn lookup(_: *const GroupTable, model: []const u8, group: []const u8) ?ModelPrice {
            if (std_ct.mem.eql(u8, model, "gpt-4o")) {
                if (std_ct.mem.eql(u8, group, "vip")) {
                    return .{ .input = 30.0, .output = 60.0, .cache = 0.0, .group_multiplier = 1.0 };
                }
                return .{ .input = 15.0, .output = 60.0, .cache = 0.0, .group_multiplier = 1.0 };
            }
            return null;
        }
    };

    fn hold(gpa: std_ct.mem.Allocator) !metering.Hold {
        return metering.Hold.init(gpa, 0, 0, "u1", "t1");
    }

    /// 内存 sink mock（与应用侧实现同形状）：可以收集结算产物。
    const VecSink = struct {
        allocator: std_ct.mem.Allocator,
        events: std_ct.ArrayList(UsageEvent) = .empty,

        pub fn submit(self: *VecSink, event: *const UsageEvent) void {
            const owned = event.dupe(self.allocator) catch @panic("vec sink: out of memory");
            self.events.append(self.allocator, owned) catch @panic("vec sink: out of memory");
        }

        fn deinit(self: *VecSink) void {
            for (self.events.items) |*event| event.deinit(self.allocator);
            self.events.deinit(self.allocator);
        }

        fn sink(self: *VecSink) metering.SettleSink {
            return metering.SettleSink.from(VecSink, self);
        }
    };

    // 非流式响应体的 usage 提取：`OpenAI` / Claude 两种形状；缺失或全零回退为 null。
    test "提取 OpenAI、Claude 及缺失响应的 `usage`" {
        const gpa = std_ct.testing.allocator;

        // OpenAI：prompt/completion + details.cached_tokens
        const openai = "{\"choices\":[],\"usage\":{\"prompt_tokens\":11,\"completion_tokens\":7,\"prompt_tokens_details\":{\"cached_tokens\":3}}}";
        const openai_counts = (try metering.extractUsage(gpa, openai)).?;
        try std_ct.testing.expectEqual(@as(u64, 11), openai_counts.prompt);
        try std_ct.testing.expectEqual(@as(u64, 7), openai_counts.completion);
        try std_ct.testing.expectEqual(@as(u64, 3), openai_counts.cached);

        // Claude：input/output_tokens + cache_read_input_tokens
        const claude = "{\"usage\":{\"input_tokens\":5,\"output_tokens\":9,\"cache_read_input_tokens\":2}}";
        const claude_counts = (try metering.extractUsage(gpa, claude)).?;
        try std_ct.testing.expectEqual(@as(u64, 5), claude_counts.prompt);
        try std_ct.testing.expectEqual(@as(u64, 9), claude_counts.completion);
        try std_ct.testing.expectEqual(@as(u64, 2), claude_counts.cached);

        // 缺 usage / 非 JSON / 全零 → null，调用方回退到估算。
        try std_ct.testing.expectEqual(@as(?TokenCounts, null), try metering.extractUsage(gpa, "{}"));
        try std_ct.testing.expectEqual(@as(?TokenCounts, null), try metering.extractUsage(gpa, "not json"));
        try std_ct.testing.expectEqual(
            @as(?TokenCounts, null),
            try metering.extractUsage(gpa, "{\"usage\":{\"prompt_tokens\":0,\"completion_tokens\":0}}"),
        );
    }

    // 非流式响应的 finish-reason 提取：`OpenAI` 的 `choices[0].finish_reason` /
    // Claude 顶层 `stop_reason`；缺失、非字符串、空串或非法 JSON → null（绝不伪造）。
    test "按不同响应形状提取 `finish_reason` 并处理缺失值" {
        const gpa = std_ct.testing.allocator;

        const openai = "{\"choices\":[{\"finish_reason\":\"stop\"}],\"usage\":{}}";
        const openai_reason = (try metering.extractFinishReason(gpa, openai)).?;
        defer gpa.free(openai_reason);
        try std_ct.testing.expectEqualStrings("stop", openai_reason);

        const claude = "{\"stop_reason\":\"max_tokens\"}";
        const claude_reason = (try metering.extractFinishReason(gpa, claude)).?;
        defer gpa.free(claude_reason);
        try std_ct.testing.expectEqualStrings("max_tokens", claude_reason);

        try std_ct.testing.expectEqual(@as(?[]u8, null), try metering.extractFinishReason(gpa, "{}"));
        try std_ct.testing.expectEqual(
            @as(?[]u8, null),
            try metering.extractFinishReason(gpa, "{\"choices\":[{\"finish_reason\":null}]}"),
        );
        try std_ct.testing.expectEqual(
            @as(?[]u8, null),
            try metering.extractFinishReason(gpa, "{\"choices\":[{\"finish_reason\":42}]}"),
        );
        try std_ct.testing.expectEqual(
            @as(?[]u8, null),
            try metering.extractFinishReason(gpa, "{\"choices\":[{\"finish_reason\":\"\"}]}"),
        );
        try std_ct.testing.expectEqual(@as(?[]u8, null), try metering.extractFinishReason(gpa, "not json"));
    }

    // 只有明细的 usage 是畸形（cache/reasoning 是主计数器的子集），所以非流式路径
    // 必须回退到估算，而不是记录仅含缓存信息的行 —— 与流式 `finish()` 同规则。
    test "拒绝仅有明细的 `usage`" {
        const gpa = std_ct.testing.allocator;
        const body = "{\"usage\":{\"cached_tokens\":80,\"cache_creation_input_tokens\":20,\"reasoning_tokens\":5}}";
        try std_ct.testing.expectEqual(@as(?TokenCounts, null), try metering.extractUsage(gpa, body));
    }
};
test {
    std.testing.refAllDecls(test_metering_tests_settle_group);
}

// ---- 来自 metering/tests/usage_shapes.zig 的就地测试 ----
const test_metering_tests_usage_shapes = struct {
    // `countsFromUsage` 的厂商形状测试：哪个计数器携带 prompt，以及缓存 token 是否
    // 已包含在其中。这个标志决定 `priceOf` 是把它们从输入计费里扣掉（OpenAI/Gemini），
    // 还是在已不含缓存的 prompt 之上加价（Claude）。

    const std_ct = @import("std");

    const metering = @import("root.zig");

    fn scan(frame: []const u8) !metering.scanner.TokenCounts {
        var scanner_ct = metering.StreamScanner.init(std_ct.testing.allocator);
        defer scanner_ct.deinit();
        try scanner_ct.push(frame);
        return scanner_ct.finish(0).counts;
    }

    test "Claude `input_tokens` 不含缓存" {
        const counts = try scan(
            "data: {\"usage\":{\"input_tokens\":10,\"output_tokens\":3," ++
                "\"cache_read_input_tokens\":4,\"cache_creation_input_tokens\":6}}\n\n",
        );
        try std_ct.testing.expectEqual(@as(u64, 10), counts.prompt);
        try std_ct.testing.expectEqual(@as(u64, 4), counts.cached);
        try std_ct.testing.expect(!counts.prompt_includes_cache);
    }

    test "Responses `input_tokens` 包含缓存" {
        const counts = try scan(
            "data: {\"usage\":{\"input_tokens\":10," ++
                "\"input_tokens_details\":{\"cached_tokens\":4},\"output_tokens\":3}}\n\n",
        );
        try std_ct.testing.expectEqual(@as(u64, 10), counts.prompt);
        try std_ct.testing.expectEqual(@as(u64, 4), counts.cached);
        try std_ct.testing.expect(counts.prompt_includes_cache);
    }

    test "OpenAI Chat `prompt_tokens` 包含缓存" {
        const counts = try scan(
            "data: {\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":3," ++
                "\"prompt_tokens_details\":{\"cached_tokens\":4}}}\n\n",
        );
        try std_ct.testing.expect(counts.prompt_includes_cache);
        try std_ct.testing.expectEqual(@as(u64, 4), counts.cached);
    }

    // 边界：serde_json 把 `18446744073709551615` 解析成 u64，`as_u64` 给出 u64::MAX。
    // Zig 侧该值落在 `number_string`，`usage.asU64` 必须同样读出（token 边界不缩水）。
    test "`usage` 接受完整 `u64` 范围的 `prompt_tokens`" {
        const counts = try scan(
            "data: {\"usage\":{\"prompt_tokens\":18446744073709551615,\"completion_tokens\":1}}\n\n",
        );
        try std_ct.testing.expectEqual(std_ct.math.maxInt(u64), counts.prompt);
        try std_ct.testing.expectEqual(@as(u64, 1), counts.completion);
    }
};
test {
    std.testing.refAllDecls(test_metering_tests_usage_shapes);
}
