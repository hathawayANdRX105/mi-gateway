//! 身份记录 —— 用户与 API token。
//!
//! 参考：new-api internal/identity、one-api user/token 表、07-database-schema.md 领域二。

const std = @import("std");
const records = @import("../records.zig");
const Allocator = std.mem.Allocator;

/// 用户。
///
/// `quota` 沿用 new-api 语义（最小内部计费单位，`500_000` = $1）。
pub const UserRecord = struct {
    meta: records.SyncMeta,
    username: []const u8,
    display_name: []const u8,
    email: []const u8,
    /// 剩余额度（内部单位）。
    quota: i64,
    /// 已消费额度。
    used_quota: i64,
    request_count: u64,
    group: []const u8,
    /// 1 启用 / 2 禁用（对齐 new-api）。
    status: u8,
    /// 1 用户 / 10 管理员 / 100 root。
    role: u16,
    /// 用户创建时间。
    created_at: records.DateTime,

    pub fn deinit(self: *const UserRecord, allocator: Allocator) void {
        self.meta.deinit(allocator);
        records.free(allocator, self.username);
        records.free(allocator, self.display_name);
        records.free(allocator, self.email);
        records.free(allocator, self.group);
    }

    pub fn deepDupe(self: UserRecord, allocator: Allocator) Allocator.Error!UserRecord {
        var out = UserRecord{
            .meta = try self.meta.deepDupe(allocator),
            .username = "",
            .display_name = "",
            .email = "",
            .quota = self.quota,
            .used_quota = self.used_quota,
            .request_count = self.request_count,
            .group = "",
            .status = self.status,
            .role = self.role,
            .created_at = self.created_at,
        };
        errdefer out.deinit(allocator);

        out.username = try records.dupe(allocator, self.username);
        out.display_name = try records.dupe(allocator, self.display_name);
        out.email = try records.dupe(allocator, self.email);
        out.group = try records.dupe(allocator, self.group);

        return out;
    }

    pub fn fromJson(allocator: Allocator, text: []const u8) Allocator.Error!records.ParseOutcome(UserRecord) {
        var document = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch |err| {
            return records.failOutcome(UserRecord, allocator, "invalid user record: {s}", .{@errorName(err)});
        };
        defer document.deinit();

        return fromJsonValue(allocator, document.value);
    }

    pub fn fromJsonValue(allocator: Allocator, value: std.json.Value) Allocator.Error!records.ParseOutcome(UserRecord) {
        const object = switch (value) {
            .object => |inner| inner,
            else => return records.failOutcome(UserRecord, allocator, "user: expected a JSON object", .{}),
        };

        const meta_outcome = try records.SyncMeta.fromJsonValue(allocator, object.get("meta") orelse
            return records.failOutcome(UserRecord, allocator, "field `meta`: missing", .{}));
        const meta = switch (meta_outcome) {
            .value => |inner| inner,
            .failure => |failure| return .{ .failure = failure },
        };

        var out = UserRecord{
            .meta = meta,
            .username = "",
            .display_name = "",
            .email = "",
            .quota = 0,
            .used_quota = 0,
            .request_count = 0,
            .group = "",
            .status = 0,
            .role = 0,
            .created_at = records.DateTime.epoch,
        };
        var committed = false;
        defer if (!committed) out.deinit(allocator);

        out.quota = records.jsonGetInt(i64, object, "quota") orelse
            return records.failOutcome(UserRecord, allocator, "field `quota`: expected an integer", .{});
        out.used_quota = records.jsonGetInt(i64, object, "usedQuota") orelse
            return records.failOutcome(UserRecord, allocator, "field `usedQuota`: expected an integer", .{});
        out.request_count = records.jsonGetInt(u64, object, "requestCount") orelse
            return records.failOutcome(UserRecord, allocator, "field `requestCount`: expected an integer", .{});
        out.status = records.jsonGetInt(u8, object, "status") orelse
            return records.failOutcome(UserRecord, allocator, "field `status`: expected an integer", .{});
        out.role = records.jsonGetInt(u16, object, "role") orelse
            return records.failOutcome(UserRecord, allocator, "field `role`: expected an integer", .{});

        out.username = try records.dupe(allocator, records.jsonGetString(object, "username") orelse
            return records.failOutcome(UserRecord, allocator, "field `username`: expected a string", .{}));
        out.display_name = try records.dupe(allocator, records.jsonGetString(object, "displayName") orelse
            return records.failOutcome(UserRecord, allocator, "field `displayName`: expected a string", .{}));
        out.email = try records.dupe(allocator, records.jsonGetString(object, "email") orelse
            return records.failOutcome(UserRecord, allocator, "field `email`: expected a string", .{}));
        out.group = try records.dupe(allocator, records.jsonGetString(object, "group") orelse
            return records.failOutcome(UserRecord, allocator, "field `group`: expected a string", .{}));
        const created_stamp = records.jsonGetString(object, "createdAt") orelse
            return records.failOutcome(UserRecord, allocator, "field `createdAt`: expected a string", .{});
        out.created_at = records.DateTime.parse(created_stamp) catch
            return records.failOutcome(UserRecord, allocator, "field `createdAt`: invalid RFC3339 timestamp", .{});

        committed = true;

        return .{ .value = out };
    }

    pub fn toJson(self: *const UserRecord, allocator: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try jw.beginObject();
        try jw.objectField("meta");
        try self.meta.toJson(&jw);
        try jw.objectField("username");
        try jw.write(self.username);
        try jw.objectField("displayName");
        try jw.write(self.display_name);
        try jw.objectField("email");
        try jw.write(self.email);
        try jw.objectField("quota");
        try jw.write(self.quota);
        try jw.objectField("usedQuota");
        try jw.write(self.used_quota);
        try jw.objectField("requestCount");
        try jw.write(self.request_count);
        try jw.objectField("group");
        try jw.write(self.group);
        try jw.objectField("status");
        try jw.write(self.status);
        try jw.objectField("role");
        try jw.write(self.role);
        try jw.objectField("createdAt");
        var stamp_buffer: [40]u8 = undefined;
        try jw.write(try self.created_at.formatInto(&stamp_buffer));
        try jw.endObject();

        return allocator.dupe(u8, out.written());
    }
};

