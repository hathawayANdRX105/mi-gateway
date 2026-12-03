//! # records — 数据面领域词汇
//!
//! 存储无关的记录：渠道目录项、路由单元、身份与用量事件。消费方持久化层
//! 把这些映射到自己的表；这里不认识任何数据库。
//!
//! Rust 原 crate 用 serde 派生每个记录的 (de)serialization；Zig 侧没有 serde，
//! 因此每个记录自带 `fromJson` / `toJson`，逐字段映射 **camelCase 线上键名**，
//! 语义与 serde 的 `#[serde(rename_all = "camelCase")]` 一致（缺省字段用文档默认值，
//! 未知键忽略）。字符串一律复制进调用方传入的 allocator，`deinit` 负责释放，
//! 所有权因此是显式的——这是 Rust `String`/`Vec` 所有权在 Zig 下的对应物。
//!
//! ## 子模块
//!
//! | 子模块 | 内容 |
//! |---|---|
//! | [`channel`]  | 上游渠道 + 凭据 |
//! | [`routing`]  | 用户组 + 内存派发单元（从不持久化）|
//! | [`identity`] | 用户 + API token |
//! | [`usage`]    | 交给消费方 settle sink 的计量事件 |

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const channel = @import("records/channel.zig");
pub const identity = @import("records/identity.zig");
pub const routing = @import("records/routing.zig");
pub const usage = @import("records/usage.zig");

pub const ChannelKey = channel.ChannelKey;
pub const ChannelRecord = channel.ChannelRecord;
pub const ChannelSettings = channel.ChannelSettings;
pub const max_context_window = channel.max_context_window;
pub const TokenRecord = identity.TokenRecord;
pub const UserRecord = identity.UserRecord;
pub const GroupRecord = routing.GroupRecord;
pub const RouteUnitRecord = routing.RouteUnitRecord;
pub const UsageEvent = usage.UsageEvent;

// ============================================================================
// ParseFailure / ParseOutcome — serde 错误消息的 Zig 对应物
// ============================================================================

/// 一次解析失败：带人类可读原因的堆分配消息（调用方 `deinit`）。
///
/// Rust 的 `Result<T, serde_json::Error>` 在 Zig 里不能塞进 `error` 集（Zig 的
/// error 不携带负载），所以失败以值的形式返回，消息本身保真。
pub const ParseFailure = struct {
    message: []u8,

    pub fn init(allocator: Allocator, comptime fmt: []const u8, args: anytype) Allocator.Error!ParseFailure {
        return .{ .message = try std.fmt.allocPrint(allocator, fmt, args) };
    }

    pub fn deinit(self: *const ParseFailure, allocator: Allocator) void {
        allocator.free(self.message);
    }

    pub fn text(self: *const ParseFailure) []const u8 {
        return self.message;
    }
};

/// `Result<T, ParseFailure>` 的 Zig 形状。
pub fn ParseOutcome(comptime T: type) type {
    return union(enum) {
        value: T,
        failure: ParseFailure,

        pub fn deinit(self: *@This(), allocator: Allocator) void {
            switch (self.*) {
                .value => |value| {
                    var copy = value;
                    deinitValue(T, &copy, allocator);
                },
                .failure => |failure| {
                    var copy = failure;
                    copy.deinit(allocator);
                },
            }
        }
    };
}

/// 便捷构造函数：把格式化后的原因包成失败结果。
pub fn failOutcome(comptime T: type, allocator: Allocator, comptime fmt: []const u8, args: anytype) Allocator.Error!ParseOutcome(T) {
    return .{ .failure = try ParseFailure.init(allocator, fmt, args) };
}

/// 对拥有资源的记录调用 `deinit`；标量按值处理。
/// 切片可能借用，也可能拥有嵌套资源，必须由调用方显式释放。
pub fn deinitValue(comptime T: type, value: *T, allocator: Allocator) void {
    switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => {
            if (@hasDecl(T, "deinit")) value.deinit(allocator);
        },
        .pointer => @compileError("slice cleanup must be explicit; ParseOutcome(T).deinit cannot infer slice ownership"),
        else => {},
    }
}

/// 对拥有资源的记录调用 `deepDupe` 或 `dupe`；纯值类型直接按值返回。
pub fn dupeValue(comptime T: type, value: T, allocator: Allocator) Allocator.Error!T {
    switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => {
            if (@hasDecl(T, "deepDupe")) return value.deepDupe(allocator);
            if (@hasDecl(T, "dupe")) return value.dupe(allocator);
        },
        else => {},
    }

    return value;
}

