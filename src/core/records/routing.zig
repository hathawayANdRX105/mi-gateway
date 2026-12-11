//! 路由记录 —— 用户组与派发单元。
//!
//! `RouteUnitRecord` 是内存派发单元（从不持久化）：快照加载器把渠道与 key、
//! 模型展开成每个 (渠道, key, 上游模型) 三元组；保持 one-api abilities 的
//! “渠道变化即重建索引” 语义，但重建发生在内存里。渠道的分组成员归属已退役：
//! 分组只由 `RouteUnitRecord.group`（unit 级）与 `GroupRecord`（倍率语义）承载；
//! 两者都不再从目录 groups 段解析，渠道不携带组成员。

const std = @import("std");
const records = @import("../records.zig");
const Allocator = std.mem.Allocator;

/// 用户组：携带费率倍率与可见模型。
pub const GroupRecord = struct {
    meta: records.SyncMeta,
    id: []const u8,
    display_name: []const u8,
    /// 该组计费时应用的全局倍率（对应 new-api 的 group ratio）。
    rate_multiplier: f64,
    /// 该组可访问的公共模型别名白名单；空 = 全部可见。
    allowed_models: []const []const u8,

    pub fn deinit(self: *const GroupRecord, allocator: Allocator) void {
        self.meta.deinit(allocator);
        records.free(allocator, self.id);
        records.free(allocator, self.display_name);
        records.freeList(allocator, self.allowed_models);
    }

    pub fn deepDupe(self: GroupRecord, allocator: Allocator) Allocator.Error!GroupRecord {
        var out = GroupRecord{
            .meta = try self.meta.deepDupe(allocator),
            .id = "",
            .display_name = "",
            .rate_multiplier = self.rate_multiplier,
            .allowed_models = &.{},
        };
        errdefer out.deinit(allocator);

        out.id = try records.dupe(allocator, self.id);
        out.display_name = try records.dupe(allocator, self.display_name);
        out.allowed_models = try records.dupeList(allocator, self.allowed_models);

        return out;
    }

    pub fn fromJson(allocator: Allocator, text: []const u8) Allocator.Error!records.ParseOutcome(GroupRecord) {
        var document = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch |err| {
            return records.failOutcome(GroupRecord, allocator, "invalid group record: {s}", .{@errorName(err)});
        };
        defer document.deinit();

        return fromJsonValue(allocator, document.value);
    }

    pub fn fromJsonValue(allocator: Allocator, value: std.json.Value) Allocator.Error!records.ParseOutcome(GroupRecord) {
        const object = switch (value) {
            .object => |inner| inner,
            else => return records.failOutcome(GroupRecord, allocator, "group: expected a JSON object", .{}),
        };

        const meta_outcome = try records.SyncMeta.fromJsonValue(allocator, object.get("meta") orelse
            return records.failOutcome(GroupRecord, allocator, "field `meta`: missing", .{}));
        const meta = switch (meta_outcome) {
            .value => |inner| inner,
            .failure => |failure| return .{ .failure = failure },
        };

        var out = GroupRecord{
            .meta = meta,
            .id = "",
            .display_name = "",
            .rate_multiplier = 0.0,
            .allowed_models = &.{},
        };
        var committed = false;
        defer if (!committed) out.deinit(allocator);

        out.rate_multiplier = records.jsonGetFloat(object, "rateMultiplier") orelse
            return records.failOutcome(GroupRecord, allocator, "field `rateMultiplier`: expected a number", .{});

        out.id = try records.dupe(allocator, records.jsonGetString(object, "id") orelse
            return records.failOutcome(GroupRecord, allocator, "field `id`: expected a string", .{}));
        out.display_name = try records.dupe(allocator, records.jsonGetString(object, "displayName") orelse
            return records.failOutcome(GroupRecord, allocator, "field `displayName`: expected a string", .{}));
        if (records.jsonGetArray(object, "allowedModels")) |items| {
            out.allowed_models = switch (try parseModelList(allocator, items)) {
                .value => |parsed| parsed,
                .failure => |failure| return .{ .failure = failure },
            };
        }

        committed = true;

        return .{ .value = out };
    }

    pub fn toJson(self: *const GroupRecord, allocator: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try jw.beginObject();
        try jw.objectField("meta");
        try self.meta.toJson(&jw);
        try jw.objectField("id");
        try jw.write(self.id);
        try jw.objectField("displayName");
        try jw.write(self.display_name);
        try jw.objectField("rateMultiplier");
        try jw.write(self.rate_multiplier);
        try jw.objectField("allowedModels");
        try records.writeStringList(&jw, self.allowed_models);
        try jw.endObject();

        return allocator.dupe(u8, out.written());
    }
};

