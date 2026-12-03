//! 控制面目录的线上形状：管理面写出，独立数据面读入。
//!
//! 这是 `GET /api/gateway/catalog` 的契约，文件放在 `host/` 下，但独立成
//! `gateway_control_wire` 模块：管理面与数据面各自导入同一份定义，api 不因此
//! 依赖宿主实现；引擎词汇（core）也不再承载进程间协议。
//!
//! 单位约定：`PriceWire` 的三个价格已经是**内部计费单位 / 百万 token**
//! （`PriceRow.input_per_m` 等），管理面在写出前用 `PriceRow.fromDollars` 完成
//! 换算；数据面读入时不得再乘一次 `internal_units_per_dollar`。

const std = @import("std");
const records = @import("gateway_core").records;

const Allocator = std.mem.Allocator;

/// 一次目录响应。字符串、数组与记录全部由本结构拥有，`deinit` 负责释放。
///
/// `channels` 与 `units` 复用数据面记录自身的 camelCase 序列化；`groups` /
/// `tokens` / `quotas` / `prices` 只在这一层存在线上视图。
pub const CatalogWire = struct {
    channels: []records.ChannelRecord = &.{},
    units: []records.RouteUnitRecord = &.{},
    groups: []GroupWire = &.{},
    users: []records.UserRecord = &.{},
    tokens: []TokenWire = &.{},
    quotas: []QuotaWire = &.{},
    prices: []PriceWire = &.{},

    pub const empty: CatalogWire = .{};

    pub fn deinit(self: *CatalogWire, allocator: Allocator) void {
        freeRecordSlice(records.ChannelRecord, allocator, &self.channels);
        freeRecordSlice(records.RouteUnitRecord, allocator, &self.units);
        freeRecordSlice(GroupWire, allocator, &self.groups);
        freeRecordSlice(records.UserRecord, allocator, &self.users);
        freeRecordSlice(TokenWire, allocator, &self.tokens);
        freeRecordSlice(QuotaWire, allocator, &self.quotas);
        freeRecordSlice(PriceWire, allocator, &self.prices);
        self.* = .empty;
    }

    pub fn fromJson(allocator: Allocator, text: []const u8) Allocator.Error!records.ParseOutcome(CatalogWire) {
        var document = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch |err| {
            return records.failOutcome(CatalogWire, allocator, "invalid gateway catalog: {s}", .{@errorName(err)});
        };
        defer document.deinit();

        return fromJsonValue(allocator, document.value);
    }

    pub fn fromJsonValue(allocator: Allocator, value: std.json.Value) Allocator.Error!records.ParseOutcome(CatalogWire) {
        const object = switch (value) {
            .object => |inner| inner,
            else => return records.failOutcome(CatalogWire, allocator, "gateway catalog: expected a JSON object", .{}),
        };

        var out = CatalogWire.empty;
        var committed = false;
        defer if (!committed) out.deinit(allocator);

        out.channels = switch (try parseRecordArray(records.ChannelRecord, allocator, object, "channels")) {
            .value => |items| items,
            .failure => |failure| return .{ .failure = failure },
        };
        out.units = switch (try parseRecordArray(records.RouteUnitRecord, allocator, object, "units")) {
            .value => |items| items,
            .failure => |failure| return .{ .failure = failure },
        };
        out.groups = switch (try parseRecordArray(GroupWire, allocator, object, "groups")) {
            .value => |items| items,
            .failure => |failure| return .{ .failure = failure },
        };
        out.users = switch (try parseRecordArray(records.UserRecord, allocator, object, "users")) {
            .value => |items| items,
            .failure => |failure| return .{ .failure = failure },
        };
        out.tokens = switch (try parseRecordArray(TokenWire, allocator, object, "tokens")) {
            .value => |items| items,
            .failure => |failure| return .{ .failure = failure },
        };
        out.quotas = switch (try parseRecordArray(QuotaWire, allocator, object, "quotas")) {
            .value => |items| items,
            .failure => |failure| return .{ .failure = failure },
        };
        out.prices = switch (try parseRecordArray(PriceWire, allocator, object, "prices")) {
            .value => |items| items,
            .failure => |failure| return .{ .failure = failure },
        };

        committed = true;
        return .{ .value = out };
    }

    pub fn toJson(self: *const CatalogWire, allocator: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try self.writeJson(&jw, allocator);

        return allocator.dupe(u8, out.written());
    }

    pub fn writeJson(self: *const CatalogWire, jw: *std.json.Stringify, allocator: Allocator) !void {
        try jw.beginObject();

        try jw.objectField("channels");
        try jw.beginArray();
        for (self.channels) |*record| try writeRecordRaw(jw, allocator, record);
        try jw.endArray();

        try jw.objectField("units");
        try jw.beginArray();
        for (self.units) |*record| try writeRecordRaw(jw, allocator, record);
        try jw.endArray();

        try jw.objectField("groups");
        try jw.beginArray();
        for (self.groups) |*group| try group.writeJson(jw);
        try jw.endArray();

        try jw.objectField("users");
        try jw.beginArray();
        for (self.users) |*record| try writeRecordRaw(jw, allocator, record);
        try jw.endArray();

        try jw.objectField("tokens");
        try jw.beginArray();
        for (self.tokens) |*token| try token.writeJson(jw, allocator);
        try jw.endArray();

        try jw.objectField("quotas");
        try jw.beginArray();
        for (self.quotas) |*quota| try quota.writeJson(jw);
        try jw.endArray();

        try jw.objectField("prices");
        try jw.beginArray();
        for (self.prices) |*price| try price.writeJson(jw);
        try jw.endArray();

        try jw.endObject();
    }
};

