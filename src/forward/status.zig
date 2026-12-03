//! 上游状态分类，以及 RFC 9110 的 Retry-After 解析。

const std = @import("std");
const gateway_core = @import("gateway_core");

pub fn classifyUpstreamFailure(
    status: u16,
    body_preview: []const u8,
    retry_after_ms: ?u64,
) gateway_core.NormalizedError {
    const ErrorCode = gateway_core.ErrorCode;
    const classified = if (status == 401 or status == 403)
        .{ ErrorCode.invalid_api_key, status, false }
    else if (status == 429)
        .{ ErrorCode.rate_limited, status, true }
    else if (status == 408 or (status >= 500 and status <= 599))
        .{ ErrorCode.upstream_error, status, true }
    else if (status >= 400 and status <= 499)
        .{ ErrorCode.upstream_error, status, false }
    else
        .{ ErrorCode.upstream_error, @as(u16, 502), false };

    const channel_scoped = !classified[2] and status >= 400 and status <= 499 and
        gateway_core.failure_scope.classifyChannelScope(status) == .channel;

    return .{
        .code = classified[0],
        .status = classified[1],
        .retryable = classified[2],
        .channel_scoped = channel_scoped,
        .message = prefixCodepoints(body_preview, 200),
        .retry_after_ms = if (status == 429) retry_after_ms else null,
    };
}

fn prefixCodepoints(text: []const u8, limit: usize) []const u8 {
    var index: usize = 0;
    var count: usize = 0;
    while (index < text.len and count < limit) : (count += 1) {
        const len = std.unicode.utf8ByteSequenceLength(text[index]) catch return text[0..index];
        if (index + len > text.len) return text[0..index];
        index += len;
    }
    return text[0..index];
}

pub fn parseRetryAfterMs(raw: ?[]const u8, now_ms: i64) ?u64 {
    const text = std.mem.trim(u8, raw orelse return null, " \t\r\n");
    if (text.len == 0) return null;

    if (std.fmt.parseInt(u64, text, 10)) |seconds| return seconds *| 1000 else |_| {}

    const timestamp = parseRfc2822(text) orelse return null;
    if (timestamp <= now_ms) return null;

    return @intCast(timestamp - now_ms);
}

const CivilDate = struct { year: i64, month: u32, day: u32 };

fn parseRfc2822(text: []const u8) ?i64 {
    var tokens = std.mem.tokenizeAny(u8, text, " \t");
    const first = tokens.next() orelse return null;
    const day_text = if (std.mem.endsWith(u8, first, ",")) tokens.next() orelse return null else first;
    const month_text = tokens.next() orelse return null;
    const year_text = tokens.next() orelse return null;
    const time_text = tokens.next() orelse return null;
    const zone_text = tokens.next() orelse return null;
    if (tokens.next() != null) return null;

    const day = std.fmt.parseInt(u32, day_text, 10) catch return null;
    const month = parseMonth(month_text) orelse return null;
    const year = std.fmt.parseInt(i64, year_text, 10) catch return null;
    const date = CivilDate{ .year = year, .month = month, .day = day };
    if (!validDate(date)) return null;

    var clock = std.mem.splitScalar(u8, time_text, ':');
    const hour = std.fmt.parseInt(u32, clock.next() orelse return null, 10) catch return null;
    const minute = std.fmt.parseInt(u32, clock.next() orelse return null, 10) catch return null;
    const second = std.fmt.parseInt(u32, clock.next() orelse return null, 10) catch return null;
    if (clock.next() != null or hour > 23 or minute > 59 or second > 60) return null;
    const offset = parseZone(zone_text) orelse return null;

    // 日期换算到 Unix 日后减去时区偏移；闰秒按第 59 秒处理。
    const days = daysFromCivil(date);
    const local = days * 86_400 + @as(i64, hour) * 3600 + @as(i64, minute) * 60 + @min(second, 59);
    return (local - offset) * 1000;
}

fn parseMonth(text: []const u8) ?u32 {
    const names = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    for (names, 1..) |name, month| if (std.ascii.eqlIgnoreCase(text, name)) return @intCast(month);
    return null;
}

fn parseZone(text: []const u8) ?i64 {
    if (std.ascii.eqlIgnoreCase(text, "GMT") or
        std.ascii.eqlIgnoreCase(text, "UT") or
        std.ascii.eqlIgnoreCase(text, "UTC") or
        std.mem.eql(u8, text, "+0000") or
        std.mem.eql(u8, text, "-0000")) return 0;
    if (text.len != 5 or (text[0] != '+' and text[0] != '-')) return null;
    const hours = std.fmt.parseInt(i64, text[1..3], 10) catch return null;
    const minutes = std.fmt.parseInt(i64, text[3..5], 10) catch return null;
    if (hours > 23 or minutes > 59) return null;
    const seconds = (hours * 60 + minutes) * 60;
    return if (text[0] == '+') seconds else -seconds;
}

