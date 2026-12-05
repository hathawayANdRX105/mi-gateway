//! `error_mapping` —— `NormalizedError` → 各协议错误形状。
//!
//! 单一内部错误表示（`gateway_core.NormalizedError`）；本模块把它映射成
//! `OpenAI` Chat / `OpenAI` Responses / Anthropic / Gemini 各自规定的错误响应体。
//!
//! ## 分类是枚举，不是字符串探测
//!
//! 每个客户端可见的 `type` 都由 [`ErrorClass`] 渲染，而 `ErrorClass` 由**精确**码查找
//! 决定，查的是两份活词汇：本桥接模块渲染的 [`StageFailure`] 码，以及
//! `gateway_core.ErrorCode` 契约常量。旧的 `code.contains("auth")` 式探测两个方向都会
//! 误判：不带探测子串的契约码（上游 401 携带 `invalid_api_key`）会落到 `api_error`，而
//! 只是**包含**探测子串的无关码会被误分类。派发是精确匹配表驱动的，两者都不可能发生。
//!
//! 同理，`StageError` 的线上码 / HTTP 状态 / Retry-After 三元组由 [`StageFailure`] 一次
//! 决定 —— 旧形状保留三份并行 `match`，新增变体时会漂移。

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const gateway_core = @import("gateway_core");
const gateway_pipeline = @import("gateway_pipeline");
const ctx = gateway_pipeline.ctx;
const stage = gateway_pipeline.stage;

/// 桥接模块看到的归一化错误视图。
///
/// Rust 侧直接用 `gateway_core::error::NormalizedError`（`ErrorCode = &'static str`），
/// 本模块还会产出 `forbidden` / `no_route` / `all_candidates_unavailable` /
/// `service_not_ready` / `payload_too_large` 等桥接本地码 —— 这些不在 core 的
/// `ErrorCode` 枚举里。因此这里用字符串码承载线上值，并提供 [`fromCore`] 把 core 的
/// 归一化错误（枚举码 + 全部字段）转进来。
pub const NormalizedError = struct {
    code: []const u8,
    message: []const u8,
    status: u16,
    retryable: bool = false,
    channel_scoped: bool = false,
    retry_after_ms: ?u64 = null,
};

/// core 的归一化错误 → 桥接视图（码按线上文本展开）。
pub fn fromCore(err: gateway_core.NormalizedError) NormalizedError {
    return .{
        .code = err.code.text(),
        .message = err.message,
        .status = err.status,
        .retryable = err.retryable,
        .channel_scoped = err.channel_scoped,
        .retry_after_ms = err.retry_after_ms,
    };
}

/// 客户端可见的错误分类 —— 厂商错误 `type` 字段实际区分的全部差异；各协议分类没有
/// 点名的都折叠为 [`ErrorClass.other`]（该协议的通用 API 错误）。
const ErrorClass = enum {
    /// 认证失败或密钥无效/过期（桥接本地 `unauthenticated`；契约
    /// `invalid_api_key` / `token_expired`）。
    auth,
    /// 配额或余额耗尽（桥接本地 `quota_exhausted`；契约 `insufficient_quota`）。
    quota,
    /// 限流（`rate_limited` —— 两份词汇共用的唯一字符串）。
    rate_limited,
    /// 各协议分类没有点名的任何情况。
    other,

    /// 两份活词汇（桥接本地 + 契约常量）的精确匹配查找；未知码折叠为 `other`，
    /// 绝不做子串探测。
    fn fromCode(code: []const u8) ErrorClass {
        if (std.mem.eql(u8, code, "unauthenticated") or
            std.mem.eql(u8, code, gateway_core.ErrorCode.invalid_api_key.text()) or
            std.mem.eql(u8, code, gateway_core.ErrorCode.token_expired.text())) return .auth;
        if (std.mem.eql(u8, code, "quota_exhausted") or
            std.mem.eql(u8, code, gateway_core.ErrorCode.insufficient_quota.text())) return .quota;
        // `rate_limited` 在两份词汇里是同一个字符串；把契约常量并列会变成不可达分支。
        if (std.mem.eql(u8, code, "rate_limited")) return .rate_limited;
        return .other;
    }

    /// `OpenAI` Chat / Responses `error.type`。
    fn openaiType(self: ErrorClass) []const u8 {
        return switch (self) {
            .auth => "invalid_api_key",
            .quota => "insufficient_quota",
            .rate_limited => "rate_limit_error",
            .other => "api_error",
        };
    }

    /// Anthropic `error.type` —— 同样的类别，不同的命名方案。
    fn anthropicType(self: ErrorClass) []const u8 {
        return switch (self) {
            .auth => "authentication_error",
            .quota => "billing_error",
            .rate_limited => "rate_limit_error",
            .other => "api_error",
        };
    }
};