/// 前端/客户端调用 API 使用的 token（sk-...）。
pub const TokenRecord = struct {
    meta: records.SyncMeta,
    /// 指向 `UserRecord.meta.key`。
    user_key: []const u8,
    name: []const u8,
    /// SHA-256(明文 key)。明文只在创建响应里出现一次；契约层从不存明文。
    key_hash: []const u8,
    /// 掩码预览 "sk-ab****ef"（列表展示用；无需解密）。
    key_preview: []const u8,
    /// token 固定分组；None = 跟随用户分组（new-api token 分组语义）。
    group: ?[]const u8,
    /// token 专属额度上限；`unlimited_quota` = true 时忽略。
    quota: i64,
    unlimited_quota: bool,
    used_quota: i64,
    /// 可选过期时间。
    expires_at: ?records.DateTime,
    status: u8,

    pub fn deinit(self: *const TokenRecord, allocator: Allocator) void {
        self.meta.deinit(allocator);
        records.free(allocator, self.user_key);
        records.free(allocator, self.name);
        records.free(allocator, self.key_hash);
        records.free(allocator, self.key_preview);
        records.freeOpt(allocator, self.group);
    }

    pub fn deepDupe(self: TokenRecord, allocator: Allocator) Allocator.Error!TokenRecord {
        var out = TokenRecord{
            .meta = try self.meta.deepDupe(allocator),
            .user_key = "",
            .name = "",
            .key_hash = "",
            .key_preview = "",
            .group = null,
            .quota = self.quota,
            .unlimited_quota = self.unlimited_quota,
            .used_quota = self.used_quota,
            .expires_at = self.expires_at,
            .status = self.status,
        };
        errdefer out.deinit(allocator);

        out.user_key = try records.dupe(allocator, self.user_key);
        out.name = try records.dupe(allocator, self.name);
        out.key_hash = try records.dupe(allocator, self.key_hash);
        out.key_preview = try records.dupe(allocator, self.key_preview);
        out.group = try records.dupeOpt(allocator, self.group);

        return out;
    }

    pub fn fromJson(allocator: Allocator, text: []const u8) Allocator.Error!records.ParseOutcome(TokenRecord) {
        var document = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch |err| {
            return records.failOutcome(TokenRecord, allocator, "invalid token record: {s}", .{@errorName(err)});
        };
        defer document.deinit();

        return fromJsonValue(allocator, document.value);
    }

    pub fn fromJsonValue(allocator: Allocator, value: std.json.Value) Allocator.Error!records.ParseOutcome(TokenRecord) {
        const object = switch (value) {
            .object => |inner| inner,
            else => return records.failOutcome(TokenRecord, allocator, "token: expected a JSON object", .{}),
        };

        const meta_outcome = try records.SyncMeta.fromJsonValue(allocator, object.get("meta") orelse
            return records.failOutcome(TokenRecord, allocator, "field `meta`: missing", .{}));
        const meta = switch (meta_outcome) {
            .value => |inner| inner,
            .failure => |failure| return .{ .failure = failure },
        };

        var out = TokenRecord{
            .meta = meta,
            .user_key = "",
            .name = "",
            .key_hash = "",
            .key_preview = "",
            .group = null,
            .quota = 0,
            .unlimited_quota = false,
            .used_quota = 0,
            .expires_at = null,
            .status = 0,
        };
        var committed = false;
        defer if (!committed) out.deinit(allocator);

        out.quota = records.jsonGetInt(i64, object, "quota") orelse
            return records.failOutcome(TokenRecord, allocator, "field `quota`: expected an integer", .{});
        out.unlimited_quota = records.jsonGetBool(object, "unlimitedQuota") orelse
            return records.failOutcome(TokenRecord, allocator, "field `unlimitedQuota`: expected a boolean", .{});
        out.used_quota = records.jsonGetInt(i64, object, "usedQuota") orelse
            return records.failOutcome(TokenRecord, allocator, "field `usedQuota`: expected an integer", .{});
        out.status = records.jsonGetInt(u8, object, "status") orelse
            return records.failOutcome(TokenRecord, allocator, "field `status`: expected an integer", .{});

        out.user_key = try records.dupe(allocator, records.jsonGetString(object, "userKey") orelse
            return records.failOutcome(TokenRecord, allocator, "field `userKey`: expected a string", .{}));
        out.name = try records.dupe(allocator, records.jsonGetString(object, "name") orelse
            return records.failOutcome(TokenRecord, allocator, "field `name`: expected a string", .{}));
        out.key_hash = try records.dupe(allocator, records.jsonGetString(object, "keyHash") orelse
            return records.failOutcome(TokenRecord, allocator, "field `keyHash`: expected a string", .{}));
        out.key_preview = try records.dupe(allocator, records.jsonGetString(object, "keyPreview") orelse
            return records.failOutcome(TokenRecord, allocator, "field `keyPreview`: expected a string", .{}));
        out.group = try records.dupeOpt(allocator, records.jsonGetString(object, "group"));
        if (records.jsonGetString(object, "expiresAt")) |stamp| {
            out.expires_at = records.DateTime.parse(stamp) catch
                return records.failOutcome(TokenRecord, allocator, "field `expiresAt`: invalid RFC3339 timestamp", .{});
        }

        committed = true;

        return .{ .value = out };
    }

    pub fn toJson(self: *const TokenRecord, allocator: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try jw.beginObject();
        try jw.objectField("meta");
        try self.meta.toJson(&jw);
        try jw.objectField("userKey");
        try jw.write(self.user_key);
        try jw.objectField("name");
        try jw.write(self.name);
        try jw.objectField("keyHash");
        try jw.write(self.key_hash);
        try jw.objectField("keyPreview");
        try jw.write(self.key_preview);
        try jw.objectField("group");
        try jw.write(self.group);
        try jw.objectField("quota");
        try jw.write(self.quota);
        try jw.objectField("unlimitedQuota");
        try jw.write(self.unlimited_quota);
        try jw.objectField("usedQuota");
        try jw.write(self.used_quota);
        try jw.objectField("expiresAt");
        if (self.expires_at) |expiry| {
            var stamp_buffer: [40]u8 = undefined;
            try jw.write(try expiry.formatInto(&stamp_buffer));
        } else {
            try jw.write(@as(?[]const u8, null));
        }
        try jw.objectField("status");
        try jw.write(self.status);
        try jw.endObject();

        return allocator.dupe(u8, out.written());
    }
};

