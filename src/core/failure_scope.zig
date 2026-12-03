//! P1-B 渠道相关性分类：401/403（凭据）与 404（本渠道缺该模型）换渠道可能成功
//! → Channel；400/413/422（请求本身坏）任何渠道都失败 → Request。
//! 参考：api-hub 的确定性错误降级（:466-474）与 sub2api 的三态 `NextAccountAction`。

const std = @import("std");
const error_mod = @import("error.zig");

/// 单个 4xx 失败是否值得换渠道重试。
pub const FailureScope = enum {
    /// 另一渠道可能成功。
    channel,
    /// 请求本身有错；换渠道无用。
    request,
};

/// 仅针对 “渠道作用域 4xx” 的分类。5xx/429 不走这个函数（可重试分类已由
/// forward 的 `classify_status` 决定）。委托 [`error_mod.classifyHttpStatus`]：共享表
/// 住在 core（dispatch 依赖 core，绝不反向），所以一张表同时驱动两个 crate，
/// 没有重复的内联分类。
pub fn classifyChannelScope(status: u16) FailureScope {
    if (error_mod.classifyHttpStatus(status)) |class| {
        if (class.channel_scoped) return .channel;
    }

    return .request;
}

/// 识别 “上下文窗口超限” 家族的上游错误（请求放不进所选模型的上下文窗口）。
///
/// 对上游错误**消息预览**做大小写不敏感匹配（forward 已携带 2048 字节 lossy
/// 解码）；各提供方措辞不同 —— `OpenAI` 返回 `context_length_exceeded`，
/// Anthropic 说 “prompt is too long”，Gemini 说 “exceeds the maximum number of
/// tokens”。生产日志出现新措辞时扩充列表；假阴性退化为既有行为（错误透传、
/// 不升级），假阳性只多花一轮派发。
pub fn isContextOverflow(status: u16, message: []const u8) bool {
    if (status != 400 and status != 413) return false;
    const needles = [_][]const u8{
        "context_length_exceeded",
        "maximum context length",
        "context length",
        "prompt is too long",
        "exceeds the maximum number of tokens",
        "context window",
        "too many input tokens",
        "input tokens exceed",
    };

    for (needles) |needle| {
        if (std.ascii.findIgnoreCase(message, needle) != null) return true;
    }

    return false;
}

test "渠道作用域状态映射到 channel" {
    for ([_]u16{ 401, 403, 404 }) |status| {
        try std.testing.expectEqual(FailureScope.channel, classifyChannelScope(status));
    }
}

test "请求作用域状态映射到 request" {
    for ([_]u16{ 400, 413, 422, 500, 429 }) |status| {
        try std.testing.expectEqual(FailureScope.request, classifyChannelScope(status));
    }
}

test "上下文溢出匹配忽略大小写且限定状态码" {
    try std.testing.expect(isContextOverflow(400, "Error: CONTEXT_LENGTH_EXCEEDED for model"));
    try std.testing.expect(isContextOverflow(413, "the prompt is too long"));
    try std.testing.expect(isContextOverflow(400, "Input tokens exceed the limit"));
    try std.testing.expect(!isContextOverflow(429, "context length"));
    try std.testing.expect(!isContextOverflow(400, "something else"));
}

const __colocated_test_namespace = @This();

// ---- 从 core/tests/failure_scope.zig 迁入的就近测试 ----
const test_core_tests_failure_scope = struct {
    // P1-B 渠道相关性分类场景登记（断言在 P1-B 落地时填入）。
    //
    // 预期：401/403（凭据）、404（渠道缺此模型）→ [`FailureScope.channel`] —— 另一
    // 渠道可能成功；400/413/422（请求本身坏）→ [`FailureScope.request`] —— 任何渠道
    // 都失败。5xx/429 不由 `classify_channel_scope` 处理：可重试分类已由
    // `gateway_forward::status::classify_status` 决定，这个函数只消费 4xx。
    //
    // 重试循环内的降级行为（切换 / 仅在最后候选透传 / Neutral 上报）由
    // `channel_downgrade.rs` 覆盖；端到端双渠道降级由
    // `bin/api/tests/route_resolution.rs` P0-2 覆盖。

    const std_ct = @import("std");

    const core = @import("root.zig");

    test "渠道作用域 4xx 映射到 channel" {
        for ([_]u16{ 401, 403, 404 }) |status| {
            try std_ct.testing.expectEqual(
                FailureScope.channel,
                classifyChannelScope(status),
            );
        }
    }

    test "请求作用域 4xx 映射到 request" {
        for ([_]u16{ 400, 413, 422 }) |status| {
            try std_ct.testing.expectEqual(
                FailureScope.request,
                classifyChannelScope(status),
            );
        }
    }
};
test {
    std.testing.refAllDecls(test_core_tests_failure_scope);
}

// ---- 从 dispatch/tests/dispatch_filters.zig 迁入的就近测试 ----
const test_dispatch_tests_dispatch_filters = struct {
    const std_ct = @import("std");

    // ---------------------------------------------------------------------------
    // 上下文溢出分类器与上下文窗口下限提升
    // ---------------------------------------------------------------------------

    test "上下文溢出分类器覆盖各服务商表述" {
        try std_ct.testing.expect(isContextOverflow(400, "{\"error\":{\"code\":\"context_length_exceeded\"}}"));
        try std_ct.testing.expect(isContextOverflow(400, "This model's maximum context length is 8192 tokens"));
        try std_ct.testing.expect(isContextOverflow(400, "messages: prompt is too long: 200000 tokens > 128000"));
        try std_ct.testing.expect(isContextOverflow(413, "exceeds the maximum number of tokens"));
        try std_ct.testing.expect(!isContextOverflow(500, "internal server error"));
        try std_ct.testing.expect(!isContextOverflow(400, "invalid api key format"));
    }
};
test {
    std.testing.refAllDecls(test_dispatch_tests_dispatch_filters);
}