/// 组配置。线上键名是 `name` / `enabled` / `multiplier` / `allowedModels`。
pub const GroupWire = struct {
    name: []const u8,
    enabled: bool = true,
    multiplier: f64 = 1.0,
    allowed_models: []const []const u8 = &.{},

    pub fn deinit(self: *const GroupWire, allocator: Allocator) void {
        records.free(allocator, self.name);
        records.freeList(allocator, self.allowed_models);
    }

    pub fn fromJsonValue(allocator: Allocator, value: std.json.Value) Allocator.Error!records.ParseOutcome(GroupWire) {
        const object = switch (value) {
            .object => |inner| inner,
            else => return records.failOutcome(GroupWire, allocator, "group: expected a JSON object", .{}),
        };

        const name = records.jsonGetString(object, "name") orelse
            return records.failOutcome(GroupWire, allocator, "field `name`: expected a string", .{});
        const owned_name = try records.dupe(allocator, name);

        var allowed: []const []const u8 = &.{};
        var committed = false;
        defer if (!committed) {
            records.free(allocator, owned_name);
            records.freeList(allocator, allowed);
        };

        if (object.get("allowedModels")) |allowed_value| {
            switch (allowed_value) {
                .null => {},
                .array => |array| {
                    allowed = switch (try parseStringArray(allocator, array)) {
                        .value => |items| items,
                        .failure => |failure| return .{ .failure = failure },
                    };
                },
                else => return records.failOutcome(
                    GroupWire,
                    allocator,
                    "field `allowedModels`: expected an array or null",
                    .{},
                ),
            }
        }

        const out = GroupWire{
            .name = owned_name,
            .enabled = records.jsonGetBool(object, "enabled") orelse true,
            .multiplier = records.jsonGetFloat(object, "multiplier") orelse 1.0,
            .allowed_models = allowed,
        };
        committed = true;
        return .{ .value = out };
    }

    pub fn writeJson(self: *const GroupWire, jw: *std.json.Stringify) !void {
        try jw.beginObject();
        try jw.objectField("name");
        try jw.write(self.name);
        try jw.objectField("enabled");
        try jw.write(self.enabled);
        try jw.objectField("multiplier");
        try jw.write(self.multiplier);
        try jw.objectField("allowedModels");
        try records.writeStringList(jw, self.allowed_models);
        try jw.endObject();
    }
};

/// token 快照项：hash 索引 + 记录本体 + 闸门私有的模型白名单。
pub const TokenWire = struct {
    hash: []const u8,
    record: records.TokenRecord,
    allowed_models: ?[]const []const u8 = null,

    pub fn deinit(self: *const TokenWire, allocator: Allocator) void {
        records.free(allocator, self.hash);
        self.record.deinit(allocator);
        if (self.allowed_models) |models| records.freeList(allocator, models);
    }

    pub fn fromJsonValue(allocator: Allocator, value: std.json.Value) Allocator.Error!records.ParseOutcome(TokenWire) {
        const object = switch (value) {
            .object => |inner| inner,
            else => return records.failOutcome(TokenWire, allocator, "token: expected a JSON object", .{}),
        };

        const hash = records.jsonGetString(object, "hash") orelse
            return records.failOutcome(TokenWire, allocator, "field `hash`: expected a string", .{});
        const owned_hash = try records.dupe(allocator, hash);

        var record: ?records.TokenRecord = null;
        var allowed_models: ?[]const []const u8 = null;
        var committed = false;
        defer if (!committed) {
            records.free(allocator, owned_hash);
            if (record) |*entry| entry.deinit(allocator);
            if (allowed_models) |models| records.freeList(allocator, models);
        };

        const record_value = object.get("record") orelse
            return records.failOutcome(TokenWire, allocator, "field `record`: missing", .{});
        const record_outcome = try records.TokenRecord.fromJsonValue(allocator, record_value);
        record = switch (record_outcome) {
            .value => |inner| inner,
            .failure => |failure| return .{ .failure = failure },
        };

        if (object.get("allowedModels")) |allowed_value| {
            switch (allowed_value) {
                .null => {},
                .array => |array| {
                    allowed_models = switch (try parseStringArray(allocator, array)) {
                        .value => |items| items,
                        .failure => |failure| return .{ .failure = failure },
                    };
                },
                else => return records.failOutcome(
                    TokenWire,
                    allocator,
                    "field `allowedModels`: expected an array or null",
                    .{},
                ),
            }
        }

        const out = TokenWire{
            .hash = owned_hash,
            .record = record.?,
            .allowed_models = allowed_models,
        };
        committed = true;
        return .{ .value = out };
    }

    pub fn writeJson(self: *const TokenWire, jw: *std.json.Stringify, allocator: Allocator) !void {
        try jw.beginObject();
        try jw.objectField("hash");
        try jw.write(self.hash);
        try jw.objectField("record");
        try writeRecordRaw(jw, allocator, &self.record);
        try jw.objectField("allowedModels");
        if (self.allowed_models) |models| {
            try records.writeStringList(jw, models);
        } else {
            try jw.write(@as(?[]const u8, null));
        }
        try jw.endObject();
    }
};

