//! `wordlist` —— 过滤词配置（门面 `Config::security` 的值）
//!
//! Rust 派生 `Deserialize` + 容器级 `#[serde(default)]`。这棵树中没有
//! serde：消费者从自己的配置源构建值，并在装配时交出。默认值只存在于
//! 一个位置 —— 下方的 `default` 常量 —— 因此部分配置不会偏离默认值。

const std = @import("std");

/// 过滤词配置。
pub const FilterConfig = struct {
    /// 过滤词列表；为空 = 不过滤。
    words: []const []const u8 = &.{},
    /// 命中时使用的替换文本。
    replacement: []const u8 = "***",
    /// 是否过滤请求（输入）。
    filter_request: bool = true,
    /// 是否过滤响应（输出，包括流式响应）。
    filter_response: bool = true,

    /// 与 Rust `Default` 实现完全一致：空词表、`***` 替换文本，两个开关均开启。
    pub const initial: FilterConfig = .{};
};

test "默认配置符合文档约定" {
    const config = FilterConfig.initial;
    try std.testing.expectEqual(@as(usize, 0), config.words.len);
    try std.testing.expectEqualStrings("***", config.replacement);
    try std.testing.expect(config.filter_request);
    try std.testing.expect(config.filter_response);
}

const __colocated_test_namespace = @This();

// ---- 从 security/tests/filter.zig 就地放置的测试 ----
const test_security_tests_filter = struct {
    // 过滤词测试 —— `WordFilter` 一次性过滤，以及 `StreamFilter` 跨块流式过滤。
    //
    // 断言的是消费者可观察的契约：过滤后的输出和零分配快速路径。
    // 单次 `push` 返回多少字节属于内部保留策略，不对其作固定要求。

    const std_ct = @import("std");

    const security = @import("root.zig");

    const Allocator = std_ct.mem.Allocator;

    fn isBorrowed(result: security.WordFilter.FilterOutcome) bool {
        return switch (result) {
            .borrowed => true,
            .owned => false,
        };
    }

    // 将块序列输入 `StreamFilter`，返回所有 `push` 输出与 `flush` 结果的拼接。
    //
    // 这是 `StreamFilter` 的唯一契约：客户端看到拼接后的流，而单次 `push`
    // 返回多少字节属于内部保留策略，测试不得固定该行为。
    fn drive(gpa: Allocator, words: []const []const u8, replacement: []const u8, chunks: []const []const u8) ![]u8 {
        var filter = try security.WordFilter.init(gpa, .{ .words = words, .replacement = replacement });
        defer filter.deinit();
        var stream = security.StreamFilter.init(gpa, &filter);
        defer stream.deinit();

        var out: std_ct.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        for (chunks) |chunk| {
            const emitted = try stream.push(chunk);
            defer gpa.free(emitted);
            try out.appendSlice(gpa, emitted);
        }
        const tail = try stream.flush();
        defer gpa.free(tail);
        try out.appendSlice(gpa, tail);
        return out.toOwnedSlice(gpa);
    }

    fn expectDrive(
        words: []const []const u8,
        replacement: []const u8,
        chunks: []const []const u8,
        expected: []const u8,
    ) !void {
        const actual = try drive(std_ct.testing.allocator, words, replacement, chunks);
        defer std_ct.testing.allocator.free(actual);
        try std_ct.testing.expectEqualStrings(expected, actual);
    }

    // `wordlist.zig` 中 `FilterConfig` 的默认行为就是已记录的配置。
    test "FilterConfig 默认值符合约定" {
        // 仅提供词表时，替换文本应为 "***"，两个开关均应为 true。
        const config: security.FilterConfig = .{ .words = &.{"secret"} };
        try std_ct.testing.expectEqualStrings("***", config.replacement);
        try std_ct.testing.expect(config.filter_request);
        try std_ct.testing.expect(config.filter_response);
    }
};
test {
    std.testing.refAllDecls(test_security_tests_filter);
}