// ============================================================================
// DateTime — chrono::DateTime<Utc> 的词汇对应物
// ============================================================================

/// UTC 时间戳，毫秒精度（Rust 侧是 `chrono::DateTime<Utc>`）。
///
/// 线上形状是 RFC3339（`toRfc3339` / `parse`）；毫秒以下的纳秒位在移植中截断
/// ——数据面只用到毫秒级时间。解析时区偏移（`Z` / `±HH:MM`）并归一化到 UTC。
pub const DateTime = struct {
    unix_ms: i64,

    pub const epoch: DateTime = .{ .unix_ms = 0 };

    pub fn fromUnixSeconds(secs: i64) DateTime {
        return .{ .unix_ms = secs * 1000 };
    }

    pub fn toUnixSeconds(self: DateTime) i64 {
        return @divFloor(self.unix_ms, 1000);
    }

    pub fn toRfc3339(self: DateTime, allocator: Allocator) (Allocator.Error || std.fmt.BufPrintError)![]u8 {
        var buffer: [40]u8 = undefined;
        const text = try self.formatInto(&buffer);

        return allocator.dupe(u8, text);
    }

    /// 把 RFC3339 文本写进调用方缓冲区（`toJson` 的热路径不分配）。
    pub fn formatInto(self: DateTime, buffer: []u8) std.fmt.BufPrintError![]const u8 {
        const secs = @divFloor(self.unix_ms, 1000);
        const millis: u32 = @intCast(@mod(self.unix_ms, 1000));
        const days = @divFloor(secs, 86_400);
        const second_of_day = @mod(secs, 86_400);
        const civil = civilFromDays(days);
        const hour: u32 = @intCast(@divFloor(second_of_day, 3600));
        const minute: u32 = @intCast(@divFloor(@mod(second_of_day, 3600), 60));
        const second: u32 = @intCast(@mod(second_of_day, 60));

        // 0.17 的整数格式说明符会给带宽度说明的有符号正数加 `+`，年份单独无符号格式化。
        var year_buffer: [8]u8 = undefined;
        const year_text = try formatYear(civil.year, &year_buffer);

        if (millis == 0) {
            return std.fmt.bufPrint(buffer, "{s}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
                year_text, civil.month, civil.day, hour, minute, second,
            });
        }
        return std.fmt.bufPrint(buffer, "{s}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
            year_text, civil.month, civil.day, hour, minute, second, millis,
        });
    }

    fn formatYear(year: i64, buffer: []u8) std.fmt.BufPrintError![]const u8 {
        if (year < 0) {
            return std.fmt.bufPrint(buffer, "-{d:0>4}", .{@as(u32, @intCast(-year))});
        }
        return std.fmt.bufPrint(buffer, "{d:0>4}", .{@as(u32, @intCast(year))});
    }

    pub const ParseError = error{InvalidDateTime};

    /// 解析 RFC3339 时间戳（`YYYY-MM-DDTHH:MM:SS[.fff][Z|±HH:MM]`）。
    pub fn parse(text: []const u8) ParseError!DateTime {
        if (text.len < 20) return error.InvalidDateTime;
        const year = std.fmt.parseInt(i64, text[0..4], 10) catch return error.InvalidDateTime;
        if (text[4] != '-') return error.InvalidDateTime;
        const month = std.fmt.parseInt(u32, text[5..7], 10) catch return error.InvalidDateTime;
        if (text[7] != '-') return error.InvalidDateTime;
        const day = std.fmt.parseInt(u32, text[8..10], 10) catch return error.InvalidDateTime;
        if (text[10] != 'T' and text[10] != 't' and text[10] != ' ') return error.InvalidDateTime;
        const hour = std.fmt.parseInt(u32, text[11..13], 10) catch return error.InvalidDateTime;
        if (text[13] != ':') return error.InvalidDateTime;
        const minute = std.fmt.parseInt(u32, text[14..16], 10) catch return error.InvalidDateTime;
        if (text[16] != ':') return error.InvalidDateTime;
        const second = std.fmt.parseInt(u32, text[17..19], 10) catch return error.InvalidDateTime;
        if (month < 1 or month > 12 or day < 1 or day > 31) return error.InvalidDateTime;
        if (hour > 23 or minute > 59 or second > 60) return error.InvalidDateTime;

        // 小数秒截到毫秒；多余数字仍须消费，但不能抬高精度。
        var index: usize = 19;
        var millis: u32 = 0;
        if (index < text.len and (text[index] == '.' or text[index] == ',')) {
            index += 1;
            var digits: u32 = 0;
            while (index < text.len and std.ascii.isDigit(text[index])) : (index += 1) {
                if (digits < 3) {
                    millis = millis * 10 + (text[index] - '0');
                    digits += 1;
                }
            }
            if (digits == 0) return error.InvalidDateTime;
            while (digits < 3) : (digits += 1) millis *= 10;
        }

        if (index >= text.len) return error.InvalidDateTime;
        var offset_seconds: i64 = 0;
        switch (text[index]) {
            'Z', 'z' => index += 1,
            '+', '-' => |sign| {
                if (index + 6 > text.len) return error.InvalidDateTime;
                const offset_hour = std.fmt.parseInt(u32, text[index + 1 .. index + 3], 10) catch return error.InvalidDateTime;
                if (text[index + 3] != ':') return error.InvalidDateTime;
                const offset_minute = std.fmt.parseInt(u32, text[index + 4 .. index + 6], 10) catch return error.InvalidDateTime;
                offset_seconds = @as(i64, offset_hour) * 3600 + @as(i64, offset_minute) * 60;
                if (sign == '-') offset_seconds = -offset_seconds;
                index += 6;
            },
            else => return error.InvalidDateTime,
        }
        if (index != text.len) return error.InvalidDateTime;

        const days = daysFromCivil(year, month, day);
        const seconds = days * 86_400 + @as(i64, hour) * 3600 + @as(i64, minute) * 60 + @as(i64, second) - offset_seconds;
        return .{ .unix_ms = seconds * 1000 + @as(i64, millis) };
    }
};