/// token 余额快照的一行。
pub const QuotaWire = struct {
    token_key: []const u8,
    remaining: i64,

    pub fn deinit(self: *const QuotaWire, allocator: Allocator) void {
        records.free(allocator, self.token_key);
    }

    pub fn fromJsonValue(allocator: Allocator, value: std.json.Value) Allocator.Error!records.ParseOutcome(QuotaWire) {
        const object = switch (value) {
            .object => |inner| inner,
            else => return records.failOutcome(QuotaWire, allocator, "quota: expected a JSON object", .{}),
        };

        const token_key = records.jsonGetString(object, "tokenKey") orelse
            return records.failOutcome(QuotaWire, allocator, "field `tokenKey`: expected a string", .{});
        const remaining = records.jsonGetInt(i64, object, "remaining") orelse
            return records.failOutcome(QuotaWire, allocator, "field `remaining`: expected an integer", .{});

        return .{ .value = .{
            .token_key = try records.dupe(allocator, token_key),
            .remaining = remaining,
        } };
    }

    pub fn writeJson(self: *const QuotaWire, jw: *std.json.Stringify) !void {
        try jw.beginObject();
        try jw.objectField("tokenKey");
        try jw.write(self.token_key);
        try jw.objectField("remaining");
        try jw.write(self.remaining);
        try jw.endObject();
    }
};

/// 一行计价。价格字段已经是内部单位/M，线上键名保持 `PriceRow` 的字段名。
pub const PriceWire = struct {
    model: []const u8,
    group: []const u8,
    input_per_m: f64,
    output_per_m: f64,
    cache_per_m: f64,

    pub fn deinit(self: *const PriceWire, allocator: Allocator) void {
        records.free(allocator, self.model);
        records.free(allocator, self.group);
    }

    pub fn fromJsonValue(allocator: Allocator, value: std.json.Value) Allocator.Error!records.ParseOutcome(PriceWire) {
        const object = switch (value) {
            .object => |inner| inner,
            else => return records.failOutcome(PriceWire, allocator, "price: expected a JSON object", .{}),
        };

        const model = records.jsonGetString(object, "model") orelse
            return records.failOutcome(PriceWire, allocator, "field `model`: expected a string", .{});
        const group = records.jsonGetString(object, "group") orelse
            return records.failOutcome(PriceWire, allocator, "field `group`: expected a string", .{});

        const owned_model = try records.dupe(allocator, model);
        var model_committed = false;
        defer if (!model_committed) records.free(allocator, owned_model);
        const owned_group = try records.dupe(allocator, group);
        var group_committed = false;
        defer if (!group_committed) records.free(allocator, owned_group);

        const input_per_m = records.jsonGetFloat(object, "input_per_m") orelse
            return records.failOutcome(PriceWire, allocator, "field `input_per_m`: expected a number", .{});
        const output_per_m = records.jsonGetFloat(object, "output_per_m") orelse
            return records.failOutcome(PriceWire, allocator, "field `output_per_m`: expected a number", .{});
        const cache_per_m = records.jsonGetFloat(object, "cache_per_m") orelse
            return records.failOutcome(PriceWire, allocator, "field `cache_per_m`: expected a number", .{});

        const out = PriceWire{
            .model = owned_model,
            .group = owned_group,
            .input_per_m = input_per_m,
            .output_per_m = output_per_m,
            .cache_per_m = cache_per_m,
        };
        model_committed = true;
        group_committed = true;
        return .{ .value = out };
    }

    pub fn writeJson(self: *const PriceWire, jw: *std.json.Stringify) !void {
        try jw.beginObject();
        try jw.objectField("model");
        try jw.write(self.model);
        try jw.objectField("group");
        try jw.write(self.group);
        try jw.objectField("input_per_m");
        try jw.write(self.input_per_m);
        try jw.objectField("output_per_m");
        try jw.write(self.output_per_m);
        try jw.objectField("cache_per_m");
        try jw.write(self.cache_per_m);
        try jw.endObject();
    }
};

