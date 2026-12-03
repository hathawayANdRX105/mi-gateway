//! 渠道记录 —— 上游渠道、渠道级设置与凭据。
//!
//! `ChannelSettings` 把原始 settings 袋子里的已知键提升为类型化字段；其余键
//! 原样保存在 `extra` 里并能无损往返（对应 Rust 侧 serde 的 `flatten` 逃生口）。
//! 已知键类型错误时拒绝加载并点名出错的键；未知键不阻断加载。

const std = @import("std");
const records = @import("../records.zig");
const Allocator = std.mem.Allocator;

/// `ChannelSettings.context_window` 的上界（token）。超过上界的渠道在目录加载时
/// 被拒绝 —— 绝不静默截断。
pub const max_context_window: u64 = 10_000_000;

/// settings 袋子里一个值：字符串值保留解码后的文本，其他 JSON 值保留原始 JSON
/// 文本（`headers` / `extra` 的无损往返；消费方跳过非字符串 header 值）。
pub const SettingValue = union(enum) {
    string: []const u8,
    /// 原始 JSON 文本（对象 / 数组 / 数字 / 布尔 / null）。
    other: []const u8,

    pub fn deinit(self: *const SettingValue, allocator: Allocator) void {
        switch (self.*) {
            .string => |text| records.free(allocator, text),
            .other => |text| records.free(allocator, text),
        }
    }

    /// 字符串值 → 文本；非字符串值 → null（消费方据此跳过）。
    pub fn asString(self: SettingValue) ?[]const u8 {
        return switch (self) {
            .string => |text| text,
            .other => null,
        };
    }

    /// 重新编码成 JSON 文本（字符串会补引号并转义）。
    pub fn jsonText(self: SettingValue, allocator: Allocator) ![]u8 {
        return switch (self) {
            .string => |text| std.json.Stringify.valueAlloc(allocator, text, .{}),
            .other => |raw| allocator.dupe(u8, raw),
        };
    }

    pub fn dupe(self: SettingValue, allocator: Allocator) Allocator.Error!SettingValue {
        return switch (self) {
            .string => |text| .{ .string = try records.dupe(allocator, text) },
            .other => |raw| .{ .other = try records.dupe(allocator, raw) },
        };
    }

    fn fromJsonValue(allocator: Allocator, value: std.json.Value) Allocator.Error!SettingValue {
        return switch (value) {
            .string => |text| .{ .string = try records.dupe(allocator, text) },
            else => .{ .other = try records.jsonRaw(allocator, value) },
        };
    }
};

/// 写出一个 settings 值：字符串走 JSON 转义，其他值按原始 JSON 文本直出。
fn writeSettingValue(jw: *std.json.Stringify, value: SettingValue) !void {
    switch (value) {
        .string => |text| try jw.write(text),
        .other => |raw| {
            try jw.beginWriteRaw();
            try jw.writer.writeAll(raw);
            jw.endWriteRaw();
        },
    }
}

fn freeSettingMap(allocator: Allocator, map: *std.StringHashMapUnmanaged(SettingValue)) void {
    var iterator = map.iterator();
    while (iterator.next()) |entry| {
        records.free(allocator, entry.key_ptr.*);
        entry.value_ptr.deinit(allocator);
    }
    map.deinit(allocator);
}

fn dupeSettingMap(
    allocator: Allocator,
    source: *const std.StringHashMapUnmanaged(SettingValue),
) Allocator.Error!std.StringHashMapUnmanaged(SettingValue) {
    var out: std.StringHashMapUnmanaged(SettingValue) = .empty;
    errdefer freeSettingMap(allocator, &out);

    var iterator = source.iterator();
    while (iterator.next()) |entry| {
        const key = try records.dupe(allocator, entry.key_ptr.*);
        errdefer records.free(allocator, key);
        const value = try entry.value_ptr.dupe(allocator);
        errdefer value.deinit(allocator);

        // put 成功后，键和值一起归 out 所有。
        try out.put(allocator, key, value);
    }

    return out;
}

fn asInt(comptime T: type, value: std.json.Value) error{WrongType}!T {
    const raw: i64 = switch (value) {
        .integer => |inner| inner,
        .number_string => |text| std.fmt.parseInt(i64, text, 10) catch return error.WrongType,
        else => return error.WrongType,
    };

    return std.math.cast(T, raw) orelse error.WrongType;
}

fn asBool(value: std.json.Value) error{WrongType}!bool {
    return switch (value) {
        .bool => |inner| inner,
        else => error.WrongType,
    };
}