const Civil = struct { year: i64, month: u32, day: u32 };

/// Howard Hinnant 的 days-from-civil（前推格里高利历，1970-01-01 = day 0）。
fn daysFromCivil(year_in: i64, month_in: u32, day_in: u32) i64 {
    const year = if (month_in <= 2) year_in - 1 else year_in;
    const era = @divFloor(year, 400);
    const year_of_era = year - era * 400;
    const month: i64 = @intCast(month_in);
    const month_prime = if (month > 2) month - 3 else month + 9;
    const day_of_year = @divFloor(153 * month_prime + 2, 5) + @as(i64, @intCast(day_in)) - 1;
    const day_of_era = year_of_era * 365 + @divFloor(year_of_era, 4) - @divFloor(year_of_era, 100) + day_of_year;
    return era * 146_097 + day_of_era - 719_468;
}

/// civil-from-days 的逆变换。
fn civilFromDays(days_in: i64) Civil {
    const z = days_in + 719_468;
    const era = @divFloor(z, 146_097);
    const day_of_era = z - era * 146_097;
    const year_of_era = @divFloor(day_of_era - @divFloor(day_of_era, 1460) + @divFloor(day_of_era, 36_524) - @divFloor(day_of_era, 146_096), 365);
    const year = year_of_era + era * 400;
    const day_of_year = day_of_era - (365 * year_of_era + @divFloor(year_of_era, 4) - @divFloor(year_of_era, 100));
    const month_prime = @divFloor(5 * day_of_year + 2, 153);
    const day = day_of_year - @divFloor(153 * month_prime + 2, 5) + 1;
    const month = if (month_prime < 10) month_prime + 3 else month_prime - 9;
    return .{
        .year = if (month <= 2) year + 1 else year,
        .month = @intCast(month),
        .day = @intCast(day),
    };
}

// ============================================================================
// 所有权辅助
// ============================================================================

pub fn dupe(allocator: Allocator, text: []const u8) Allocator.Error![]const u8 {
    return allocator.dupe(u8, text);
}

pub fn dupeOpt(allocator: Allocator, text: ?[]const u8) Allocator.Error!?[]const u8 {
    return if (text) |value| try dupe(allocator, value) else null;
}

pub fn free(allocator: Allocator, text: []const u8) void {
    allocator.free(text);
}

pub fn freeOpt(allocator: Allocator, text: ?[]const u8) void {
    if (text) |value| free(allocator, value);
}

