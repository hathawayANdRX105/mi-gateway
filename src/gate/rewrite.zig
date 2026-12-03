//! P4 通道级请求体重写：inject 补默认值，drop 删字段。
//!
//! 对齐 api-hub `_inject_body`（:257-287）的语义：**客户端显式发送的字段优先；
//! 注入只补默认值**；`drop_fields` 列出通道不支持的字段，它们在注入**之后**被
//! 删除 —— 因此同时出现在 `fields` 与 `drop_fields` 的键最终被删除，drop 绝不会
//! 复活通道不支持的键。
//!
//! 本模块只提供纯重写步骤：给定 body 与 [`InjectSpec`]，[`rewriteBody`] 返回适配后
//! 的 body。配置面（通道的 `inject` / `drop_fields` 设置）与调用点（从选中通道取
//! spec、转发前应用）属于契约 / 应用侧，另行落地。这里不碰网络，所以重写失败不可能
//! 变成 500。

const std = @import("std");
const Allocator = std.mem.Allocator;

/// 通道级请求体重写规格（纯数据，随候选一起传递）。
///
/// Rust 侧 `fields` 是 `HashMap<String, serde_json::Value>`；Zig 侧以原始 JSON 文本
/// 保存注入值（`Field.json`），重写时解析进同一次解析的 arena —— 语义一致，且调用
/// 点不需要构造 `std.json.Value`（其字符串生命周期绑定在解析文档上）。
pub const InjectSpec = struct {
    /// 注入字段：只补客户端没有显式发送的键（客户端值永远优先）。
    fields: []const Field = &.{},
    /// 通道不支持的字段名；注入之后、发送之前删除。
    drop_fields: []const []const u8 = &.{},

    pub const Field = struct {
        key: []const u8,
        /// 该字段的 JSON 文本（如 `0.7`、`{"a":1}`）。
        json: []const u8,
    };
};

/// 把 [`InjectSpec`] 应用到上游请求体。
///
/// 尽力而为的通道适配：非 JSON 对象 body（空 body、坏 JSON、数组、标量）逐字节原样
/// 返回 —— 不可解析的请求体绝不能变成 500。
///
/// 对 JSON 对象：客户端没有显式发送的 [`InjectSpec.fields`] 条目会被注入（客户端值
/// 永远优先），随后删除 [`InjectSpec.drop_fields`] 里的每个名字 —— drop 在 inject
/// 之后，因此同时出现在两个列表里的键最终被删除。对象重新序列化为合法 JSON，未触及
/// 的字段保持原值。重序列化保留插入顺序（Zig `ObjectMap` 是 `StringArrayHashMap`；
/// Rust 侧 `serde_json::Map` 按键排序），所以只有非对象 body 保证与输入逐字节相等。
///
/// 返回的切片由 `allocator` 拥有；调用方负责释放。
pub fn rewriteBody(allocator: Allocator, body: []const u8, spec: *const InjectSpec) Allocator.Error![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_allocator = arena.allocator();

    const value = std.json.parseFromSliceLeaky(std.json.Value, arena_allocator, body, .{}) catch
        return allocator.dupe(u8, body);
    var map = switch (value) {
        .object => |inner| inner,
        else => return allocator.dupe(u8, body),
    };

    // 先注入：已存在的键不覆盖，因此客户端值保留，只有缺失的键拿到通道默认值。
    for (spec.fields) |field| {
        if (map.getPtr(field.key) != null) continue;
        const injected = std.json.parseFromSliceLeaky(std.json.Value, arena_allocator, field.json, .{}) catch continue;
        map.put(arena_allocator, field.key, injected) catch return allocator.dupe(u8, body);
    }

    // 后删除：通道不支持的字段在注入之后移除，所以同时出现在两个列表里的键最终被
    // 删除，即使它刚被注入。
    for (spec.drop_fields) |key| _ = map.swapRemove(key);

    return std.json.Stringify.valueAlloc(allocator, std.json.Value{ .object = map }, .{}) catch
        return allocator.dupe(u8, body);
}

const __colocated_test_namespace = @This();