fn asString(value: std.json.Value) error{WrongType}![]const u8 {
    return switch (value) {
        .string => |inner| inner,
        else => error.WrongType,
    };
}

/// 渠道级覆盖项，从原始 settings 袋子提升为类型化字段。
///
/// 已知键反序列化为带文档默认值的类型化字段；其他键落进 `extra` 并逐字往返，
/// 所以携带任意键的旧 settings JSON 仍然能读入、原样写出。
pub const ChannelSettings = struct {
    priority: i32 = 0,
    context_window: u64 = 0,
    fallback: bool = false,
    tpm_limit: u32 = 0,
    /// Header 覆盖：header 名 → 值；非字符串值由消费方
    /// (`extra_headers_from_settings`) 跳过，与旧袋子读取的宽松语义一致；
    /// 缺失表示没有覆盖。
    headers: std.StringHashMapUnmanaged(SettingValue) = .empty,
    /// 多 key 回退渠道使用的 key 下标；`null` = 尚未由 settings 驱动。
    fallback_key_index: ?u32 = null,
    /// 未知 settings 键，逐字保留以便无损往返。
    extra: std.StringHashMapUnmanaged(SettingValue) = .empty,

    pub const initial: ChannelSettings = .{};

    pub fn deinit(self: *const ChannelSettings, allocator: Allocator) void {
        freeSettingMap(allocator, @constCast(&self.headers));
        freeSettingMap(allocator, @constCast(&self.extra));
    }

    pub fn deepDupe(self: ChannelSettings, allocator: Allocator) Allocator.Error!ChannelSettings {
        var out = ChannelSettings{
            .priority = self.priority,
            .context_window = self.context_window,
            .fallback = self.fallback,
            .tpm_limit = self.tpm_limit,
            .fallback_key_index = self.fallback_key_index,
        };
        errdefer out.deinit(allocator);

        out.headers = try dupeSettingMap(allocator, &self.headers);
        out.extra = try dupeSettingMap(allocator, &self.extra);

        return out;
    }

    fn isKnownKey(key: []const u8) bool {
        return std.mem.eql(u8, key, "priority") or
            std.mem.eql(u8, key, "context_window") or
            std.mem.eql(u8, key, "fallback") or
            std.mem.eql(u8, key, "tpm_limit") or
            std.mem.eql(u8, key, "headers") or
            std.mem.eql(u8, key, "fallback_key_index");
    }

    /// 把原始 settings 袋子解析为类型化设置。已知键类型错误时拒绝并点名该键；
    /// 未知键保留在 `extra` 里。
    ///
    /// Rust 侧签名是 `from_value(Value) -> Result<Self, String>`；Zig 没有带负载的
    /// error，所以失败以 [`records.ParseFailure`] 值返回（消息保真）。
    pub fn fromValue(
        allocator: Allocator,
        value: std.json.Value,
    ) Allocator.Error!records.ParseOutcome(ChannelSettings) {
        const object = switch (value) {
            .object => |inner| inner,
            else => return .{ .failure = try records.ParseFailure.init(
                allocator,
                "invalid channel settings: expected a JSON object",
                .{},
            ) },
        };

        var settings = ChannelSettings{};
        // 失败（含以值返回的 ParseFailure）时必须释放已解析的部分；成功则移交所有权。
        var committed = false;
        defer if (!committed) settings.deinit(allocator);

        if (object.get("priority")) |raw| {
            settings.priority = asInt(i32, raw) catch return .{ .failure = try records.ParseFailure.init(
                allocator,
                "field `priority`: expected an integer",
                .{},
            ) };
        }
        if (object.get("context_window")) |raw| {
            settings.context_window = asInt(u64, raw) catch return .{ .failure = try records.ParseFailure.init(
                allocator,
                "field `context_window`: expected an integer",
                .{},
            ) };
        }
        if (object.get("fallback")) |raw| {
            settings.fallback = asBool(raw) catch return .{ .failure = try records.ParseFailure.init(
                allocator,
                "field `fallback`: expected a boolean",
                .{},
            ) };
        }
        if (object.get("tpm_limit")) |raw| {
            settings.tpm_limit = asInt(u32, raw) catch return .{ .failure = try records.ParseFailure.init(
                allocator,
                "field `tpm_limit`: expected an integer",
                .{},
            ) };
        }

        if (object.get("headers")) |raw| {
            const headers_object = switch (raw) {
                .object => |inner| inner,
                else => return .{ .failure = try records.ParseFailure.init(
                    allocator,
                    "field `headers`: expected a JSON object",
                    .{},
                ) },
            };
            var iterator = headers_object.iterator();
            while (iterator.next()) |entry| {
                const key = try records.dupe(allocator, entry.key_ptr.*);
                errdefer records.free(allocator, key);
                const header_value = try SettingValue.fromJsonValue(allocator, entry.value_ptr.*);
                errdefer header_value.deinit(allocator);
                try settings.headers.put(allocator, key, header_value);
            }
        }

        if (object.get("fallback_key_index")) |raw| {
            switch (raw) {
                .null => settings.fallback_key_index = null,
                else => settings.fallback_key_index = asInt(u32, raw) catch return .{ .failure = try records.ParseFailure.init(
                    allocator,
                    "field `fallback_key_index`: expected an integer or null",
                    .{},
                ) },
            }
        }

        var iterator = object.iterator();
        while (iterator.next()) |entry| {
            if (isKnownKey(entry.key_ptr.*)) continue;
            const key = try records.dupe(allocator, entry.key_ptr.*);
            errdefer records.free(allocator, key);
            const extra_value = try SettingValue.fromJsonValue(allocator, entry.value_ptr.*);
            errdefer extra_value.deinit(allocator);
            try settings.extra.put(allocator, key, extra_value);
        }

        committed = true;

        return .{ .value = settings };
    }

    /// 便捷入口：从 settings JSON 文本解析（对应 serde 的 `from_str`）。
    pub fn fromJson(
        allocator: Allocator,
        text: []const u8,
    ) Allocator.Error!records.ParseOutcome(ChannelSettings) {
        var document = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch |err| {
            return .{ .failure = try records.ParseFailure.init(
                allocator,
                "invalid channel settings: {s}",
                .{@errorName(err)},
            ) };
        };
        defer document.deinit();

        return fromValue(allocator, document.value);
    }

    /// 加载期不变量：`priority` 非负、`context_window` 在文档上界内。
    /// 拒绝记录而不是静默截断。
    ///
    /// Rust 返回 `Result<(), String>`；这里成功返回 null，失败返回调用方负责释放的
    /// 原因文本。
    pub fn validate(self: *const ChannelSettings, allocator: Allocator) Allocator.Error!?[]u8 {
        if (self.priority < 0) {
            return try std.fmt.allocPrint(
                allocator,
                "priority must be non-negative (got {d})",
                .{self.priority},
            );
        }
        if (self.context_window > max_context_window) {
            return try std.fmt.allocPrint(
                allocator,
                "context_window {d} exceeds the maximum of {d} tokens",
                .{ self.context_window, max_context_window },
            );
        }

        return null;
    }

    pub fn toJson(self: *const ChannelSettings, allocator: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try self.writeJson(&jw);

        return allocator.dupe(u8, out.written());
    }

    pub fn writeJson(self: *const ChannelSettings, jw: *std.json.Stringify) !void {
        try jw.beginObject();
        try jw.objectField("priority");
        try jw.write(self.priority);
        try jw.objectField("context_window");
        try jw.write(self.context_window);
        try jw.objectField("fallback");
        try jw.write(self.fallback);
        try jw.objectField("tpm_limit");
        try jw.write(self.tpm_limit);

        if (self.headers.count() != 0) {
            try jw.objectField("headers");
            try jw.beginObject();
            var header_iterator = self.headers.iterator();
            while (header_iterator.next()) |entry| {
                try jw.objectField(entry.key_ptr.*);
                try writeSettingValue(jw, entry.value_ptr.*);
            }
            try jw.endObject();
        }

        try jw.objectField("fallback_key_index");
        if (self.fallback_key_index) |index| {
            try jw.write(index);
        } else {
            try jw.write(@as(?u32, null));
        }

        var iterator = self.extra.iterator();
        while (iterator.next()) |entry| {
            try jw.objectField(entry.key_ptr.*);
            try writeSettingValue(jw, entry.value_ptr.*);
        }
        try jw.endObject();
    }
};