fn parseRecordArray(
    comptime T: type,
    allocator: Allocator,
    object: std.json.ObjectMap,
    comptime key: []const u8,
) Allocator.Error!records.ParseOutcome([]T) {
    const array = records.jsonGetArray(object, key) orelse
        return records.failOutcome([]T, allocator, "field `{s}`: expected an array", .{key});

    var items: std.ArrayListUnmanaged(T) = .empty;
    var committed = false;
    defer if (!committed) {
        for (items.items) |*item| item.deinit(allocator);
        items.deinit(allocator);
    };

    for (array.items) |item| {
        const outcome = try T.fromJsonValue(allocator, item);
        switch (outcome) {
            .value => |value| try items.append(allocator, value),
            .failure => |failure| return .{ .failure = failure },
        }
    }

    const slice = try items.toOwnedSlice(allocator);
    committed = true;
    return .{ .value = slice };
}

fn parseStringArray(allocator: Allocator, array: std.json.Array) Allocator.Error!records.ParseOutcome([]const []const u8) {
    var items: std.ArrayListUnmanaged([]const u8) = .empty;
    var committed = false;
    defer if (!committed) {
        for (items.items) |item| records.free(allocator, item);
        items.deinit(allocator);
    };

    for (array.items) |item| {
        const text = switch (item) {
            .string => |inner| inner,
            else => return records.failOutcome(
                []const []const u8,
                allocator,
                "expected an array of strings",
                .{},
            ),
        };
        const owned = try records.dupe(allocator, text);
        errdefer records.free(allocator, owned);
        try items.append(allocator, owned);
    }

    const slice = try items.toOwnedSlice(allocator);
    committed = true;
    return .{ .value = slice };
}

fn freeRecordSlice(comptime T: type, allocator: Allocator, slice: *[]T) void {
    for (slice.*) |*item| item.deinit(allocator);
    allocator.free(slice.*);
    slice.* = &.{};
}

/// 记录自身的 `toJson` 生成完整对象文本；这里把它原样嵌进数组。
fn writeRecordRaw(jw: *std.json.Stringify, allocator: Allocator, record: anytype) !void {
    const text = try record.toJson(allocator);
    defer allocator.free(text);

    try jw.beginWriteRaw();
    try jw.writer.writeAll(text);
    jw.endWriteRaw();
}

test "目录线上形状经 json 往返转换" {
    const allocator = std.testing.allocator;
    const text =
        \\{"channels":[{"meta":{"key":"ch-1","schemaVersion":1,"logicalVersion":1,"origin":"center","updatedAt":"2024-01-01T00:00:00Z"},
        \\"name":"main","providerType":"openai","baseUrl":"https://api.example.com",
        \\"keys":[{"index":0,"secret":"sk-x","rpmLimit":0}],"maxConcurrency":8,"status":1,"groups":["default"],"settings":{}}],
        \\"units":[],"groups":[{"name":"default","enabled":true,"multiplier":1.5,"allowedModels":["gpt-4o"]}],
        \\"users":[],"tokens":[],"quotas":[],"prices":[{"model":"gpt-4o","group":"","input_per_m":750000,"output_per_m":1500000,"cache_per_m":0}]}
    ;

    const outcome = try CatalogWire.fromJson(allocator, text);
    switch (outcome) {
        .value => |wire| {
            var owned = wire;
            defer owned.deinit(allocator);

            try std.testing.expectEqual(@as(usize, 1), owned.channels.len);
            try std.testing.expectEqual(@as(usize, 1), owned.groups.len);
            try std.testing.expectEqualStrings("default", owned.groups[0].name);
            try std.testing.expectEqual(@as(usize, 1), owned.prices.len);
            try std.testing.expectEqual(@as(f64, 750000.0), owned.prices[0].input_per_m);

            const encoded = try owned.toJson(allocator);
            defer allocator.free(encoded);
            const again = try CatalogWire.fromJson(allocator, encoded);
            switch (again) {
                .value => |round_trip| {
                    var second = round_trip;
                    defer second.deinit(allocator);
                    try std.testing.expectEqualStrings("ch-1", second.channels[0].meta.key);
                    try std.testing.expectEqual(@as(f64, 1.5), second.groups[0].multiplier);
                },
                .failure => |failure| {
                    defer failure.deinit(allocator);
                    return error.UnexpectedParseFailure;
                },
            }
        },
        .failure => |failure| {
            defer failure.deinit(allocator);
            return error.UnexpectedParseFailure;
        },
    }
}