// ---- 同文件测试，来源于 gate/tests/rewrite_body.zig ----
const test_gate_tests_rewrite_body = struct {
    // `gateway_gate` 的 `rewrite_body` 集成测试 —— 通道级 body inject/drop。
    //
    // 目的：钉住 [`rewriteBody`] 已实现的语义 —— 只在客户端没有显式发送的键上注入默认
    // 值，随后删除 `drop_fields`，非 JSON 对象 body 逐字节透传。
    //
    // （`tests/rewrite_body.rs` 的逐项平移。）

    const std_ct = @import("std");

    const gate = @import("root.zig");

    // 从 `(key, JSON 文本)` 注入对与 drop 字段名构造 [`InjectSpec`]。
    fn spec(
        fields: []const InjectSpec.Field,
        drop_fields: []const []const u8,
    ) InjectSpec {
        return .{ .fields = fields, .drop_fields = drop_fields };
    }

    // 用 `spec` 重写 `body`，解析结果并与 `expected_json` 深度比较。
    fn expectRewritten(
        body: []const u8,
        inject: InjectSpec,
        expected_json: []const u8,
    ) !void {
        const allocator = std_ct.testing.allocator;
        const out = try gate.rewriteBody(allocator, body, &inject);
        defer allocator.free(out);

        var got = try std_ct.json.parseFromSlice(std_ct.json.Value, allocator, out, .{});
        defer got.deinit();
        var expected = try std_ct.json.parseFromSlice(std_ct.json.Value, allocator, expected_json, .{});
        defer expected.deinit();

        try std_ct.testing.expect(jsonEqual(got.value, expected.value));
    }

    fn jsonEqual(a: std_ct.json.Value, b: std_ct.json.Value) bool {
        if (std_ct.meta.activeTag(a) != std_ct.meta.activeTag(b)) return false;
        return switch (a) {
            .null => true,
            .bool => |value| value == b.bool,
            .integer => |value| value == b.integer,
            .float => |value| value == b.float,
            .number_string => |value| std_ct.mem.eql(u8, value, b.number_string),
            .string => |value| std_ct.mem.eql(u8, value, b.string),
            .array => |items| blk: {
                if (items.items.len != b.array.items.len) break :blk false;
                for (items.items, b.array.items) |left, right| {
                    if (!jsonEqual(left, right)) break :blk false;
                }
                break :blk true;
            },
            .object => |object| blk: {
                if (object.count() != b.object.count()) break :blk false;
                var iterator = object.iterator();
                while (iterator.next()) |entry| {
                    const other = b.object.get(entry.key_ptr.*) orelse break :blk false;
                    if (!jsonEqual(entry.value_ptr.*, other)) break :blk false;
                }
                break :blk true;
            },
        };
    }

    // 1. 缺失键被注入；客户端发送的键优先（客户端值永不被覆盖）。
    test "缺失字段注入默认值且客户端值优先" {
        // 场景：客户端发送 model + temperature；通道 spec 默认 temperature 并补 max_tokens。
        // 期望：客户端 temperature（0.8）胜过默认（0.7），max_tokens 被填充，model 原样。
        const inject = spec(
            &.{
                .{ .key = "temperature", .json = "0.7" },
                .{ .key = "max_tokens", .json = "1024" },
            },
            &.{},
        );
        try expectRewritten(
            "{\"model\": \"gpt-4\", \"temperature\": 0.8}",
            inject,
            "{\"model\": \"gpt-4\", \"temperature\": 0.8, \"max_tokens\": 1024}",
        );
    }

    // 2. `drop_fields` 条目被删除；不存在的 drop 名字被忽略。
    test "删除 drop_fields 指定字段" {
        // 场景：body 带 a、b、c；spec 删除 b 以及一个不存在的名字。
        // 期望：b 消失，a / c 保留，未知 drop 名无副作用。
        const inject = spec(&.{}, &.{ "b", "nonexistent" });
        try expectRewritten("{\"a\": 1, \"b\": 2, \"c\": 3}", inject, "{\"a\": 1, \"c\": 3}");
    }

    // 3. 非 JSON 对象 body 逐字节透传，即使有生效的 spec。
    test "非 JSON 对象 body 逐字节透传" {
        // 场景：空 body、坏 JSON、数组、标量、JSON 字符串、null、空白 —— 都不是 JSON 对象。
        // 期望：每个输入原样返回，逐字节相等 —— 尽力而为的适配绝不把不可解析 body 变成 500。
        const inject = spec(&.{.{ .key = "temperature", .json = "0.7" }}, &.{});
        const bodies = [_][]const u8{
            "",
            "{unclosed",
            "[1, 2, 3]",
            "42",
            "\"hello\"",
            "null",
            "   ",
        };
        for (bodies) |body| {
            const out = try gate.rewriteBody(std_ct.testing.allocator, body, &inject);
            defer std_ct.testing.allocator.free(out);
            try std_ct.testing.expectEqualSlices(u8, body, out);
        }
    }

    // 4. 同时出现在 `fields` 与 `drop_fields` 的键遵循文档顺序（先注入后删除 → 删除），
    //    无论客户端是否发送过它。
    test "同键同时出现在 fields 和 drop_fields 时优先删除" {
        // 文档顺序：注入先于 `drop_fields` 删除（drop 最后执行）。
        // 期望：两种情况该键都被移除。
        const inject = spec(&.{.{ .key = "timeout", .json = "30" }}, &.{"timeout"});

        // 客户端没发该键：先用默认值注入，然后删除。
        try expectRewritten("{}", inject, "{}");

        // 客户端发了该键：客户端值胜出注入，随后 drop 仍将其删除。
        try expectRewritten("{\"timeout\": 5}", inject, "{}");
    }

    // 5. 嵌套对象值可注入；客户端发送的嵌套对象保持原样。
    test "缺失时注入嵌套对象且客户端值优先" {
        // 场景：通道默认整个嵌套 `config` 对象；客户端可整体覆盖。
        // 期望：缺失时注入 `config`；客户端发送的 `config` 原样保留。
        const fallback_config = "{\"temperature\": 0.7, \"max_tokens\": 1024}";

        // 注入情形。
        try expectRewritten(
            "{\"model\": \"gpt-4\"}",
            spec(&.{.{ .key = "config", .json = fallback_config }}, &.{}),
            "{\"model\": \"gpt-4\", \"config\": {\"temperature\": 0.7, \"max_tokens\": 1024}}",
        );

        // 客户端情形：客户端自己的对象胜出。
        try expectRewritten(
            "{\"config\": {\"temperature\": 0.9}}",
            spec(&.{.{ .key = "config", .json = fallback_config }}, &.{}),
            "{\"config\": {\"temperature\": 0.9}}",
        );
    }
};
test {
    std.testing.refAllDecls(test_gate_tests_rewrite_body);
}
