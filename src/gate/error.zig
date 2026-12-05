//! `error` — 拒绝原因 + [OI] 风格 4xx 响应体。
//!
//! Rust 侧是 `enum Rejection`（`thiserror::Display`）+ `rejection_to_response`
//! （axum `IntoResponse`）。Zig 侧把状态码 / 错误码 / 消息拆成 `status`、`code`、
//! `message` 三个方法，`rejectionToResponse` 组装与 Rust 同形的 JSON 错误体：
//!
//! ```json
//! {"error": {"code": "model_forbidden", "message": "model forbidden: gpt-4"}}
//! ```
//!
//! 消息文本逐字对齐 Rust `Display`，客户端与测试按它定位问题（`group` / `model`
//! 等上下文必须出现在消息里）。
//!
//! 变体命名：Rust 的 CamelCase 变体在 Zig 用 snake_case 标签（语言惯例），一对一
//! 映射见每个变体的注释。

const std = @import("std");
const Allocator = std.mem.Allocator;
const gateway_pipeline = @import("gateway_pipeline");

/// 闸门拒绝原因。
pub const Rejection = union(enum) {
    /// 401 — key 未找到
    invalid_api_key,
    /// 401 — token 过期
    token_expired,
    /// 401 — 用户不存在
    user_not_found,
    /// 403 — 用户被禁用
    user_disabled,
    /// 401 — `auth_version` 不匹配（改密后旧 token 立即失效）
    token_auth_version_mismatch,
    /// 403 — IP 不在白名单
    ip_not_allowed,
    /// 500 — 装配错误：上一个闸门没有填 token
    auth_skipped,
    /// 402 — 余额不足
    insufficient_quota: InsufficientQuota,
    /// 429 — 超过速率限制
    rate_limited,
    /// 400 — 请求体缺少 model
    model_not_specified,
    /// 403 — 模型不在 token 白名单
    model_forbidden: ModelForbidden,
    /// 429 — 灰名单封禁中
    graylisted,
    /// 429 — 并发槽耗尽
    concurrency_exhausted,
    /// 413 — 请求体过大
    payload_too_large,

    pub const InsufficientQuota = struct { remaining: i64, cost: i64 };
    pub const ModelForbidden = struct { model: []const u8 };

    /// HTTP 状态码 —— 与 Rust `rejection_to_response` 的固定映射一致。
    pub fn status(self: Rejection) u16 {
        return switch (self) {
            .invalid_api_key,
            .token_expired,
            .user_not_found,
            .token_auth_version_mismatch,
            => 401,
            .user_disabled, .ip_not_allowed, .model_forbidden, .auth_skipped => 500,
            .insufficient_quota => 402,
            .rate_limited,
            .graylisted,
            .concurrency_exhausted,
            => 429,
            .model_not_specified => 400,
            .payload_too_large => 413,
        };
    }

    /// 机器可读错误码 —— 与 Rust 侧字符串常量逐字一致。
    pub fn code(self: Rejection) []const u8 {
        return switch (self) {
            .invalid_api_key => "invalid_api_key",
            .token_expired => "token_expired",
            .user_not_found => "user_not_found",
            .user_disabled => "user_disabled",
            .token_auth_version_mismatch => "auth_version_mismatch",
            .ip_not_allowed => "ip_not_allowed",
            .auth_skipped => "internal",
            .insufficient_quota => "insufficient_quota",
            .rate_limited => "rate_limited",
            .model_not_specified => "model_not_specified",
            .model_forbidden => "model_forbidden",
            .graylisted => "graylisted",
            .concurrency_exhausted => "concurrency_exhausted",
            .payload_too_large => "payload_too_large",
        };
    }

    /// 人类可读消息（Rust `Display` 的逐字对应物）。
    ///
    /// 总是返回新分配的内存，调用方统一 `free`（错误路径不在热路径上，一致性优先
    /// 于省一次分配）。
    pub fn message(self: Rejection, allocator: Allocator) Allocator.Error![]u8 {
        return switch (self) {
            .invalid_api_key => allocator.dupe(u8, "invalid api key"),
            .token_expired => allocator.dupe(u8, "token expired"),
            .user_not_found => allocator.dupe(u8, "user not found"),
            .user_disabled => allocator.dupe(u8, "user disabled"),
            .token_auth_version_mismatch => allocator.dupe(u8, "auth version mismatch"),
            .ip_not_allowed => allocator.dupe(u8, "ip not allowed"),
            .auth_skipped => allocator.dupe(u8, "auth skipped: previous gate did not fill token"),
            .insufficient_quota => |quota| std.fmt.allocPrint(
                allocator,
                "insufficient quota: remaining={d} cost={d}",
                .{ quota.remaining, quota.cost },
            ),
            .rate_limited => allocator.dupe(u8, "rate limited"),
            .model_not_specified => allocator.dupe(u8, "model not specified"),
            .model_forbidden => |forbidden| std.fmt.allocPrint(
                allocator,
                "model forbidden: {s}",
                .{forbidden.model},
            ),

            .graylisted => allocator.dupe(u8, "graylisted"),
            .concurrency_exhausted => allocator.dupe(u8, "concurrency exhausted"),
            .payload_too_large => allocator.dupe(u8, "payload too large"),
        };
    }
};

const RejectionJsonEnvelope = struct {
    @"error": struct {
        code: []const u8,
        message: []const u8,
    },
};

/// 拒绝原因 → HTTP 响应（`axum::response::Response` 的对应物）。
///
/// 响应体与头部由 `allocator` 拥有；调用方在消费完响应后释放（`Response.deinit`
/// 只释放流式 body，缓冲 body 与 header 由请求所有者释放）。
pub fn rejectionToResponse(allocator: Allocator, rejection: Rejection) Allocator.Error!gateway_pipeline.Response {
    const message = try rejection.message(allocator);
    defer allocator.free(message);

    const body = try std.json.Stringify.valueAlloc(allocator, RejectionJsonEnvelope{
        .@"error" = .{ .code = rejection.code(), .message = message },
    }, .{});
    errdefer allocator.free(body);

    const headers = try allocator.alloc(gateway_pipeline.Header, 1);
    headers[0] = .{ .name = "content-type", .value = "application/json" };

    return .{
        .status = rejection.status(),
        .headers = headers,
        .body = .{ .bytes = body },
    };
}

const __colocated_test_namespace = @This();