test "用户记录解码并重新编码" {
    const allocator = std.testing.allocator;
    const text =
        \\{"meta":{"key":"u-1","schemaVersion":1,"logicalVersion":1,"origin":"center","updatedAt":"2024-03-04T05:06:07Z"},
        \\ "username":"alice","displayName":"Alice","email":"a@example.com","quota":500000,"usedQuota":1000,
        \\ "requestCount":3,"group":"default","status":1,"role":1,"createdAt":"2024-01-01T00:00:00Z"}
    ;
    const outcome = try UserRecord.fromJson(allocator, text);
    switch (outcome) {
        .value => |user| {
            defer user.deinit(allocator);
            try std.testing.expectEqualStrings("alice", user.username);
            try std.testing.expectEqual(@as(i64, 500_000), user.quota);
            try std.testing.expectEqual(@as(u64, 3), user.request_count);
            const encoded = try user.toJson(allocator);
            defer allocator.free(encoded);
            const again = try UserRecord.fromJson(allocator, encoded);
            switch (again) {
                .value => |round_trip| {
                    defer round_trip.deinit(allocator);
                    try std.testing.expectEqualStrings(user.email, round_trip.email);
                    try std.testing.expectEqual(user.created_at.unix_ms, round_trip.created_at.unix_ms);
                },
                .failure => return error.UnexpectedParseFailure,
            }
        },
        .failure => return error.UnexpectedParseFailure,
    }
}