/// 一个上游凭据。加密是存储层的责任；契约层只关心逻辑结构。
pub const ChannelKey = struct {
    /// 渠道内的 key 下标（稳定；删除中间 key 不得重排，否则路由快照会过期）。
    index: u32,
    /// 密文或明文由存储层决定；契约层不解析它。
    secret: []const u8,
    /// 单 key 限速（RPM），0 = 不限。
    rpm_limit: u32,

    pub fn deinit(self: *const ChannelKey, allocator: Allocator) void {
        records.free(allocator, self.secret);
    }

    pub fn dupe(self: ChannelKey, allocator: Allocator) Allocator.Error!ChannelKey {
        return .{
            .index = self.index,
            .secret = try records.dupe(allocator, self.secret),
            .rpm_limit = self.rpm_limit,
        };
    }

    pub fn fromJsonValue(allocator: Allocator, value: std.json.Value) Allocator.Error!records.ParseOutcome(ChannelKey) {
        const object = switch (value) {
            .object => |inner| inner,
            else => return .{ .failure = try records.ParseFailure.init(allocator, "keys[]: expected a JSON object", .{}) },
        };

        const secret = records.jsonGetString(object, "secret") orelse
            return .{ .failure = try records.ParseFailure.init(allocator, "field `secret`: expected a string", .{}) };
        const index = records.jsonGetInt(u32, object, "index") orelse
            return .{ .failure = try records.ParseFailure.init(allocator, "field `index`: expected an integer", .{}) };
        const rpm_limit = records.jsonGetInt(u32, object, "rpmLimit") orelse
            return .{ .failure = try records.ParseFailure.init(allocator, "field `rpmLimit`: expected an integer", .{}) };

        return .{ .value = .{
            .index = index,
            .secret = try records.dupe(allocator, secret),
            .rpm_limit = rpm_limit,
        } };
    }

    pub fn toJson(self: *const ChannelKey, jw: *std.json.Stringify) !void {
        try jw.beginObject();
        try jw.objectField("index");
        try jw.write(self.index);
        try jw.objectField("secret");
        try jw.write(self.secret);
        try jw.objectField("rpmLimit");
        try jw.write(self.rpm_limit);
        try jw.endObject();
    }
};

