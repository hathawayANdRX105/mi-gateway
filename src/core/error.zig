//! # error — 跨面共享的错误码表
//!
//! 一份错误码词汇，三个消费方共用：网关错误体、控制台信封消息、前端 i18n。
//! 分类参考 new-api relaykit `types/channel_error.go`。
//!
//! ## 错误码 → HTTP 状态 → 客户端行为
//!
//! | code                    | HTTP | 客户端行为 |
//! |-------------------------|------|-----------|
//! | INVALID_API_KEY         | 401  | 停止重试；重新认证 |
//! | TOKEN_EXPIRED           | 401  | 刷新后重试一次 |
//! | INSUFFICIENT_QUOTA      | 402  | 提示充值 |
//! | MODEL_FORBIDDEN         | 403  | 停止重试 |
//! | RATE_LIMITED            | 429  | 指数退避重试 |
//! | NO_CANDIDATE            | 404  | 该模型/分组没有可用路由 |
//! | UPSTREAM_ERROR          | 502  | 网关已重试但上游仍失败 |
//! | CATALOG_NOT_READY       | 503  | 稍后重试（启动期间）|
//! | INTERNAL                | 500  | 联系管理员 |
//!
//! Rust 侧 `ErrorCode = &'static str`；Zig 用枚举表达同一张表（`text()` 给出线上
//! 字符串）。

const std = @import("std");

/// 机器可读错误码（域 = 下表所有值）。序列化为小写字符串（`text()`）。
pub const ErrorCode = enum {
    invalid_api_key,
    token_expired,
    insufficient_quota,
    model_forbidden,
    rate_limited,
    no_candidate,
    upstream_error,
    catalog_not_ready,
    internal,

    /// 线上字符串（与 Rust 侧 `code::*` 常量一致）。
    pub fn text(self: ErrorCode) []const u8 {
        return @tagName(self);
    }

    pub fn fromText(text_value: []const u8) ?ErrorCode {
        inline for (@typeInfo(ErrorCode).@"enum".field_names, @typeInfo(ErrorCode).@"enum".field_values) |name, value| {
            if (std.mem.eql(u8, name, text_value)) return @fromBackingInt(value);
        }

        return null;
    }
};

/// gateway /v1 错误体（`OpenAI` 风格，主流 SDK 解析器兼容）。
pub const GatewayErrorBody = struct {
    @"error": GatewayErrorDetail,

    /// 由 [`NormalizedError`] 构建网关 `/v1` 错误体。
    ///
    /// 定型形状（issue #17）：`{"error": {"code", "message", "type"}}` —— `OpenAI`
    /// 兼容，主流 SDK 用现成的错误处理器即可解析。`code` 是 [`ErrorCode`] 枚举值之一，
    /// `message` 是掩码后的人类可读消息，`type` 是由 HTTP 状态派生的
    /// `OpenAI` 兼容类别。
    ///
    /// 语义说明：三个消费方（网关错误体、控制台信封、前端 i18n）都读 `code`/
    /// `message`；`type` 只服务于 SDK 线上兼容，不承载派发语义 —— 派发状态机用
    /// [`NormalizedError.retryable`] 和 [`NormalizedError.channel_scoped`] 分类，
    /// 从不看 `type`。
    ///
    /// 所有权：返回体借用 `err` 的 `message`；`err` 必须活过 body（Rust 侧是 clone）。
    pub fn fromNormalized(err: *const NormalizedError) GatewayErrorBody {
        return .{ .@"error" = .{
            .code = err.code.text(),
            .message = err.message,
            .type = typeNameForStatus(err.status),
        } };
    }

    pub fn toJson(self: *const GatewayErrorBody, allocator: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
        return std.json.Stringify.valueAlloc(allocator, self.*, .{});
    }
};

pub const GatewayErrorDetail = struct {
    /// [`ErrorCode`] 枚举值之一。
    code: []const u8,
    /// 掩码后的人类可读消息（不得包含上游密钥/内网地址）。
    message: []const u8,
    /// `OpenAI` 兼容字段（SDK 会读）。
    type: []const u8,
};

/// HTTP 状态 → `OpenAI` 兼容错误类别。
pub fn typeNameForStatus(status: u16) []const u8 {
    return switch (status) {
        401 => "authentication_error",
        402 => "insufficient_quota",
        403 => "permission_error",
        404 => "not_found",
        429 => "rate_limit_error",
        500...599 => "api_error",
        else => "invalid_request_error",
    };
}

