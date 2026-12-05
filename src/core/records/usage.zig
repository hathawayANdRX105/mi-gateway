//! 用量记录 —— 数据面交给消费方的计量事件。
//!
//! 拆分边界：本模块拥有**事件负载**；记录身份（sync key、schema 版本、逻辑版本、
//! origin、时间戳）属于消费方的持久化机制，由 `SettleSink` 实现赋值，不在这里。

const std = @import("std");
const records = @import("../records.zig");
const Allocator = std.mem.Allocator;

/// 一次请求的计量事件（forward 路径产出，消费方持久化）。
///
/// 与持久化 usage-log 记录逐字段线上兼容：消费方的 `SettleSink` 在写入前用它自己的
/// 身份信封（`key`、`schema_version`、`logical_version`、`origin`、`updated_at`）
/// 包住它。
///
/// 新字段必须带兼容默认值：反序列化旧数据面事件的消费方不能因为缺字段而失败。
pub const UsageEvent = struct {
    token_key: []const u8,
    user_key: []const u8,
    channel_key: []const u8,
    route_unit_key: []const u8,
    /// 生效分组（路由的权威口径：胜出候选的 `RouteUnitRecord.group`；在结算点填入）。
    group_id: []const u8 = "",
    /// 命中的权益键；空表示未走 Grant。
    grant_key: []const u8 = "",
    public_model: []const u8,
    upstream_model: []const u8,
    prompt_tokens: u64,
    completion_tokens: u64,
    cached_tokens: u64,
    /// 写入缓存的 prompt token 数（Claude `cache_creation_input_tokens`、
    /// `OpenAI` `prompt_tokens_details.cache_write_tokens`）。只是数量；计价层不消费。
    cache_creation_tokens: u64 = 0,
    /// 已包含在 `completion_tokens` 里的推理/思考 token（`OpenAI`
    /// `completion_tokens_details.reasoning_tokens`、Gemini `thoughtsTokenCount`）。
    /// 只是数量；计价层不消费。
    reasoning_tokens: u64 = 0,
    /// 请求是否意图流式（SSE）。持久化行用它区分流式与非流式来源；失败观测行记录
    /// 请求时刻的流式意图。
    is_stream: bool,
    /// 首 token 延迟（流式）。
    first_token_ms: u32,
    duration_ms: u32,
    /// 本次调用的计费金额（内部单位，与额度余额同维度）。
    cost: i64,
    /// 最终上游状态码；0 = 连接失败。
    status_code: u16,
    /// 失败摘要（截断后的上游错误消息），成功时为 None。
    error_message: ?[]const u8,
    /// 上游 finish reason（原始 `choices[0].finish_reason` / `stop_reason` 值，
    /// 不跨提供方归一化）。None = 响应缺字段 / 解析失败 / 该路径从未收到成功响应。
    finish_reason: ?[]const u8,

    pub fn deinit(self: *const UsageEvent, allocator: Allocator) void {
        records.free(allocator, self.token_key);
        records.free(allocator, self.user_key);
        records.free(allocator, self.channel_key);
        records.free(allocator, self.route_unit_key);
        records.free(allocator, self.group_id);
        records.free(allocator, self.grant_key);
        records.free(allocator, self.public_model);
        records.free(allocator, self.upstream_model);
        records.freeOpt(allocator, self.error_message);
        records.freeOpt(allocator, self.finish_reason);
    }

    pub fn dupe(self: UsageEvent, allocator: Allocator) Allocator.Error!UsageEvent {
        var out = UsageEvent{
            .token_key = "",
            .user_key = "",
            .channel_key = "",
            .route_unit_key = "",
            .group_id = "",
            .grant_key = "",
            .public_model = "",
            .upstream_model = "",
            .prompt_tokens = self.prompt_tokens,
            .completion_tokens = self.completion_tokens,
            .cached_tokens = self.cached_tokens,
            .cache_creation_tokens = self.cache_creation_tokens,
            .reasoning_tokens = self.reasoning_tokens,
            .is_stream = self.is_stream,
            .first_token_ms = self.first_token_ms,
            .duration_ms = self.duration_ms,
            .cost = self.cost,
            .status_code = self.status_code,
            .error_message = null,
            .finish_reason = null,
        };
        errdefer out.deinit(allocator);

        out.token_key = try records.dupe(allocator, self.token_key);
        out.user_key = try records.dupe(allocator, self.user_key);
        out.channel_key = try records.dupe(allocator, self.channel_key);
        out.route_unit_key = try records.dupe(allocator, self.route_unit_key);
        out.group_id = try records.dupe(allocator, self.group_id);
        out.grant_key = try records.dupe(allocator, self.grant_key);
        out.public_model = try records.dupe(allocator, self.public_model);
        out.upstream_model = try records.dupe(allocator, self.upstream_model);
        out.error_message = try records.dupeOpt(allocator, self.error_message);
        out.finish_reason = try records.dupeOpt(allocator, self.finish_reason);

        return out;
    }

    pub fn fromJson(allocator: Allocator, text: []const u8) Allocator.Error!records.ParseOutcome(UsageEvent) {
        var document = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch |err| {
            return records.failOutcome(UsageEvent, allocator, "invalid usage event: {s}", .{@errorName(err)});
        };
        defer document.deinit();

        return fromJsonValue(allocator, document.value);
    }

    pub fn fromJsonValue(allocator: Allocator, value: std.json.Value) Allocator.Error!records.ParseOutcome(UsageEvent) {
        const object = switch (value) {
            .object => |inner| inner,
            else => return records.failOutcome(UsageEvent, allocator, "usage event: expected a JSON object", .{}),
        };

        var out = UsageEvent{
            .token_key = "",
            .user_key = "",
            .channel_key = "",
            .route_unit_key = "",
            .group_id = "",
            .public_model = "",
            .upstream_model = "",
            .prompt_tokens = 0,
            .completion_tokens = 0,
            .cached_tokens = 0,
            .cache_creation_tokens = 0,
            .reasoning_tokens = 0,
            .is_stream = false,
            .first_token_ms = 0,
            .duration_ms = 0,
            .cost = 0,
            .status_code = 0,
            .error_message = null,
            .finish_reason = null,
        };
        var committed = false;
        defer if (!committed) out.deinit(allocator);

        out.prompt_tokens = records.jsonGetInt(u64, object, "promptTokens") orelse
            return records.failOutcome(UsageEvent, allocator, "field `promptTokens`: expected an integer", .{});
        out.completion_tokens = records.jsonGetInt(u64, object, "completionTokens") orelse
            return records.failOutcome(UsageEvent, allocator, "field `completionTokens`: expected an integer", .{});
        out.cached_tokens = records.jsonGetInt(u64, object, "cachedTokens") orelse
            return records.failOutcome(UsageEvent, allocator, "field `cachedTokens`: expected an integer", .{});
        // `cache_creation_tokens` / `reasoning_tokens` / `group_id` 在 Rust 侧带
        // `#[serde(default)]`，缺失即默认值。
        out.cache_creation_tokens = records.jsonGetInt(u64, object, "cacheCreationTokens") orelse 0;
        out.reasoning_tokens = records.jsonGetInt(u64, object, "reasoningTokens") orelse 0;
        out.is_stream = records.jsonGetBool(object, "isStream") orelse
            return records.failOutcome(UsageEvent, allocator, "field `isStream`: expected a boolean", .{});
        out.first_token_ms = records.jsonGetInt(u32, object, "firstTokenMs") orelse
            return records.failOutcome(UsageEvent, allocator, "field `firstTokenMs`: expected an integer", .{});
        out.duration_ms = records.jsonGetInt(u32, object, "durationMs") orelse
            return records.failOutcome(UsageEvent, allocator, "field `durationMs`: expected an integer", .{});
        out.cost = records.jsonGetInt(i64, object, "cost") orelse
            return records.failOutcome(UsageEvent, allocator, "field `cost`: expected an integer", .{});
        out.status_code = records.jsonGetInt(u16, object, "statusCode") orelse
            return records.failOutcome(UsageEvent, allocator, "field `statusCode`: expected an integer", .{});

        out.token_key = try records.dupe(allocator, records.jsonGetString(object, "tokenKey") orelse
            return records.failOutcome(UsageEvent, allocator, "field `tokenKey`: expected a string", .{}));
        out.user_key = try records.dupe(allocator, records.jsonGetString(object, "userKey") orelse
            return records.failOutcome(UsageEvent, allocator, "field `userKey`: expected a string", .{}));
        out.channel_key = try records.dupe(allocator, records.jsonGetString(object, "channelKey") orelse
            return records.failOutcome(UsageEvent, allocator, "field `channelKey`: expected a string", .{}));
        out.route_unit_key = try records.dupe(allocator, records.jsonGetString(object, "routeUnitKey") orelse
            return records.failOutcome(UsageEvent, allocator, "field `routeUnitKey`: expected a string", .{}));
        if (records.jsonGetString(object, "groupId")) |group| {
            out.group_id = try records.dupe(allocator, group);
        }
        if (records.jsonGetString(object, "grantKey")) |grant| {
            out.grant_key = try records.dupe(allocator, grant);
        }
        out.public_model = try records.dupe(allocator, records.jsonGetString(object, "publicModel") orelse
            return records.failOutcome(UsageEvent, allocator, "field `publicModel`: expected a string", .{}));
        out.upstream_model = try records.dupe(allocator, records.jsonGetString(object, "upstreamModel") orelse
            return records.failOutcome(UsageEvent, allocator, "field `upstreamModel`: expected a string", .{}));
        out.error_message = try records.dupeOpt(allocator, records.jsonGetString(object, "error"));
        out.finish_reason = try records.dupeOpt(allocator, records.jsonGetString(object, "finishReason"));

        committed = true;

        return .{ .value = out };
    }

    pub fn toJson(self: *const UsageEvent, allocator: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try jw.beginObject();
        try jw.objectField("tokenKey");
        try jw.write(self.token_key);
        try jw.objectField("userKey");
        try jw.write(self.user_key);
        try jw.objectField("channelKey");
        try jw.write(self.channel_key);
        try jw.objectField("routeUnitKey");
        try jw.write(self.route_unit_key);
        try jw.objectField("groupId");
        try jw.write(self.group_id);
        try jw.objectField("grantKey");
        try jw.write(self.grant_key);
        try jw.objectField("publicModel");
        try jw.write(self.public_model);
        try jw.objectField("upstreamModel");
        try jw.write(self.upstream_model);
        try jw.objectField("promptTokens");
        try jw.write(self.prompt_tokens);
        try jw.objectField("completionTokens");
        try jw.write(self.completion_tokens);
        try jw.objectField("cachedTokens");
        try jw.write(self.cached_tokens);
        try jw.objectField("cacheCreationTokens");
        try jw.write(self.cache_creation_tokens);
        try jw.objectField("reasoningTokens");
        try jw.write(self.reasoning_tokens);
        try jw.objectField("isStream");
        try jw.write(self.is_stream);
        try jw.objectField("firstTokenMs");
        try jw.write(self.first_token_ms);
        try jw.objectField("durationMs");
        try jw.write(self.duration_ms);
        try jw.objectField("cost");
        try jw.write(self.cost);
        try jw.objectField("statusCode");
        try jw.write(self.status_code);
        try jw.objectField("error");
        try jw.write(self.error_message);
        try jw.objectField("finishReason");
        try jw.write(self.finish_reason);
        try jw.endObject();

        return allocator.dupe(u8, out.written());
    }
};

test "用量事件允许缺少带默认值的字段" {
    const allocator = std.testing.allocator;
    const text =
        \\{"tokenKey":"t-1","userKey":"u-1","channelKey":"ch-1","routeUnitKey":"ru-1",
        \\ "publicModel":"gpt-4o","upstreamModel":"gpt-4o","promptTokens":10,"completionTokens":5,
        \\ "cachedTokens":0,"isStream":false,"firstTokenMs":0,"durationMs":120,"cost":42,"statusCode":200}
    ;
    const outcome = try UsageEvent.fromJson(allocator, text);
    switch (outcome) {
        .value => |event| {
            defer event.deinit(allocator);
            try std.testing.expectEqualStrings("", event.group_id);
            try std.testing.expectEqual(@as(u64, 0), event.reasoning_tokens);
            try std.testing.expectEqual(@as(i64, 42), event.cost);
            try std.testing.expectEqual(@as(?[]const u8, null), event.error_message);
        },
        .failure => return error.UnexpectedParseFailure,
    }
}