fn parseModelList(allocator: Allocator, array: std.json.Array) Allocator.Error!records.ParseOutcome([]const []const u8) {
    var items: std.ArrayListUnmanaged([]const u8) = .empty;
    var committed = false;
    defer if (!committed) {
        for (items.items) |item| records.free(allocator, item);
        items.deinit(allocator);
    };

    for (array.items) |item| {
        const text = switch (item) {
            .string => |inner| inner,
            else => return records.failOutcome([]const []const u8, allocator, "field `allowedModels`: expected strings", .{}),
        };
        const owned = try records.dupe(allocator, text);
        errdefer records.free(allocator, owned);
        try items.append(allocator, owned);
    }

    const slice = try items.toOwnedSlice(allocator);
    committed = true;

    return .{ .value = slice };
}

/// 路由派发单元 —— 派发状态机里最小的选择对象。
///
/// 把 new-api “一张大渠道表混着多个模型和 key” 的问题拆开：显式的
/// (渠道, key, 上游模型) 三元组，公共别名 → 上游名称的映射也放在这里。
pub const RouteUnitRecord = struct {
    meta: records.SyncMeta,
    group: []const u8,
    /// 客户端请求的模型名（公共别名），例如 "gpt-4o"。
    public_model: []const u8,
    /// 指向 `ChannelRecord::meta.key`。
    channel_key: []const u8,
    /// `ChannelRecord.keys` 的下标。
    key_index: u32,
    /// 实际发往上游的模型名，例如 "gpt-4o-2024-08-06"。
    upstream_model: []const u8,
    /// 线上层策略标签，空值对应旧目录。业务枚举由 dispatch 在消费边界解析。
    layer_strategy: []const u8 = "",
    /// 线上选择器标签，null 对应进程配置。可用策略集合由 dispatch 拥有。
    selector: ?[]const u8 = null,
    priority: i64 = 0,
    context_window: u64 = 0,
    weight: u32,
    status: u8,

    pub fn deinit(self: *const RouteUnitRecord, allocator: Allocator) void {
        self.meta.deinit(allocator);
        records.free(allocator, self.group);
        records.free(allocator, self.public_model);
        records.free(allocator, self.channel_key);
        records.free(allocator, self.upstream_model);
        records.free(allocator, self.layer_strategy);
        records.freeOpt(allocator, self.selector);
    }

    pub fn deepDupe(self: RouteUnitRecord, allocator: Allocator) Allocator.Error!RouteUnitRecord {
        var out = RouteUnitRecord{
            .meta = try self.meta.deepDupe(allocator),
            .group = "",
            .public_model = "",
            .channel_key = "",
            .key_index = self.key_index,
            .upstream_model = "",
            .weight = self.weight,
            .status = self.status,
            .priority = self.priority,
            .context_window = self.context_window,
        };
        errdefer out.deinit(allocator);

        out.group = try records.dupe(allocator, self.group);
        out.public_model = try records.dupe(allocator, self.public_model);
        out.channel_key = try records.dupe(allocator, self.channel_key);
        out.upstream_model = try records.dupe(allocator, self.upstream_model);
        out.layer_strategy = try records.dupe(allocator, self.layer_strategy);
        out.selector = try records.dupeOpt(allocator, self.selector);

        return out;
    }

    pub fn fromJson(allocator: Allocator, text: []const u8) Allocator.Error!records.ParseOutcome(RouteUnitRecord) {
        var document = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch |err| {
            return records.failOutcome(RouteUnitRecord, allocator, "invalid route unit record: {s}", .{@errorName(err)});
        };
        defer document.deinit();

        return fromJsonValue(allocator, document.value);
    }

    pub fn fromJsonValue(allocator: Allocator, value: std.json.Value) Allocator.Error!records.ParseOutcome(RouteUnitRecord) {
        const object = switch (value) {
            .object => |inner| inner,
            else => return records.failOutcome(RouteUnitRecord, allocator, "route unit: expected a JSON object", .{}),
        };

        const meta_outcome = try records.SyncMeta.fromJsonValue(allocator, object.get("meta") orelse
            return records.failOutcome(RouteUnitRecord, allocator, "field `meta`: missing", .{}));
        const meta = switch (meta_outcome) {
            .value => |inner| inner,
            .failure => |failure| return .{ .failure = failure },
        };

        var out = RouteUnitRecord{
            .meta = meta,
            .group = "",
            .public_model = "",
            .channel_key = "",
            .key_index = 0,
            .upstream_model = "",
            .weight = 0,
            .status = 0,
        };
        var committed = false;
        defer if (!committed) out.deinit(allocator);

        out.key_index = records.jsonGetInt(u32, object, "keyIndex") orelse
            return records.failOutcome(RouteUnitRecord, allocator, "field `keyIndex`: expected an integer", .{});
        out.weight = records.jsonGetInt(u32, object, "weight") orelse
            return records.failOutcome(RouteUnitRecord, allocator, "field `weight`: expected an integer", .{});
        out.status = records.jsonGetInt(u8, object, "status") orelse
            return records.failOutcome(RouteUnitRecord, allocator, "field `status`: expected an integer", .{});

        // records 只验证线上字段类型，策略取值和执行规则归 dispatch。
        if (object.get("layerStrategy")) |raw| {
            const text = switch (raw) {
                .string => |inner| inner,
                else => return records.failOutcome(RouteUnitRecord, allocator, "field `layerStrategy`: expected a string", .{}),
            };
            out.layer_strategy = try records.dupe(allocator, text);
        }
        out.priority = records.jsonGetInt(i64, object, "priority") orelse 0;
        out.context_window = records.jsonGetInt(u64, object, "contextWindow") orelse 0;
        if (object.get("selector")) |raw| {
            out.selector = switch (raw) {
                .null => null,
                .string => |text| try records.dupe(allocator, text),
                else => return records.failOutcome(RouteUnitRecord, allocator, "field `selector`: expected a string", .{}),
            };
        }

        out.group = try records.dupe(allocator, records.jsonGetString(object, "group") orelse
            return records.failOutcome(RouteUnitRecord, allocator, "field `group`: expected a string", .{}));
        out.public_model = try records.dupe(allocator, records.jsonGetString(object, "publicModel") orelse
            return records.failOutcome(RouteUnitRecord, allocator, "field `publicModel`: expected a string", .{}));
        out.channel_key = try records.dupe(allocator, records.jsonGetString(object, "channelKey") orelse
            return records.failOutcome(RouteUnitRecord, allocator, "field `channelKey`: expected a string", .{}));
        out.upstream_model = try records.dupe(allocator, records.jsonGetString(object, "upstreamModel") orelse
            return records.failOutcome(RouteUnitRecord, allocator, "field `upstreamModel`: expected a string", .{}));

        committed = true;

        return .{ .value = out };
    }

    pub fn toJson(self: *const RouteUnitRecord, allocator: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try jw.beginObject();
        try jw.objectField("meta");
        try self.meta.toJson(&jw);
        try jw.objectField("group");
        try jw.write(self.group);
        try jw.objectField("publicModel");
        try jw.write(self.public_model);
        try jw.objectField("channelKey");
        try jw.write(self.channel_key);
        try jw.objectField("keyIndex");
        try jw.write(self.key_index);
        try jw.objectField("upstreamModel");
        try jw.write(self.upstream_model);
        try jw.objectField("weight");
        try jw.write(self.weight);
        try jw.objectField("status");
        try jw.write(self.status);
        try jw.objectField("layerStrategy");
        try jw.write(if (self.layer_strategy.len == 0) "legacy" else self.layer_strategy);
        if (self.selector) |selector| {
            try jw.objectField("selector");
            try jw.write(selector);
        }
        try jw.objectField("priority");
        try jw.write(self.priority);
        try jw.objectField("contextWindow");
        try jw.write(self.context_window);
        try jw.endObject();

        return allocator.dupe(u8, out.written());
    }
};