/// `StageError` 语义 —— 一次穷尽派发同时决定线上码、HTTP 状态与 Retry-After 提示。
const StageFailure = union(enum) {
    auth,
    quota,
    forbidden,
    no_route,
    /// 存在冷却中的渠道（`some(..)`）：504 可等待 + Retry-After。没有可等渠道
    /// （`null`；全部禁用 / 限流 / 无此模型）：503，不承诺重试时间。
    unavailable: ?u64,
    rate_limited,
    not_ready,
    payload_too_large,
    upstream,
    internal,
    normalized: gateway_core.NormalizedError,

    fn fromStageError(e: stage.StageError) StageFailure {
        return switch (e) {
            .unauthenticated => .auth,
            .quota_exhausted => .quota,
            .forbidden => .forbidden,
            .no_route => .no_route,
            .unavailable => |unavailable| .{ .unavailable = cooldownSecs(unavailable.retry_after_ms) },
            .rate_limited => .rate_limited,
            .not_ready => .not_ready,
            .payload_too_large => .payload_too_large,
            .upstream => .upstream,
            .internal => .internal,
            .normalized => |failure| .{ .normalized = failure },
        };
    }

    /// 带进客户端可见错误体的内部码。
    fn code(self: StageFailure) []const u8 {
        return switch (self) {
            .auth => "unauthenticated",
            .quota => "quota_exhausted",
            .forbidden => "forbidden",
            .no_route => "no_route",
            .unavailable => "all_candidates_unavailable",
            .rate_limited => "rate_limited",
            .not_ready => "service_not_ready",
            .payload_too_large => "payload_too_large",
            .upstream => "upstream_error",
            .internal => "internal",
            .normalized => |failure| failure.code.text(),
        };
    }

    fn status(self: StageFailure) u16 {
        return switch (self) {
            .auth => 401,
            .quota => 402,
            .forbidden => 403,
            .no_route => 404,
            // b+c 拆分：有冷却（retry_after_secs 为 some）= 504，可等待 + Retry-After；
            // 无冷却（全部禁用 / 限流 / 无此模型）= 503，不承诺重试时间。
            .unavailable => |secs| if (secs != null) 504 else 503,
            .rate_limited => 429,
            .not_ready => 503,
            .payload_too_large => 413,
            .upstream => 502,
            .internal => 500,
            .normalized => |failure| failure.status,
        };
    }

    /// Retry-After 提示（秒）：只在有渠道冷却或上游 429 时承诺。
    fn retryAfterSecs(self: StageFailure) ?u64 {
        return switch (self) {
            .unavailable => |secs| secs,
            .normalized => |failure| if (failure.retry_after_ms) |ms| cooldownSecs(ms) else null,
            else => null,
        };
    }
};

/// `OpenAI` Chat Completions 兼容的错误形状（供 SDK 解析）。
pub fn toOpenAiShape(allocator: Allocator, err: *const NormalizedError) Allocator.Error!Value {
    var error_object = std.json.ObjectMap.empty;
    try error_object.put(allocator, "code", .{ .string = err.code });
    try error_object.put(allocator, "message", .{ .string = err.message });
    try error_object.put(allocator, "type", .{ .string = ErrorClass.fromCode(err.code).openaiType() });

    var body = std.json.ObjectMap.empty;
    try body.put(allocator, "error", .{ .object = error_object });
    return .{ .object = body };
}