fn validDate(date: CivilDate) bool {
    if (date.month < 1 or date.month > 12 or date.day < 1) return false;
    const leap = @mod(date.year, 4) == 0 and (@mod(date.year, 100) != 0 or @mod(date.year, 400) == 0);
    const days = [_]u32{ 31, if (leap) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    return date.day <= days[date.month - 1];
}

/// Howard Hinnant 的 civil-to-days 变换，返回自 Unix 纪元以来的天数。
fn daysFromCivil(date: CivilDate) i64 {
    const adjusted_year = date.year - @as(i64, if (date.month <= 2) 1 else 0);
    const era = @divFloor(adjusted_year, 400);
    const year_of_era = adjusted_year - era * 400;
    const shifted_month: i64 = @intCast(date.month);
    const month_prime = shifted_month + (if (date.month > 2) @as(i64, -3) else 9);
    const day_of_year = @divFloor(153 * month_prime + 2, 5) + date.day - 1;
    const day_of_era = year_of_era * 365 + @divFloor(year_of_era, 4) - @divFloor(year_of_era, 100) + day_of_year;
    return era * 146097 + day_of_era - 719468;
}

const __colocated_test_namespace = @This();

// ---- 同文件测试，来源于 forward/tests/classify_status.zig ----
const test_forward_tests_classify_status = struct {
    // 与 core 的状态分类保持一致，并覆盖 Retry-After 的解析边界。

    const std_ct = @import("std");

    const forward = @import("root.zig");

    const gateway_core_ct = @import("gateway_core");

    const now_ms: i64 = 1_700_000_000_000;

    test "上游 408 可重试，普通 4xx 为致命错误" {
        const timeout = forward.status.classifyUpstreamFailure(408, "timeout", null);
        try std_ct.testing.expectEqual(gateway_core_ct.ErrorCode.upstream_error, timeout.code);
        try std_ct.testing.expect(timeout.retryable);

        const bad = forward.status.classifyUpstreamFailure(400, "bad request", null);
        try std_ct.testing.expectEqual(gateway_core_ct.ErrorCode.upstream_error, bad.code);
        try std_ct.testing.expect(!bad.retryable);

        const rate = forward.status.classifyUpstreamFailure(429, "slow down", 2_000);
        try std_ct.testing.expectEqual(gateway_core_ct.ErrorCode.rate_limited, rate.code);
        try std_ct.testing.expect(rate.retryable);
        try std_ct.testing.expectEqual(@as(?u64, 2_000), rate.retry_after_ms);
    }

    test "egress 与 core 表在标志上一致并保留文档约定的 code 差异" {
        var status: u16 = 100;
        while (status <= 600) : (status += 1) {
            const actual = forward.status.classifyUpstreamFailure(status, "x", null);
            if (gateway_core_ct.classifyHttpStatus(status)) |expected| {
                try std_ct.testing.expectEqual(expected.retryable, actual.retryable);
                try std_ct.testing.expectEqual(expected.channel_scoped, actual.channel_scoped);
                const generic_4xx = status >= 400 and status <= 499 and
                    status != 401 and status != 403 and status != 408 and status != 429;
                if (generic_4xx) {
                    try std_ct.testing.expectEqual(gateway_core_ct.ErrorCode.invalid_api_key, expected.code);
                    try std_ct.testing.expectEqual(gateway_core_ct.ErrorCode.upstream_error, actual.code);
                } else {
                    try std_ct.testing.expectEqual(expected.code, actual.code);
                }
            } else {
                try std_ct.testing.expectEqual(gateway_core_ct.ErrorCode.upstream_error, actual.code);
                try std_ct.testing.expect(!actual.retryable);
                try std_ct.testing.expect(!actual.channel_scoped);
            }
        }
    }

    test "Retry-After 将 delta 秒换算为 ms" {
        try std_ct.testing.expectEqual(@as(?u64, 120_000), forward.status.parseRetryAfterMs("120", now_ms));
        try std_ct.testing.expectEqual(@as(?u64, 0), forward.status.parseRetryAfterMs("0", now_ms));
    }

    test "Retry-After 的 http date 未来时间返回 delta，过去时间返回 null" {
        try std_ct.testing.expectEqual(
            @as(?u64, 6_400_000),
            forward.status.parseRetryAfterMs("Wed, 15 Nov 2023 00:00:00 GMT", now_ms),
        );
        try std_ct.testing.expect(forward.status.parseRetryAfterMs("Sun, 06 Nov 1994 08:49:37 GMT", now_ms) == null);
        try std_ct.testing.expect(forward.status.parseRetryAfterMs("Tue, 14 Nov 2023 22:13:20 UTC", now_ms) == null);
    }

    test "Retry-After 为负数或无效内容时返回 null" {
        try std_ct.testing.expect(forward.status.parseRetryAfterMs(null, now_ms) == null);
        try std_ct.testing.expect(forward.status.parseRetryAfterMs("", now_ms) == null);
        try std_ct.testing.expect(forward.status.parseRetryAfterMs("-1", now_ms) == null);
        try std_ct.testing.expect(forward.status.parseRetryAfterMs("not a date", now_ms) == null);
    }
};
test {
    std.testing.refAllDecls(test_forward_tests_classify_status);
}