/// 解析 `keys` 数组；任何失败路径都释放已解析的条目（以值返回的失败也不例外）。
fn parseKeys(
    allocator: Allocator,
    array: std.json.Array,
) Allocator.Error!records.ParseOutcome([]ChannelKey) {
    const items = try allocator.alloc(ChannelKey, array.items.len);
    var filled: usize = 0;
    errdefer {
        for (items[0..filled]) |*key| key.deinit(allocator);
        allocator.free(items);
    }

    for (array.items, 0..) |item, index| {
        const outcome = try ChannelKey.fromJsonValue(allocator, item);
        switch (outcome) {
            .value => |key| {
                items[index] = key;
                filled += 1;
            },
            .failure => |failure| {
                for (items[0..filled]) |*key| key.deinit(allocator);
                allocator.free(items);
                return .{ .failure = failure };
            },
        }
    }

    return .{ .value = items };
}

/// 解析 `groups` 字符串数组；失败时释放已复制的字符串。
fn parseGroups(
    allocator: Allocator,
    array: std.json.Array,
) Allocator.Error!records.ParseOutcome([]const []const u8) {
    var items: std.ArrayListUnmanaged([]const u8) = .empty;
    var committed = false;
    defer if (!committed) {
        for (items.items) |item| records.free(allocator, item);
        items.deinit(allocator);
    };

    for (array.items) |item| {
        const text = switch (item) {
            .string => |inner| inner,
            else => return .{ .failure = try records.ParseFailure.init(
                allocator,
                "field `groups`: expected strings",
                .{},
            ) },
        };
        const owned = try records.dupe(allocator, text);
        errdefer records.free(allocator, owned);
        try items.append(allocator, owned);
    }

    const slice = try items.toOwnedSlice(allocator);
    committed = true;

    return .{ .value = slice };
}