pub fn dupeList(allocator: Allocator, items: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try allocator.alloc([]const u8, items.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |item| free(allocator, item);
        allocator.free(out);
    }

    for (items, 0..) |item, index| {
        out[index] = try dupe(allocator, item);
        filled += 1;
    }

    return out;
}

pub fn freeList(allocator: Allocator, items: []const []const u8) void {
    for (items) |item| free(allocator, item);
    allocator.free(items);
}

/// 复制一个 “键 → 原始 JSON 文本” 的 map（ChannelSettings.headers/extra 用）。
pub fn dupeRawMap(
    allocator: Allocator,
    source: *const std.StringHashMapUnmanaged([]const u8),
) Allocator.Error!std.StringHashMapUnmanaged([]const u8) {
    var out: std.StringHashMapUnmanaged([]const u8) = .empty;
    errdefer freeRawMap(allocator, &out);
    var iterator = source.iterator();
    while (iterator.next()) |entry| {
        const key = try dupe(allocator, entry.key_ptr.*);
        errdefer free(allocator, key);
        const value = try dupe(allocator, entry.value_ptr.*);
        errdefer free(allocator, value);

        // put 成功后，键和值的所有权一起交给 out。
        try out.put(allocator, key, value);
    }
    return out;
}

pub fn freeRawMap(allocator: Allocator, map: *std.StringHashMapUnmanaged([]const u8)) void {
    var iterator = map.iterator();
    while (iterator.next()) |entry| {
        free(allocator, entry.key_ptr.*);
        free(allocator, entry.value_ptr.*);
    }
    map.deinit(allocator);
}

// ============================================================================
// JSON 读取辅助
// ============================================================================

pub fn jsonGetString(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

pub fn jsonGetObject(object: std.json.ObjectMap, key: []const u8) ?std.json.ObjectMap {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .object => |inner| inner,
        else => null,
    };
}

pub fn jsonGetArray(object: std.json.ObjectMap, key: []const u8) ?std.json.Array {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .array => |inner| inner,
        else => null,
    };
}

pub fn jsonGetBool(object: std.json.ObjectMap, key: []const u8) ?bool {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .bool => |inner| inner,
        else => null,
    };
}

pub fn jsonGetFloat(object: std.json.ObjectMap, key: []const u8) ?f64 {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .float => |inner| inner,
        .integer => |inner| @floatFromInt(inner),
        else => null,
    };
}

/// 整数读取：只接受 JSON 整数（与 serde 对整数类型拒绝浮点的行为一致）。
pub fn jsonGetInt(comptime T: type, object: std.json.ObjectMap, key: []const u8) ?T {
    const value = object.get(key) orelse return null;
    const raw: i64 = switch (value) {
        .integer => |inner| inner,
        .number_string => |text| std.fmt.parseInt(i64, text, 10) catch return null,
        else => return null,
    };

    return std.math.cast(T, raw);
}

/// 把任意 JSON 值序列化成原始 JSON 文本（未知键的原样保留）。
pub fn jsonRaw(allocator: Allocator, value: std.json.Value) Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(allocator, value, .{});
}

/// 把一串字符串写成 JSON 数组。
pub fn writeStringList(jw: *std.json.Stringify, items: []const []const u8) !void {
    try jw.beginArray();

    for (items) |item| try jw.write(item);

    try jw.endArray();
}

/// 把 “键 → 原始 JSON 文本” 的 map 逐项写进当前对象。
pub fn writeRawMap(jw: *std.json.Stringify, map: *const std.StringHashMapUnmanaged([]const u8)) !void {
    var iterator = map.iterator();
    while (iterator.next()) |entry| {
        try jw.objectField(entry.key_ptr.*);
        try jw.beginWriteRaw();
        try jw.writer.writeAll(entry.value_ptr.*);
        jw.endWriteRaw();
    }
}

// ============================================================================
// SyncMeta — 每个目录记录的元数据信封
// ============================================================================