/// `OpenAI` Responses 错误形状。
///
/// Responses 与 Chat 同属 `OpenAI`，但错误体不同：客户端 SDK 读
/// `error.{code,message,type}`，其中 **`code` 是可空字符串**（不是内部错误码），
/// `type` 承载分类。旧实现把 `OpenAIResp` 与 `OpenAI` 折进 `mapStageErrorToResponse` 的同一分支，导致
/// Responses 客户端拿到 Chat 形状 —— 这里分开。
pub fn toResponsesShape(allocator: Allocator, err: *const NormalizedError) Allocator.Error!Value {
    var error_object = std.json.ObjectMap.empty;
    try error_object.put(allocator, "code", .null);
    try error_object.put(allocator, "message", .{ .string = err.message });
    try error_object.put(allocator, "type", .{ .string = ErrorClass.fromCode(err.code).openaiType() });

    var body = std.json.ObjectMap.empty;
    try body.put(allocator, "error", .{ .object = error_object });
    return .{ .object = body };
}

/// Anthropic 错误形状。
pub fn toAnthropicShape(allocator: Allocator, err: *const NormalizedError) Allocator.Error!Value {
    var error_object = std.json.ObjectMap.empty;
    try error_object.put(allocator, "type", .{ .string = ErrorClass.fromCode(err.code).anthropicType() });
    try error_object.put(allocator, "message", .{ .string = err.message });

    var body = std.json.ObjectMap.empty;
    try body.put(allocator, "type", .{ .string = "error" });
    try body.put(allocator, "error", .{ .object = error_object });
    return .{ .object = body };
}

/// Gemini 错误形状。
pub fn toGeminiShape(allocator: Allocator, err: *const NormalizedError) Allocator.Error!Value {
    var error_object = std.json.ObjectMap.empty;
    try error_object.put(allocator, "code", .{ .string = err.code });
    try error_object.put(allocator, "message", .{ .string = err.message });
    try error_object.put(allocator, "status", .{ .string = geminiStatusName(err.status) });

    var body = std.json.ObjectMap.empty;
    try body.put(allocator, "error", .{ .object = error_object });
    return .{ .object = body };
}

fn geminiStatusName(status: u16) []const u8 {
    return switch (status) {
        400 => "INVALID_ARGUMENT",
        401 => "UNAUTHENTICATED",
        403 => "PERMISSION_DENIED",
        404 => "NOT_FOUND",
        429 => "RESOURCE_EXHAUSTED",
        500...599 => "INTERNAL",
        else => "UNKNOWN",
    };
}

/// `StageError` → 各协议错误形状的 HTTP 响应。
pub fn mapStageErrorToResponse(allocator: Allocator, e: stage.StageError, target: gateway_pipeline.ProtocolKind) anyerror!ctx.Response {
    const failure: StageFailure = .fromStageError(e);
    // message 来自 StageError 的 Display，因此 `model not configured for {group}/{model}`
    // 会原样带进错误体。
    const normalized = switch (failure) {
        .normalized => |normalized_failure| fromCore(normalized_failure),
        else => NormalizedError{
            .code = failure.code(),
            .message = try stageErrorMessage(allocator, e),
            .status = failure.status(),
            .retryable = false,
            .channel_scoped = false,
            .retry_after_ms = null,
        },
    };

    const body = switch (target) {
        .openai => try toOpenAiShape(allocator, &normalized),
        // Responses 与 Chat 是两种响应形状，错误体也分开 —— 旧实现合并两者，
        // Responses 客户端拿到 Chat 形状。
        .openai_responses => try toResponsesShape(allocator, &normalized),
        .anthropic => try toAnthropicShape(allocator, &normalized),
        .gemini => try toGeminiShape(allocator, &normalized),
    };

    const body_bytes = try std.json.Stringify.valueAlloc(allocator, body, .{});
    const retry_after = failure.retryAfterSecs();
    const headers = try allocator.alloc(ctx.Header, if (retry_after != null) 2 else 1);
    headers[0] = .{ .name = "content-type", .value = "application/json" };

    if (retry_after) |secs| {
        headers[1] = .{ .name = "retry-after", .value = try std.fmt.allocPrint(allocator, "{d}", .{secs}) };
    }

    return .{
        .status = failure.status(),
        .headers = headers,
        .body = .{ .bytes = body_bytes },
    };
}