/// 归一化错误 —— 内部流转与对外暴露的唯一错误协议。
///
/// 由 forward 的上游分类产出；派发状态机用它决定重试/换候选，protocol_bridge
/// 把它映射成各协议的错误形状。跨 crate 共享，所以住在契约层。
///
/// 所有权：`message` 借用；需要长期持有时用 [`NormalizedError.dupe`]。
pub const NormalizedError = struct {
    code: ErrorCode,
    /// 暴露给客户端的 HTTP 状态。
    status: u16,
    /// 派发状态机据此决定是否换候选重试。
    retryable: bool,
    /// 失败是否 “渠道作用域”（P1-B 降级）：401/403/404 换渠道可能成功 → true；
    /// 请求作用域 4xx（400/413/422）任何渠道都失败 → false。
    /// 换候选只由 `retryable` 决定；这个字段只让非重试的 4xx 降级到下一候选，
    /// 健康记为 Neutral。分类表（本模块的 `status_rules` / [`classifyHttpStatus`]）
    /// 是全工作区 `channel_scoped` 的唯一真源：`crate::failure_scope.…` 与
    /// forward 的 egress 都委托它，因此不会漂移。
    channel_scoped: bool,
    /// 人类可读消息（掩码；不得包含上游密钥/内网地址）。
    message: []const u8,
    /// 上游 429 携带的 `Retry-After` 提示（毫秒）—— 头存在且可解析时 Some，
    /// 覆盖派发 429 冷却阶梯（钳到 `cooldown_max_ms`）。非 429 或缺失/不可解析
    /// 头时恒为 None。
    retry_after_ms: ?u64,

    /// 按上游状态码分类（issue #16）：`status_rules` 是 core 与 dispatch 中
    /// `(code, retryable, channel_scoped)` 的唯一真源：
    /// 401/403/404 → `INVALID_API_KEY`，渠道作用域（另一渠道可能成功）；
    /// 429 → `RATE_LIMITED`，可重试；408 → `UPSTREAM_ERROR`，可重试且瞬态；
    /// 5xx → `UPSTREAM_ERROR`，可重试；其他 4xx → `INVALID_API_KEY`，不可重试；
    /// 其他 → `UPSTREAM_ERROR`，状态 502，不可重试。
    ///
    /// 与 Rust 行为逐条一致：408 必须排在 400..=499 区间之前；401/403/404 是
    /// 渠道作用域，其余 4xx 不是。
    pub fn fromStatus(status: u16, raw_message: []const u8) NormalizedError {
        const http_status: u16 = if (status >= 400 and status <= 599) status else 502;
        const class = classifyHttpStatus(status) orelse StatusClass{
            .code = .upstream_error,
            .retryable = false,
            .channel_scoped = false,
        };

        return .{
            .code = class.code,
            .status = http_status,
            .retryable = class.retryable,
            .channel_scoped = class.channel_scoped,
            .message = raw_message,
            .retry_after_ms = null,
        };
    }

    /// 复制消息，得到自持的归一化错误（Rust `Clone` 的对应物）。
    pub fn dupe(self: NormalizedError, allocator: std.mem.Allocator) std.mem.Allocator.Error!NormalizedError {
        var out = self;

        out.message = try allocator.dupe(u8, self.message);
        return out;
    }

    pub fn deinit(self: *const NormalizedError, allocator: std.mem.Allocator) void {
        allocator.free(self.message);
    }
};

/// 分类结果（`(code, retryable, channel_scoped)`）。
pub const StatusClass = struct {
    code: ErrorCode,
    retryable: bool,
    channel_scoped: bool,
};

/// 分类表的一行，按顺序检查；首个匹配胜出。
///
/// 具体码（408、429、401/403/404）排在包含它们的区间（400..=499 / 500..=599）
/// 之前，以免被兜底区间吞掉。
const StatusRule = struct {
    lo: u16, // 闭区间下界；lo == hi 表示精确匹配
    hi: u16, // 闭区间上界
    code: ErrorCode,
    retryable: bool,
    channel_scoped: bool,
};