/// 每个目录记录的元数据信封。
///
/// - `key`：逻辑主键（字符串形式，PG 与边缘存储统一编码）；
/// - `logical_version`：记录自身的单调版本，每次变更递增；
/// - `origin`：首次创建该记录的节点（"center" 表示中心下发配置）。
///
/// 消费方自己的持久化身份（存储键、schema 版本、更新时间戳）不属于这个信封：
/// 这里是引擎读取并匹配的东西（主要是 `key`），`origin` 标明构建记录的产出方。
pub const SyncMeta = struct {
    key: []const u8,
    schema_version: u32,
    logical_version: u64,
    origin: []const u8,
    updated_at: DateTime,

    pub fn deinit(self: *const SyncMeta, allocator: Allocator) void {
        free(allocator, self.key);
        free(allocator, self.origin);
    }

    pub fn deepDupe(self: SyncMeta, allocator: Allocator) Allocator.Error!SyncMeta {
        const key = try dupe(allocator, self.key);
        errdefer free(allocator, key);

        const origin = try dupe(allocator, self.origin);

        return .{
            .key = key,
            .schema_version = self.schema_version,
            .logical_version = self.logical_version,
            .origin = origin,
            .updated_at = self.updated_at,
        };
    }

    pub fn fromJsonValue(allocator: Allocator, value: std.json.Value) Allocator.Error!ParseOutcome(SyncMeta) {
        const object = switch (value) {
            .object => |inner| inner,
            else => return .{ .failure = try ParseFailure.init(allocator, "meta: expected a JSON object", .{}) },
        };

        const key = jsonGetString(object, "key") orelse
            return .{ .failure = try ParseFailure.init(allocator, "field `key`: expected a string", .{}) };
        const origin = jsonGetString(object, "origin") orelse
            return .{ .failure = try ParseFailure.init(allocator, "field `origin`: expected a string", .{}) };
        const updated_raw = jsonGetString(object, "updatedAt") orelse
            return .{ .failure = try ParseFailure.init(allocator, "field `updatedAt`: expected a string", .{}) };
        const updated_at = DateTime.parse(updated_raw) catch
            return .{ .failure = try ParseFailure.init(allocator, "field `updatedAt`: invalid RFC3339 timestamp", .{}) };

        const owned_key = try dupe(allocator, key);
        errdefer free(allocator, owned_key);
        const owned_origin = try dupe(allocator, origin);
        errdefer free(allocator, owned_origin);

        return .{ .value = .{
            .key = owned_key,
            .schema_version = jsonGetInt(u32, object, "schemaVersion") orelse 0,
            .logical_version = jsonGetInt(u64, object, "logicalVersion") orelse 0,
            .origin = owned_origin,
            .updated_at = updated_at,
        } };
    }

    pub fn toJson(self: *const SyncMeta, jw: *std.json.Stringify) !void {
        try jw.beginObject();
        try jw.objectField("key");
        try jw.write(self.key);
        try jw.objectField("schemaVersion");
        try jw.write(self.schema_version);
        try jw.objectField("logicalVersion");
        try jw.write(self.logical_version);
        try jw.objectField("origin");
        try jw.write(self.origin);
        try jw.objectField("updatedAt");
        var stamp_buffer: [40]u8 = undefined;
        try jw.write(try self.updated_at.formatInto(&stamp_buffer));
        try jw.endObject();
    }
};

test "DateTime 经 rfc3339 往返转换" {
    const allocator = std.testing.allocator;
    const original = DateTime{ .unix_ms = 1_700_000_000_123 };
    const text = try original.toRfc3339(allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("2023-11-14T22:13:20.123Z", text);
    const parsed = try DateTime.parse(text);
    try std.testing.expectEqual(original.unix_ms, parsed.unix_ms);
    const plain = try DateTime.parse("1970-01-01T00:00:00Z");
    try std.testing.expectEqual(@as(i64, 0), plain.unix_ms);
    const offset = try DateTime.parse("1970-01-01T01:00:00+01:00");
    try std.testing.expectEqual(@as(i64, 0), offset.unix_ms);
}

test "SyncMeta 解码 camelCase json" {
    const allocator = std.testing.allocator;
    var doc = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"key":"ch-1","schemaVersion":2,"logicalVersion":9,"origin":"center","updatedAt":"2024-05-06T07:08:09Z"}
    , .{});
    defer doc.deinit();
    const outcome = try SyncMeta.fromJsonValue(allocator, doc.value);
    switch (outcome) {
        .value => |meta| {
            defer meta.deinit(allocator);
            try std.testing.expectEqualStrings("ch-1", meta.key);
            try std.testing.expectEqual(@as(u32, 2), meta.schema_version);
            try std.testing.expectEqual(@as(u64, 9), meta.logical_version);
            try std.testing.expectEqualStrings("center", meta.origin);
        },
        .failure => |failure| {
            defer failure.deinit(allocator);
            return error.UnexpectedParseFailure;
        },
    }
}