/// 上游渠道：派发可以选择的、外部提供方的访问点。
///
/// 有意的差异：多个 key 拆成 `keys` 列表，派发粒度是 key 而不是渠道。
pub const ChannelRecord = struct {
    meta: records.SyncMeta,
    name: []const u8,
    /// 提供方协议族："openai" | "claude" | "gemini" | "passthrough"（小写）。
    provider_type: []const u8,
    base_url: []const u8,
    /// 该渠道可用的一组上游凭据（`key_index` 是这个列表的下标；派发按 index 选择）。
    keys: []ChannelKey,
    /// 渠道级最大并发（边缘本地 Semaphore 的容量来源）。
    max_concurrency: u32,
    /// 1 启用 / 2 手动禁用 / 3 自动熔断（由健康观测驱动、中心聚合决定）。
    status: u8,
    /// 该渠道可见/可用的组；对应 `GroupRecord.id`。
    groups: []const []const u8,
    /// 渠道级覆盖项（见 [`ChannelSettings`]）。
    settings: ChannelSettings = .{},

    pub fn deinit(self: *const ChannelRecord, allocator: Allocator) void {
        self.meta.deinit(allocator);
        records.free(allocator, self.name);
        records.free(allocator, self.provider_type);
        records.free(allocator, self.base_url);
        for (self.keys) |*key| key.deinit(allocator);
        allocator.free(self.keys);
        records.freeList(allocator, self.groups);
        self.settings.deinit(allocator);
    }

    pub fn deepDupe(self: ChannelRecord, allocator: Allocator) Allocator.Error!ChannelRecord {
        var out = ChannelRecord{
            .meta = try self.meta.deepDupe(allocator),
            .name = "",
            .provider_type = "",
            .base_url = "",
            .keys = &.{},
            .max_concurrency = self.max_concurrency,
            .status = self.status,
            .groups = &.{},
        };
        errdefer out.deinit(allocator);

        out.name = try records.dupe(allocator, self.name);
        out.provider_type = try records.dupe(allocator, self.provider_type);
        out.base_url = try records.dupe(allocator, self.base_url);

        var filled: usize = 0;
        const keys = blk: {
            const allocated = try allocator.alloc(ChannelKey, self.keys.len);
            errdefer {
                for (allocated[0..filled]) |*key| key.deinit(allocator);
                allocator.free(allocated);
            }
            for (self.keys, 0..) |key, index| {
                allocated[index] = try key.dupe(allocator);
                filled += 1;
            }
            break :blk allocated;
        };

        out.keys = keys;
        out.groups = try records.dupeList(allocator, self.groups);
        out.settings = try self.settings.deepDupe(allocator);

        return out;
    }

    pub fn fromJson(allocator: Allocator, text: []const u8) Allocator.Error!records.ParseOutcome(ChannelRecord) {
        var document = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch |err| {
            return .{ .failure = try records.ParseFailure.init(allocator, "invalid channel record: {s}", .{@errorName(err)}) };
        };
        defer document.deinit();

        return fromJsonValue(allocator, document.value);
    }

    pub fn fromJsonValue(allocator: Allocator, value: std.json.Value) Allocator.Error!records.ParseOutcome(ChannelRecord) {
        const object = switch (value) {
            .object => |inner| inner,
            else => return .{ .failure = try records.ParseFailure.init(allocator, "channel: expected a JSON object", .{}) },
        };

        const meta_outcome = try records.SyncMeta.fromJsonValue(allocator, object.get("meta") orelse
            return .{ .failure = try records.ParseFailure.init(allocator, "field `meta`: missing", .{}) });
        const meta = switch (meta_outcome) {
            .value => |inner| inner,
            .failure => |failure| return .{ .failure = failure },
        };

        var name: []const u8 = "";
        var provider_type: []const u8 = "";
        var base_url: []const u8 = "";
        var keys: []ChannelKey = &.{};
        var groups: []const []const u8 = &.{};
        var settings = ChannelSettings{};
        // 任何以值返回的 ParseFailure 都必须释放已经解析出的部分。
        var committed = false;
        defer if (!committed) {
            meta.deinit(allocator);
            records.free(allocator, name);
            records.free(allocator, provider_type);
            records.free(allocator, base_url);
            for (keys) |*key| key.deinit(allocator);
            allocator.free(keys);
            records.freeList(allocator, groups);
            settings.deinit(allocator);
        };

        name = try records.dupe(allocator, records.jsonGetString(object, "name") orelse
            return .{ .failure = try records.ParseFailure.init(allocator, "field `name`: expected a string", .{}) });
        provider_type = try records.dupe(allocator, records.jsonGetString(object, "providerType") orelse
            return .{ .failure = try records.ParseFailure.init(allocator, "field `providerType`: expected a string", .{}) });
        base_url = try records.dupe(allocator, records.jsonGetString(object, "baseUrl") orelse
            return .{ .failure = try records.ParseFailure.init(allocator, "field `baseUrl`: expected a string", .{}) });

        const keys_array = records.jsonGetArray(object, "keys") orelse
            return .{ .failure = try records.ParseFailure.init(allocator, "field `keys`: expected an array", .{}) };
        keys = switch (try parseKeys(allocator, keys_array)) {
            .value => |parsed| parsed,
            .failure => |failure| return .{ .failure = failure },
        };

        const groups_array = records.jsonGetArray(object, "groups") orelse
            return .{ .failure = try records.ParseFailure.init(allocator, "field `groups`: expected an array", .{}) };
        groups = switch (try parseGroups(allocator, groups_array)) {
            .value => |parsed| parsed,
            .failure => |failure| return .{ .failure = failure },
        };

        if (object.get("settings")) |settings_value| {
            settings = switch (try ChannelSettings.fromValue(allocator, settings_value)) {
                .value => |parsed| parsed,
                .failure => |failure| return .{ .failure = failure },
            };
        }

        const max_concurrency = records.jsonGetInt(u32, object, "maxConcurrency") orelse
            return .{ .failure = try records.ParseFailure.init(allocator, "field `maxConcurrency`: expected an integer", .{}) };
        const status = records.jsonGetInt(u8, object, "status") orelse
            return .{ .failure = try records.ParseFailure.init(allocator, "field `status`: expected an integer", .{}) };

        committed = true;

        return .{ .value = .{
            .meta = meta,
            .name = name,
            .provider_type = provider_type,
            .base_url = base_url,
            .keys = keys,
            .max_concurrency = max_concurrency,
            .status = status,
            .groups = groups,
            .settings = settings,
        } };
    }

    pub fn toJson(self: *const ChannelRecord, allocator: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try jw.beginObject();
        try jw.objectField("meta");
        try self.meta.toJson(&jw);
        try jw.objectField("name");
        try jw.write(self.name);
        try jw.objectField("providerType");
        try jw.write(self.provider_type);
        try jw.objectField("baseUrl");
        try jw.write(self.base_url);
        try jw.objectField("keys");
        try jw.beginArray();
        for (self.keys) |*key| try key.toJson(&jw);
        try jw.endArray();
        try jw.objectField("maxConcurrency");
        try jw.write(self.max_concurrency);
        try jw.objectField("status");
        try jw.write(self.status);
        try jw.objectField("groups");
        try records.writeStringList(&jw, self.groups);
        try jw.objectField("settings");
        try self.settings.writeJson(&jw);
        try jw.endObject();

        return allocator.dupe(u8, out.written());
    }
};