/// `status -> (code, retryable, channel_scoped)` 的唯一真源（issue #16）。
const status_rules = [_]StatusRule{
    // 精确匹配在前 —— 它们落在下面的区间里
    .{ .lo = 401, .hi = 401, .code = .invalid_api_key, .retryable = false, .channel_scoped = true },
    .{ .lo = 403, .hi = 403, .code = .invalid_api_key, .retryable = false, .channel_scoped = true },
    .{ .lo = 404, .hi = 404, .code = .invalid_api_key, .retryable = false, .channel_scoped = true },
    .{ .lo = 408, .hi = 408, .code = .upstream_error, .retryable = true, .channel_scoped = false },
    .{ .lo = 429, .hi = 429, .code = .rate_limited, .retryable = true, .channel_scoped = false },
    // 区间在后
    .{ .lo = 400, .hi = 499, .code = .invalid_api_key, .retryable = false, .channel_scoped = false },
    .{ .lo = 500, .hi = 599, .code = .upstream_error, .retryable = true, .channel_scoped = false },
};

/// 把 `status` 分类为 `(code, retryable, channel_scoped)`，按 `status_rules` 顺序。
///
/// 没有行匹配时返回 null（例如非 HTTP 状态）；调用方负责 502 兜底
/// （[`NormalizedError.fromStatus`] 把它们映射到状态 502）。
pub fn classifyHttpStatus(status: u16) ?StatusClass {
    for (status_rules) |rule| {
        if (status >= rule.lo and status <= rule.hi) {
            return .{
                .code = rule.code,
                .retryable = rule.retryable,
                .channel_scoped = rule.channel_scoped,
            };
        }
    }

    return null;
}

test "网关错误体按状态码推导 openai type" {
    const err = NormalizedError.fromStatus(429, "slow down");
    const body = GatewayErrorBody.fromNormalized(&err);
    try std.testing.expectEqualStrings("rate_limited", body.@"error".code);
    try std.testing.expectEqualStrings("rate_limit_error", body.@"error".type);

    const auth = NormalizedError.fromStatus(401, "bad key");
    const auth_body = GatewayErrorBody.fromNormalized(&auth);
    try std.testing.expectEqualStrings("authentication_error", auth_body.@"error".type);
    try std.testing.expectEqualStrings("invalid_api_key", auth_body.@"error".code);
}

const __colocated_test_namespace = @This();