test "group 记录的 deepDupe 持有独立字符串和模型列表" {
    const allocator = std.testing.allocator;
    const source = GroupRecord{
        .meta = .{
            .key = "group-1",
            .schema_version = 1,
            .logical_version = 2,
            .origin = "center",
            .updated_at = .epoch,
        },
        .id = "vip",
        .display_name = "VIP users",
        .rate_multiplier = 1.5,
        .allowed_models = &.{ "gpt-4o", "claude-3" },
    };
    const copy = try source.deepDupe(allocator);
    defer copy.deinit(allocator);

    try std.testing.expectEqualStrings(source.id, copy.id);
    try std.testing.expectEqualStrings(source.display_name, copy.display_name);
    try std.testing.expectEqual(@as(f64, 1.5), copy.rate_multiplier);
    try std.testing.expectEqual(source.allowed_models.len, copy.allowed_models.len);
    try std.testing.expect(source.id.ptr != copy.id.ptr);
    try std.testing.expect(source.display_name.ptr != copy.display_name.ptr);
    try std.testing.expect(source.meta.key.ptr != copy.meta.key.ptr);
    for (source.allowed_models, copy.allowed_models) |expected, actual| {
        try std.testing.expectEqualStrings(expected, actual);
        try std.testing.expect(expected.ptr != actual.ptr);
    }
}