/// `StageError` 的 Rust `Display` 文本（错误体里的 message 字段）。
fn stageErrorMessage(allocator: Allocator, e: stage.StageError) Allocator.Error![]const u8 {
    return switch (e) {
        .unauthenticated => |message| std.fmt.allocPrint(allocator, "unauthenticated: {s}", .{message}),
        .quota_exhausted => |quota| std.fmt.allocPrint(
            allocator,
            "quota exhausted: remaining={d} required={d}",
            .{ quota.remaining, quota.required },
        ),
        .forbidden => |message| std.fmt.allocPrint(allocator, "forbidden: {s}", .{message}),
        .no_route => |route| std.fmt.allocPrint(
            allocator,
            "model not configured for {s}/{s}",
            .{ route.group, route.model },
        ),
        .unavailable => |unavailable| std.fmt.allocPrint(
            allocator,
            "all candidates unavailable for {s}/{s}, retry after {d}ms",
            .{ unavailable.group, unavailable.model, unavailable.retry_after_ms },
        ),
        .rate_limited => allocator.dupe(u8, "rate limited"),
        .not_ready => allocator.dupe(u8, "service not ready"),
        .payload_too_large => allocator.dupe(u8, "payload too large"),
        .upstream => |upstream| blk: {
            const inner = try upstreamMessage(allocator, upstream);
            break :blk std.fmt.allocPrint(allocator, "upstream error: {s}", .{inner});
        },
        .normalized => |failure| allocator.dupe(u8, failure.message),
        .internal => |message| std.fmt.allocPrint(allocator, "internal error: {s}", .{message}),
    };
}

fn upstreamMessage(allocator: Allocator, upstream: stage.UpstreamError) Allocator.Error![]const u8 {
    return switch (upstream) {
        .timeout => allocator.dupe(u8, "connect timeout"),
        .connect => |message| std.fmt.allocPrint(allocator, "connect failed: {s}", .{message}),
        .status => |status| std.fmt.allocPrint(
            allocator,
            "upstream status {d}: {s}",
            .{ status.code, status.body_preview },
        ),
        .ssrf => allocator.dupe(u8, "ssrf detected"),
        .body => |message| std.fmt.allocPrint(allocator, "body read error: {s}", .{message}),
    };
}

/// 最短剩余冷却毫秒 → Retry-After（秒）：`ceil(retry_after_ms / 1000)`。只在
/// “有渠道冷却”（`retry_after_ms` > 0）时承诺；0 ms（无冷却渠道，如全部禁用 /
/// 限流 / 无此模型）返回 null，不承诺重试时间 —— 立刻重发没有意义。
fn cooldownSecs(retry_after_ms: u64) ?u64 {
    const secs = std.math.divCeil(u64, retry_after_ms, 1000) catch unreachable;
    return if (secs > 0) secs else null;
}

const __colocated_test_namespace = @This();