// ---- 从 core/tests/error_status.zig 迁入的就近测试 ----
const test_core_tests_error_status = struct {
    // `NormalizedError.fromStatus` 状态码表行为。
    //
    // **哪个缺陷会让这些测试变红**：`400..=499` 是兜底分支且先匹配优先。若专门的
    // `408` 分支被删、被排到兜底之后、或被标成不可重试，则 `408`（瞬态上游网关
    // 超时）被分类成不可重试的请求错误 → 派发重试循环不再为该失败切换候选。
    // 400/404 对照组钉住另一面：兜底必须保持不可重试，且 408 不得把整个 4xx 变成
    // 可重试。

    const std_ct = @import("std");

    const core = @import("root.zig");

    const code_ct = core.ErrorCode;

    test "上游 408 归类为可重试的上游错误" {
        const err_value = NormalizedError.fromStatus(408, "gateway timeout");
        try std_ct.testing.expectEqual(code_ct.upstream_error, err_value.code);
        try std_ct.testing.expectEqual(@as(u16, 408), err_value.status);
        try std_ct.testing.expect(err_value.retryable);
        try std_ct.testing.expect(!err_value.channel_scoped);
        try std_ct.testing.expectEqualStrings("gateway timeout", err_value.message);
    }

    test "其他 4xx 保持不可重试" {
        for ([_]u16{ 400, 422 }) |status| {
            const err_value = NormalizedError.fromStatus(status, "nope");
            try std_ct.testing.expectEqual(code_ct.invalid_api_key, err_value.code);
            try std_ct.testing.expectEqual(status, err_value.status);
            try std_ct.testing.expect(!err_value.retryable);
            try std_ct.testing.expect(!err_value.channel_scoped);
        }
        // 404 是唯一渠道作用域的 4xx：同样读作 INVALID_API_KEY，但标志告诉派发循环
        // “本渠道缺这个模型，换一个”。
        const not_found = NormalizedError.fromStatus(404, "nope");
        try std_ct.testing.expectEqual(code_ct.invalid_api_key, not_found.code);
        try std_ct.testing.expect(!not_found.retryable);
        try std_ct.testing.expect(not_found.channel_scoped);
    }

    test "相邻可重试状态码不受影响" {
        const throttled = NormalizedError.fromStatus(429, "slow down");
        try std_ct.testing.expectEqual(code_ct.rate_limited, throttled.code);
        try std_ct.testing.expectEqual(@as(u16, 429), throttled.status);
        try std_ct.testing.expect(throttled.retryable);

        const server_error = NormalizedError.fromStatus(503, "unavailable");
        try std_ct.testing.expectEqual(code_ct.upstream_error, server_error.code);
        try std_ct.testing.expectEqual(@as(u16, 503), server_error.status);
        try std_ct.testing.expect(server_error.retryable);
    }

    test "边界状态码按表分类" {
        // 408 落在 400..=499 里但不是兜底：可重试的上游错误，非渠道作用域；
        // 相邻的 409 是普通不可重试 4xx。
        const timeout = NormalizedError.fromStatus(408, "gateway timeout");
        try std_ct.testing.expectEqual(code_ct.upstream_error, timeout.code);
        try std_ct.testing.expectEqual(@as(u16, 408), timeout.status);
        try std_ct.testing.expect(timeout.retryable);
        try std_ct.testing.expect(!timeout.channel_scoped);

        const conflict = NormalizedError.fromStatus(409, "conflict");
        try std_ct.testing.expectEqual(code_ct.invalid_api_key, conflict.code);
        try std_ct.testing.expectEqual(@as(u16, 409), conflict.status);
        try std_ct.testing.expect(!conflict.retryable);
        try std_ct.testing.expect(!conflict.channel_scoped);

        // 401/403 与其他 4xx 共享 INVALID_API_KEY 读法，但它们是渠道作用域：
        // 另一渠道可能成功。
        for ([_]u16{ 401, 403 }) |status| {
            const scoped = NormalizedError.fromStatus(status, "no auth");
            try std_ct.testing.expectEqual(code_ct.invalid_api_key, scoped.code);
            try std_ct.testing.expect(!scoped.retryable);
            try std_ct.testing.expect(scoped.channel_scoped);
        }

        // 5xx 是可重试上游；表外的一切落到 502。
        const server = NormalizedError.fromStatus(500, "internal");
        try std_ct.testing.expectEqual(code_ct.upstream_error, server.code);
        try std_ct.testing.expectEqual(@as(u16, 500), server.status);
        try std_ct.testing.expect(server.retryable);
        try std_ct.testing.expect(!server.channel_scoped);

        // 区间边缘：599 是可重试 5xx 区间顶部；600 与 399 不在任何具体规则内，必须
        // 走 502 兜底；499 是 4xx 区间顶部（不可重试、非渠道作用域）。这些正是
        // STATUS_RULES 的首个匹配/重排缺陷会藏身的边缘。
        const top_5xx = NormalizedError.fromStatus(599, "gateway gone");
        try std_ct.testing.expectEqual(code_ct.upstream_error, top_5xx.code);
        try std_ct.testing.expectEqual(@as(u16, 599), top_5xx.status);
        try std_ct.testing.expect(top_5xx.retryable);

        const above_5xx = NormalizedError.fromStatus(600, "weird");
        try std_ct.testing.expectEqual(code_ct.upstream_error, above_5xx.code);
        try std_ct.testing.expectEqual(@as(u16, 502), above_5xx.status);
        try std_ct.testing.expect(!above_5xx.retryable);

        const below_4xx = NormalizedError.fromStatus(399, "early");
        try std_ct.testing.expectEqual(code_ct.upstream_error, below_4xx.code);
        try std_ct.testing.expectEqual(@as(u16, 502), below_4xx.status);
        try std_ct.testing.expect(!below_4xx.retryable);

        const top_4xx = NormalizedError.fromStatus(499, "client fat finger");
        try std_ct.testing.expectEqual(code_ct.invalid_api_key, top_4xx.code);
        try std_ct.testing.expectEqual(@as(u16, 499), top_4xx.status);
        try std_ct.testing.expect(!top_4xx.retryable);
        try std_ct.testing.expect(!top_4xx.channel_scoped);

        const unknown = NormalizedError.fromStatus(700, "nope");
        try std_ct.testing.expectEqual(code_ct.upstream_error, unknown.code);
        try std_ct.testing.expectEqual(@as(u16, 502), unknown.status);
        try std_ct.testing.expect(!unknown.retryable);
        try std_ct.testing.expect(!unknown.channel_scoped);
    }
};
test {
    std.testing.refAllDecls(test_core_tests_error_status);
}