test "路由单元记录解码 camelCase json" {
    const allocator = std.testing.allocator;
    const text =
        \\{"meta":{"key":"ru-1","schemaVersion":1,"logicalVersion":1,"origin":"center","updatedAt":"2024-01-01T00:00:00Z"},
        \\ "group":"vip","publicModel":"gpt-4o","channelKey":"ch-1","keyIndex":2,
        \\ "upstreamModel":"gpt-4o-2024-08-06","weight":10,"status":1}
    ;
    const outcome = try RouteUnitRecord.fromJson(allocator, text);
    switch (outcome) {
        .value => |unit| {
            defer unit.deinit(allocator);
            try std.testing.expectEqualStrings("vip", unit.group);
            try std.testing.expectEqual(@as(u32, 2), unit.key_index);
            try std.testing.expectEqual(@as(u32, 10), unit.weight);
            try std.testing.expectEqualStrings("gpt-4o-2024-08-06", unit.upstream_model);
            try std.testing.expectEqualStrings("", unit.layer_strategy);
            try std.testing.expect(unit.selector == null);
        },
        .failure => return error.UnexpectedParseFailure,
    }
}

test "别名路由策略经路由单元序列化往返" {
    const allocator = std.testing.allocator;
    const text =
        \\{"meta":{"key":"route-1","schemaVersion":4,"logicalVersion":1,"origin":"center","updatedAt":"2024-01-01T00:00:00Z"},
        \\"group":"baseline","publicModel":"gpt-alias","channelKey":"channel-1","keyIndex":0,
        \\"upstreamModel":"gpt-upstream","weight":7,"status":1,"layerStrategy":"priority",
        \\"selector":"weighted_random","priority":12,"contextWindow":0}
    ;
    const parsed = try RouteUnitRecord.fromJson(allocator, text);
    var route = switch (parsed) {
        .value => |value| value,
        .failure => return error.UnexpectedParseFailure,
    };
    defer route.deinit(allocator);

    try std.testing.expectEqualStrings("priority", route.layer_strategy);
    try std.testing.expectEqualStrings("weighted_random", route.selector.?);
    try std.testing.expectEqual(@as(i64, 12), route.priority);
    try std.testing.expectEqual(@as(u64, 0), route.context_window);

    const serialized = try route.toJson(allocator);
    defer allocator.free(serialized);
    const roundtrip = try RouteUnitRecord.fromJson(allocator, serialized);
    var copy = switch (roundtrip) {
        .value => |value| value,
        .failure => return error.UnexpectedParseFailure,
    };
    defer copy.deinit(allocator);
    try std.testing.expectEqualStrings("priority", copy.layer_strategy);
    try std.testing.expectEqualStrings("weighted_random", copy.selector.?);
    try std.testing.expectEqual(@as(i64, 12), copy.priority);
}

const RoutingRecordTest = struct {
    fn checkPolicyCopy(allocator: Allocator) !void {
        const source: RouteUnitRecord = .{
            .meta = .{ .key = "route", .schema_version = 4, .logical_version = 0, .origin = "test", .updated_at = .epoch },
            .group = "default",
            .public_model = "model",
            .channel_key = "channel",
            .key_index = 0,
            .upstream_model = "upstream",
            .layer_strategy = "context",
            .selector = "p2c",
            .weight = 1,
            .status = 1,
        };
        const copy = try source.deepDupe(allocator);
        defer copy.deinit(allocator);

        try std.testing.expectEqualStrings(source.layer_strategy, copy.layer_strategy);
        try std.testing.expectEqualStrings(source.selector.?, copy.selector.?);
        try std.testing.expect(source.layer_strategy.ptr != copy.layer_strategy.ptr);
        try std.testing.expect(source.selector.?.ptr != copy.selector.?.ptr);
    }
};

test "策略标签深拷贝独立持有字符串且分配失败不泄漏" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, RoutingRecordTest.checkPolicyCopy, .{});
}