// ---- 合并自 protocol-bridge/tests/error_mapping.zig ----
const test_protocol_bridge_tests_error_mapping = struct {
    // 各协议错误形状的行为测试。
    //
    // 核心断言：**四种入站协议必须产生四种不同的错误体**。旧实现把
    // `ProtocolKind.[OI]Resp` 与 `[OI]` 合并成一个分支，Responses 客户端收到 Chat 形状
    // 的错误 —— `responses_error_shape_differs_from_chat` 正是盯这一点。
    //
    // 所有用例都是同步的：形状函数（`to*Shape`）是纯函数、直接返回 JSON；
    // `mapStageErrorToResponse` 的断言只覆盖状态码与 content type。

    const std_ct = @import("std");

    const testing = std_ct.testing;

    const adapter = @import("adapter.zig");

    const codec_kit = @import("codec_kit.zig");

    const error_mapping = __colocated_test_namespace;

    const gateway_pipeline_ct = @import("gateway_pipeline");

    const ProtocolKind = gateway_pipeline_ct.ProtocolKind;

    const StageError = gateway_pipeline_ct.StageError;

    fn sample() NormalizedError {
        return .{
            .code = "unauthenticated",
            .message = "bad token",
            .status = 401,
            .retryable = false,
            .channel_scoped = false,
            .retry_after_ms = null,
        };
    }

    fn withCode(code: []const u8) NormalizedError {
        return .{ .code = code, .message = "m", .status = 400 };
    }

    fn withStatus(status: u16) NormalizedError {
        return .{ .code = "c", .message = "m", .status = status };
    }

    fn textOf(allocator: Allocator, value: Value, path: []const []const u8) []const u8 {
        _ = allocator;
        var current = value;
        for (path) |key| current = codec_kit.field(current, key).?;
        return switch (current) {
            .string => |text| text,
            else => "",
        };
    }

    // 各协议错误体形状：每个厂商 SDK 读不同字段名，混淆会让客户端把错误解析成成功。
    test "各协议使用各自的错误结构" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const err = sample();

        // Chat：error.{code,message,type}。
        const chat = try error_mapping.toOpenAiShape(allocator, &err);
        try testing.expectEqualStrings("bad token", textOf(allocator, chat, &.{ "error", "message" }));
        try testing.expectEqualStrings("unauthenticated", textOf(allocator, chat, &.{ "error", "code" }));
        try testing.expect(textOf(allocator, chat, &.{ "error", "type" }).len != 0);
        // 定型形状：恰好三个键，不增不改。
        const chat_error = codec_kit.field(chat, "error").?.object;
        try testing.expectEqual(@as(usize, 3), chat_error.count());
        try testing.expect(chat_error.contains("code"));
        try testing.expect(chat_error.contains("message"));
        try testing.expect(chat_error.contains("type"));

        // Responses：也是 error.{code,message,type}，但 code 在 SDK 侧为 null。
        const responses = try error_mapping.toResponsesShape(allocator, &err);
        try testing.expectEqualStrings("bad token", textOf(allocator, responses, &.{ "error", "message" }));
        try testing.expect(codec_kit.field(codec_kit.field(responses, "error").?, "code").? == .null);
        const responses_error = codec_kit.field(responses, "error").?.object;
        try testing.expectEqual(@as(usize, 3), responses_error.count());
        try testing.expect(responses_error.contains("code"));
        try testing.expect(responses_error.contains("message"));
        try testing.expect(responses_error.contains("type"));

        // Anthropic：顶层 type=error；内层只有 type+message（无 code）。
        const anthropic = try error_mapping.toAnthropicShape(allocator, &err);
        try testing.expectEqualStrings("error", textOf(allocator, anthropic, &.{"type"}));
        try testing.expectEqualStrings("bad token", textOf(allocator, anthropic, &.{ "error", "message" }));
        try testing.expectEqualStrings("authentication_error", textOf(allocator, anthropic, &.{ "error", "type" }));
        try testing.expect(codec_kit.field(codec_kit.field(anthropic, "error").?, "code") == null);

        // Gemini：error.{code,message,status}，status 是 Google 的枚举名。
        const gemini = try error_mapping.toGeminiShape(allocator, &err);
        try testing.expectEqualStrings("UNAUTHENTICATED", textOf(allocator, gemini, &.{ "error", "status" }));
        try testing.expectEqualStrings("bad token", textOf(allocator, gemini, &.{ "error", "message" }));
    }

    // WP7 核心回归：Responses 错误体不得与 Chat 相同。
    test "responses 错误结构与 chat 不同" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const err = sample();

        const chat = try error_mapping.toOpenAiShape(allocator, &err);
        const responses = try error_mapping.toResponsesShape(allocator, &err);
        try testing.expect(!@import("ir.zig").valueEql(chat, responses));
    }

    // 错误分类来自精确码词汇（桥接本地码 + 契约常量），绝不是子串探测。
    test "错误类型按 code 分类" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        const rate = withCode("rate_limited");
        try testing.expectEqualStrings("rate_limit_error", textOf(allocator, try error_mapping.toOpenAiShape(allocator, &rate), &.{ "error", "type" }));

        const quota = withCode("quota_exhausted");
        try testing.expectEqualStrings("insufficient_quota", textOf(allocator, try error_mapping.toOpenAiShape(allocator, &quota), &.{ "error", "type" }));

        const auth = withCode("unauthenticated");
        try testing.expectEqualStrings("invalid_api_key", textOf(allocator, try error_mapping.toOpenAiShape(allocator, &auth), &.{ "error", "type" }));

        const other = withCode("something_else");
        try testing.expectEqualStrings("api_error", textOf(allocator, try error_mapping.toOpenAiShape(allocator, &other), &.{ "error", "type" }));

        const rate_body = try error_mapping.toOpenAiShape(allocator, &rate);
        try testing.expectEqual(@as(usize, 3), codec_kit.field(rate_body, "error").?.object.count());

        // Anthropic 用不同的命名方案。
        try testing.expectEqualStrings("rate_limit_error", textOf(allocator, try error_mapping.toAnthropicShape(allocator, &rate), &.{ "error", "type" }));
        try testing.expectEqualStrings("billing_error", textOf(allocator, try error_mapping.toAnthropicShape(allocator, &quota), &.{ "error", "type" }));
    }

    // 类型化分类修复：契约词汇的码即使不含旧探测子串（"auth"/"quota"/"rate"）也必须分类。
    test "契约错误码无需子串探测即可分类" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        const invalid_key = withCode("invalid_api_key");
        try testing.expectEqualStrings("invalid_api_key", textOf(allocator, try error_mapping.toOpenAiShape(allocator, &invalid_key), &.{ "error", "type" }));

        const expired = withCode("token_expired");
        try testing.expectEqualStrings("invalid_api_key", textOf(allocator, try error_mapping.toOpenAiShape(allocator, &expired), &.{ "error", "type" }));

        const insufficient = withCode("insufficient_quota");
        try testing.expectEqualStrings("insufficient_quota", textOf(allocator, try error_mapping.toOpenAiShape(allocator, &insufficient), &.{ "error", "type" }));

        try testing.expectEqualStrings("authentication_error", textOf(allocator, try error_mapping.toAnthropicShape(allocator, &invalid_key), &.{ "error", "type" }));
    }

    // 类型化分类修复（反方向）：只是**包含**探测子串的任意码不得被分类。
    test "形似子串的错误码不误分类" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        for ([_][]const u8{ "authorized_personnel", "moderator_status", "author_quota_note" }) |look_alike| {
            const err = withCode(look_alike);
            try testing.expectEqualStrings("api_error", textOf(allocator, try error_mapping.toOpenAiShape(allocator, &err), &.{ "error", "type" }));
        }
    }

    // 状态码映射：四种协议完全一致（形状不同，源码相同）。
    test "状态码映射跨协议一致" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        const cases = [_]struct { failure: StageError, status: u16 }{
            .{ .failure = .{ .unauthenticated = "x" }, .status = 401 },
            .{ .failure = .{ .forbidden = "x" }, .status = 403 },
            .{ .failure = .{ .no_route = .{ .group = "g", .model = "m" } }, .status = 404 },
            .{ .failure = .rate_limited, .status = 429 },
            .{ .failure = .{ .unavailable = .{ .group = "g", .model = "m", .retry_after_ms = 8_000 } }, .status = 504 },
        };

        for (cases) |case| {
            for ([_]ProtocolKind{ adapter.kind_chat, adapter.kind_resp, .anthropic, .gemini }) |target| {
                const response = try error_mapping.mapStageErrorToResponse(allocator, case.failure, target);
                try testing.expectEqual(case.status, response.status);
            }
        }

        // Unavailable(504) 必须携带 Retry-After（ceil(8000/1000)=8s）。
        const response = try error_mapping.mapStageErrorToResponse(allocator, .{ .unavailable = .{
            .group = "g",
            .model = "m",
            .retry_after_ms = 8_000,
        } }, adapter.kind_chat);
        try testing.expectEqualStrings("8", response.header("retry-after").?);
    }

    // Gemini 状态名表：Google SDK 按这些枚举名分类。
    test "gemini 状态名与 HTTP 状态码对应" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        try testing.expectEqualStrings("INVALID_ARGUMENT", textOf(allocator, try error_mapping.toGeminiShape(allocator, &withStatus(400)), &.{ "error", "status" }));
        try testing.expectEqualStrings("PERMISSION_DENIED", textOf(allocator, try error_mapping.toGeminiShape(allocator, &withStatus(403)), &.{ "error", "status" }));
        try testing.expectEqualStrings("NOT_FOUND", textOf(allocator, try error_mapping.toGeminiShape(allocator, &withStatus(404)), &.{ "error", "status" }));
        try testing.expectEqualStrings("RESOURCE_EXHAUSTED", textOf(allocator, try error_mapping.toGeminiShape(allocator, &withStatus(429)), &.{ "error", "status" }));
        try testing.expectEqualStrings("INTERNAL", textOf(allocator, try error_mapping.toGeminiShape(allocator, &withStatus(503)), &.{ "error", "status" }));
    }

    // 错误响应必须带 application/json：客户端 SDK 靠它决定是否解析 body。
    test "错误响应的 Content-Type 为 application/json" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const response = try error_mapping.mapStageErrorToResponse(arena.allocator(), .rate_limited, adapter.kind_chat);
        try testing.expectEqualStrings("application/json", response.header("content-type").?);
    }

    // b+c：没有冷却渠道（retry_after_ms=0）→ mapStageErrorToResponse 的 503 不承诺 Retry-After。
    test "retry_after_ms 为 0 的 unavailable 映射为 503" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const response = try error_mapping.mapStageErrorToResponse(arena.allocator(), .{ .unavailable = .{
            .group = "g",
            .model = "m",
            .retry_after_ms = 0,
        } }, adapter.kind_chat);
        try testing.expectEqual(@as(u16, 503), response.status);
        try testing.expect(response.header("retry-after") == null);
    }

    // 错误体里的 message 来自 StageError 的 Display 文本。
    test "StageError 消息由 Display 文本生成" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        const response = try error_mapping.mapStageErrorToResponse(allocator, .{ .no_route = .{ .group = "g", .model = "m" } }, adapter.kind_chat);
        const body = try std_ct.json.parseFromSliceLeaky(Value, allocator, response.body.bytes, .{});
        try testing.expectEqualStrings("model not configured for g/m", codec_kit.textField(codec_kit.field(body, "error").?, "message").?);
        try testing.expectEqualStrings("no_route", codec_kit.textField(codec_kit.field(body, "error").?, "code").?);

        const internal = try error_mapping.mapStageErrorToResponse(allocator, .{ .internal = "boom" }, adapter.kind_chat);
        const internal_body = try std_ct.json.parseFromSliceLeaky(Value, allocator, internal.body.bytes, .{});
        try testing.expectEqualStrings("internal error: boom", codec_kit.textField(codec_kit.field(internal_body, "error").?, "message").?);
    }
};
test {
    std.testing.refAllDecls(test_protocol_bridge_tests_error_mapping);
}