test "渠道记录经 json 往返转换" {
    const allocator = std.testing.allocator;
    const text =
        \\{"meta":{"key":"ch-1","schemaVersion":1,"logicalVersion":2,"origin":"center","updatedAt":"2024-01-02T03:04:05Z"},
        \\ "name":"main","providerType":"openai","baseUrl":"https://api.example.com",
        \\ "keys":[{"index":0,"secret":"sk-x","rpmLimit":60}],"maxConcurrency":8,"status":1,
        \\ "groups":["default"],"settings":{"priority":2,"custom":"kept"}}
    ;
    const outcome = try ChannelRecord.fromJson(allocator, text);
    switch (outcome) {
        .value => |record| {
            defer record.deinit(allocator);
            try std.testing.expectEqualStrings("main", record.name);
            try std.testing.expectEqual(@as(usize, 1), record.keys.len);
            try std.testing.expectEqual(@as(u32, 60), record.keys[0].rpm_limit);
            try std.testing.expectEqual(@as(i32, 2), record.settings.priority);
            try std.testing.expectEqualStrings("kept", record.settings.extra.get("custom").?.asString().?);

            const encoded = try record.toJson(allocator);
            defer allocator.free(encoded);
            const round_trip = try ChannelRecord.fromJson(allocator, encoded);
            switch (round_trip) {
                .value => |again| {
                    defer again.deinit(allocator);
                    try std.testing.expectEqualStrings(record.meta.key, again.meta.key);
                    try std.testing.expectEqualStrings("kept", again.settings.extra.get("custom").?.asString().?);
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

const __colocated_test_namespace = @This();

// ---- 从 core/tests/channel_settings.zig 迁入的就近测试 ----
const test_core_tests_channel_settings = struct {
    // `ChannelSettings` —— `ChannelRecord.settings` 的类型化提升（issue #15）。
    //
    // 旧 settings JSON 是任意键的袋子；已知键被提升为带文档默认值的类型化字段，
    // 其余落进 `extra`。目录加载拒绝负 `priority` 与超限 `context_window`，而不是
    // 静默截断。
    //
    // 每个测试的用途 / 场景 / 验收与 Rust 侧注解除逐条对应。

    const std_ct = @import("std");

    const core = @import("../root.zig");

    const records_ct = core.records;

    fn parseValue(allocator: std_ct.mem.Allocator, text: []const u8) !std_ct.json.Parsed(std_ct.json.Value) {
        return std_ct.json.parseFromSlice(std_ct.json.Value, allocator, text, .{});
    }

    // 用途：旧 settings JSON 反序列化时把已知键提升为类型化字段，缺失键用文档
    // 默认值填充。
    // 场景：`{"priority": 7, "context_window": 4096}`，以及完全没有键的对象。
    // 验收：出现的键原样读出；缺失键默认 priority 0、context_window 0、
    // fallback false、tpm_limit 0、空 headers、fallback_key_index null。
    test "已知键反序列化为类型化字段，其余使用默认值" {
        const allocator = std_ct.testing.allocator;

        var document = try parseValue(allocator, "{\"priority\":7,\"context_window\":4096}");
        defer document.deinit();
        const outcome = try records_ct.ChannelSettings.fromValue(allocator, document.value);
        switch (outcome) {
            .value => |settings_value| {
                defer settings_value.deinit(allocator);
                try std_ct.testing.expectEqual(@as(i32, 7), settings_value.priority);
                try std_ct.testing.expectEqual(@as(u64, 4096), settings_value.context_window);
                try std_ct.testing.expect(!settings_value.fallback);
                try std_ct.testing.expectEqual(@as(u32, 0), settings_value.tpm_limit);
                try std_ct.testing.expectEqual(@as(u32, 0), settings_value.headers.count());
                try std_ct.testing.expectEqual(@as(?u32, null), settings_value.fallback_key_index);
            },
            .failure => return error.UnexpectedParseFailure,
        }

        var empty_document = try parseValue(allocator, "{}");
        defer empty_document.deinit();
        const defaults = try records_ct.ChannelSettings.fromValue(allocator, empty_document.value);
        switch (defaults) {
            .value => |settings_value| {
                defer settings_value.deinit(allocator);
                try std_ct.testing.expectEqual(@as(i32, 0), settings_value.priority);
                try std_ct.testing.expectEqual(@as(u64, 0), settings_value.context_window);
                try std_ct.testing.expect(!settings_value.fallback);
                try std_ct.testing.expectEqual(@as(u32, 0), settings_value.tpm_limit);
                try std_ct.testing.expectEqual(@as(?u32, null), settings_value.fallback_key_index);
                try std_ct.testing.expectEqual(@as(usize, 0), settings_value.extra.count());
            },
            .failure => return error.UnexpectedParseFailure,
        }
    }

    // 用途：未知 settings 键不得破坏加载，且必须逐字往返（`extra`/`flatten` 逃生口）。
    // 场景：含已知键与任意未知键（包括嵌套对象）的 settings。
    // 验收：未知键住在 `extra` 里、类型化键不在 `extra` 里，重新序列化发出每个
    // 键且值不变。
    test "未知键存入 extra 并可往返转换" {
        const allocator = std_ct.testing.allocator;
        var document = try parseValue(allocator,
            \\{"priority":1,"custom_header":"whatever","nested":{"a":[1,2]}}
        );
        defer document.deinit();

        const outcome = try records_ct.ChannelSettings.fromValue(allocator, document.value);
        switch (outcome) {
            .value => |settings_value| {
                defer settings_value.deinit(allocator);
                try std_ct.testing.expectEqualStrings("whatever", settings_value.extra.get("custom_header").?.asString().?);
                try std_ct.testing.expect(!settings_value.extra.contains("priority"));

                const nested_raw = try settings_value.extra.get("nested").?.jsonText(allocator);
                defer allocator.free(nested_raw);
                var nested = try parseValue(allocator, nested_raw);
                defer nested.deinit();
                const nested_array = nested.value.object.get("a").?.array;
                try std_ct.testing.expectEqual(@as(usize, 2), nested_array.items.len);

                const reserialized = try settings_value.toJson(allocator);
                defer allocator.free(reserialized);
                var round_trip = try parseValue(allocator, reserialized);
                defer round_trip.deinit();
                const object = round_trip.value.object;
                try std_ct.testing.expectEqualStrings("whatever", object.get("custom_header").?.string);
                try std_ct.testing.expectEqual(@as(i64, 1), object.get("priority").?.integer);
                try std_ct.testing.expectEqual(@as(usize, 2), object.get("nested").?.object.get("a").?.array.items.len);
            },
            .failure => return error.UnexpectedParseFailure,
        }
    }

    // 用途：加载拒绝负 priority，而不是钳到 0。
    // 场景：`{"priority": -3}`。
    // 验收：`validate` 返回点名字段与值的错误。
    test "validate 拒绝负 priority" {
        const allocator = std_ct.testing.allocator;
        var document = try parseValue(allocator, "{\"priority\":-3}");
        defer document.deinit();
        const outcome = try records_ct.ChannelSettings.fromValue(allocator, document.value);
        switch (outcome) {
            .value => |settings_value| {
                defer settings_value.deinit(allocator);
                const message = (try settings_value.validate(allocator)).?;
                defer allocator.free(message);
                try std_ct.testing.expect(std_ct.mem.indexOf(u8, message, "priority") != null);
                try std_ct.testing.expect(std_ct.mem.indexOf(u8, message, "-3") != null);
            },
            .failure => return error.UnexpectedParseFailure,
        }
    }

    // 用途：加载拒绝超过文档上界的 context_window，而不是钳制；上界本身仍接受。
    // 场景：context_window 在 MAX+1 与恰好在 MAX。
    // 验收：超界错误点名键、值、上界；恰在上界校验通过。
    test "validate 拒绝超过上限的 context_window" {
        const allocator = std_ct.testing.allocator;

        var too_big_document = try parseValue(allocator, "{\"context_window\":10000001}");
        defer too_big_document.deinit();
        const too_big = try records_ct.ChannelSettings.fromValue(allocator, too_big_document.value);
        switch (too_big) {
            .value => |settings_value| {
                defer settings_value.deinit(allocator);
                const message = (try settings_value.validate(allocator)).?;
                defer allocator.free(message);
                try std_ct.testing.expect(std_ct.mem.indexOf(u8, message, "context_window") != null);
                try std_ct.testing.expect(std_ct.mem.indexOf(u8, message, "10000001") != null);
                try std_ct.testing.expect(std_ct.mem.indexOf(u8, message, "10000000") != null);
            },
            .failure => return error.UnexpectedParseFailure,
        }

        var at_bound_document = try parseValue(allocator, "{\"context_window\":10000000}");
        defer at_bound_document.deinit();
        const at_bound = try records_ct.ChannelSettings.fromValue(allocator, at_bound_document.value);
        switch (at_bound) {
            .value => |settings_value| {
                defer settings_value.deinit(allocator);
                const validation = try settings_value.validate(allocator);
                try std_ct.testing.expect(validation == null);
            },
            .failure => return error.UnexpectedParseFailure,
        }
    }

    // 用途：类型错误的已知键在解析期被拒绝，而不是静默强转；
    // 错误里点名出错的键。
    // 场景：`priority` 是字符串。
    // 验收：`fromValue` 返回点名 `priority` 的错误。
    test "fromValue 拒绝类型错误的已知键" {
        const allocator = std_ct.testing.allocator;
        var document = try parseValue(allocator, "{\"priority\":\"high\"}");
        defer document.deinit();
        const outcome = try records_ct.ChannelSettings.fromValue(allocator, document.value);
        switch (outcome) {
            .value => return error.UnexpectedParseSuccess,
            .failure => |failure| {
                defer failure.deinit(allocator);
                try std_ct.testing.expect(std_ct.mem.indexOf(u8, failure.message, "priority") != null);
            },
        }
    }

    // 用途：header 值保持通用 JSON 值 —— 旧袋子读取是宽松的（非字符串值由
    // 消费方跳过，`extra_headers_from_settings`），所以解析不得拒绝。
    // 场景：`headers` 带一个非字符串值。
    // 验收：`fromValue` 把值逐字保留在类型化 `headers` map 里。
    test "headers 保留宽松的 json 值" {
        const allocator = std_ct.testing.allocator;
        var document = try parseValue(allocator, "{\"headers\":{\"X-Key\":7}}");
        defer document.deinit();
        const outcome = try records_ct.ChannelSettings.fromValue(allocator, document.value);
        switch (outcome) {
            .value => |settings_value| {
                defer settings_value.deinit(allocator);
                const header = settings_value.headers.get("X-Key").?;
                try std_ct.testing.expect(header.asString() == null);
                const raw = try header.jsonText(allocator);
                defer allocator.free(raw);
                try std_ct.testing.expectEqualStrings("7", raw);
            },
            .failure => return error.UnexpectedParseFailure,
        }
    }
};
test {
    std.testing.refAllDecls(test_core_tests_channel_settings);
}
