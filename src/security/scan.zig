//! 过滤词扫描 —— 一次性文本过滤（[`WordFilter`]）与跨块流式过滤
//! （[`StreamFilter`]）
//!
//! Rust 原实现构建 `aho-corasick` 自动机。Zig 0.17 标准库没有 Aho-Corasick
//! 实现，因此本文件提供真正的自动机：在 ASCII 折叠后的字节上构建 goto trie，
//! 通过 BFS 构建失败链接，并合并输出链接，使每个状态都能报告所有在此结束
//! 的模式。匹配采用 `aho-corasick` 默认匹配种类的标准（最左优先）语义：
//! 报告非重叠匹配，优先选择最早的起点；起点相同时，优先选择词表中先声明
//! 的模式。
//!
//! 接线位置与配置格式在 crate 根模块中说明。

const std = @import("std");

const wordlist = @import("wordlist.zig");

/// ASCII 大小写折叠：只折叠 ASCII 字母；CJK 与其余 UTF-8 字节逐字节比较，
/// 与 `AhoCorasick::builder().ascii_case_insensitive(true)` 完全一致。
fn foldByte(byte: u8) u8 {
    return std.ascii.toLower(byte);
}

/// 一个 trie 状态。
const Node = struct {
    /// 以折叠后字节为键的稀疏 goto 边。
    edges: std.AutoHashMapUnmanaged(u8, u32) = .empty,
    /// trie 中可达的最长真后缀状态。
    fail: u32 = 0,
    /// 在此结束匹配的模式索引，包括继承的输出链接。
    outputs: std.ArrayListUnmanaged(u32) = .empty,
};

/// 源坐标中的一个匹配。
const Match = struct {
    start: usize,
    end: usize,
    pattern: u32,
};

/// 一次性文本过滤器：ASCII 大小写不敏感的词表扫描与替换。
///
/// 空词表可以成功构建，但永远不会匹配；没有匹配时，[`filter`] 返回
/// `borrowed`（零分配热路径）。
pub const WordFilter = struct {
    gpa: std.mem.Allocator,
    /// 按配置顺序（优先级顺序）持有的模式副本。
    patterns: [][]u8,
    /// 替换文本（一个自有副本；Rust 原实现为每个模式克隆一次，
    /// 但所有克隆的值都相同）。
    replacement: []u8,
    max_pattern_len: usize,
    nodes: std.ArrayListUnmanaged(Node),

    /// [`filter`] 的结果：没有匹配时为 borrowed，否则为 owned。
    /// 将 Rust 的 `Cow<'a, str>` 拆分显式表达出来。
    pub const FilterOutcome = union(enum) {
        borrowed: []const u8,
        owned: []u8,

        pub fn slice(self: FilterOutcome) []const u8 {
            return switch (self) {
                .borrowed => |text| text,
                .owned => |text| text,
            };
        }

        pub fn deinit(self: FilterOutcome, gpa: std.mem.Allocator) void {
            switch (self) {
                .borrowed => {},
                .owned => |text| gpa.free(text),
            }
        }
    };

    /// 从 [`wordlist.FilterConfig`] 构建。
    ///
    /// 丢弃空条目：空模式会在每个字符间隙匹配，因此 `words = [""]` 之类的
    /// 笔误会把 `"a bad"` 变成 `"XaX XbXaXdX"`，让 `hasMatch` 永远为真，
    /// 并破坏零分配快速路径。配置是信任边界，因此必须拒绝空条目。
    ///
    /// Rust 原实现无法构建自动机时会 panic（静默失败的过滤器会让网关
    /// 失去过滤）。这里的自动机没有状态数上限；唯一失败是分配失败，该错误
    /// 会返回给调用方决定 —— 不存在“不过滤也继续运行”的路径。
    pub fn init(gpa: std.mem.Allocator, config: wordlist.FilterConfig) std.mem.Allocator.Error!WordFilter {
        var self: WordFilter = .{
            .gpa = gpa,
            .patterns = &.{},
            .replacement = &.{},
            .max_pattern_len = 0,
            .nodes = .empty,
        };
        errdefer self.deinit();

        self.replacement = try gpa.dupe(u8, config.replacement);

        var patterns: std.ArrayList([]u8) = .empty;
        errdefer {
            for (patterns.items) |pattern| gpa.free(pattern);
            patterns.deinit(gpa);
        }

        var max_pattern_len: usize = 0;
        for (config.words) |word| {
            if (word.len == 0) continue;
            const pattern = try gpa.dupe(u8, word);
            errdefer gpa.free(pattern);
            try patterns.append(gpa, pattern);
            max_pattern_len = @max(max_pattern_len, word.len);
        }

        // 列表转成切片后，patterns 数组的所有权交给 self。
        self.patterns = try patterns.toOwnedSlice(gpa);
        self.max_pattern_len = max_pattern_len;

        // 根状态，然后每个模式对应一条路径。
        try self.nodes.append(gpa, .{});
        for (self.patterns, 0..) |pattern, pattern_index| {
            var state: u32 = 0;
            for (pattern) |byte| {
                const folded = foldByte(byte);
                const gop = try self.nodes.items[state].edges.getOrPut(gpa, folded);
                if (!gop.found_existing) {
                    gop.value_ptr.* = @intCast(self.nodes.items.len);
                    try self.nodes.append(gpa, .{});
                }
                state = gop.value_ptr.*;
            }
            try self.nodes.items[state].outputs.append(gpa, @intCast(pattern_index));
        }

        try self.buildFailureLinks();
        return self;
    }

    pub fn deinit(self: *WordFilter) void {
        const gpa = self.gpa;

        for (self.nodes.items) |*node| {
            node.edges.deinit(gpa);
            node.outputs.deinit(gpa);
        }
        self.nodes.deinit(gpa);

        for (self.patterns) |pattern| gpa.free(pattern);
        if (self.patterns.len != 0) gpa.free(self.patterns);

        if (self.replacement.len != 0) gpa.free(self.replacement);

        self.* = .{
            .gpa = gpa,
            .patterns = &.{},
            .replacement = &.{},
            .max_pattern_len = 0,
            .nodes = .empty,
        };
    }

    /// 过滤文本（ASCII 大小写不敏感），用配置的 `replacement` 替换匹配。
    ///
    /// 没有匹配或词表为空时返回 `borrowed` —— 大多数请求不会匹配，这是
    /// 热路径，因此不得分配响应体。（发现匹配会分配一个小型临时列表。）
    pub fn filter(self: *const WordFilter, gpa: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!FilterOutcome {
        if (self.patterns.len == 0) return .{ .borrowed = text };

        const matches = try self.collectMatches(gpa, text);
        defer gpa.free(matches);
        if (matches.len == 0) return .{ .borrowed = text };

        var out_len: usize = 0;
        var cursor: usize = 0;
        for (matches) |match| {
            out_len += (match.start - cursor) + self.replacement.len;
            cursor = match.end;
        }
        out_len += text.len - cursor;

        const out = try gpa.alloc(u8, out_len);
        errdefer gpa.free(out);

        var out_pos: usize = 0;
        cursor = 0;
        for (matches) |match| {
            const segment = text[cursor..match.start];
            @memcpy(out[out_pos..][0..segment.len], segment);
            out_pos += segment.len;
            @memcpy(out[out_pos..][0..self.replacement.len], self.replacement);
            out_pos += self.replacement.len;
            cursor = match.end;
        }

        const tail = text[cursor..];
        @memcpy(out[out_pos..][0..tail.len], tail);

        return .{ .owned = out };
    }

    /// 流式过滤的发送边界：`text` 中可以安全输出的字节数。
    ///
    /// 规则：末尾 `max_pattern_len - 1` 个字节可能是跨越块边界的词的前半
    /// 部分，必须保留；已完成的匹配无需等待，因此边界取“最后一个匹配的
    /// 终点”与“`len - hold`”中的较大值。边界永远不会落在匹配内部。
    ///
    /// 返回值会回退到 UTF-8 字符边界。
    pub fn emitBoundary(self: *const WordFilter, gpa: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!usize {
        const hold = self.max_pattern_len -| 1;
        const by_len = text.len -| hold;
        var by_match: usize = 0;
        const matches = try self.collectMatches(gpa, text);
        defer gpa.free(matches);
        if (matches.len != 0) by_match = matches[matches.len - 1].end;
        return floorCharBoundary(text, @max(by_len, by_match));
    }

    /// 词表是否为空（调用方可以完全跳过过滤）。
    pub fn isEmpty(self: *const WordFilter) bool {
        return self.patterns.len == 0;
    }

    /// 检查是否存在匹配，供只需要是/否答案的调用方使用。
    pub fn hasMatch(self: *const WordFilter, text: []const u8) bool {
        var state: u32 = 0;
        for (text) |byte| {
            const folded = foldByte(byte);
            while (true) {
                if (self.nodes.items[state].edges.get(folded)) |next_state| {
                    state = next_state;
                    break;
                }
                if (state == 0) break;
                state = self.nodes.items[state].fail;
            }
            if (self.nodes.items[state].outputs.items.len != 0) return true;
        }
        return false;
    }

    // ---------- 自动机内部实现 ----------

    fn buildFailureLinks(self: *WordFilter) std.mem.Allocator.Error!void {
        const gpa = self.gpa;
        var queue: std.ArrayList(u32) = .empty;
        defer queue.deinit(gpa);

        // 深度为 1 的状态失败时回到根状态。
        var root_edges = self.nodes.items[0].edges.iterator();
        while (root_edges.next()) |entry| {
            try queue.append(gpa, entry.value_ptr.*);
        }

        var head: usize = 0;
        while (head < queue.items.len) : (head += 1) {
            const state = queue.items[head];
            var edges = self.nodes.items[state].edges.iterator();
            while (edges.next()) |entry| {
                const byte = entry.key_ptr.*;
                const child = entry.value_ptr.*;

                var fail = self.nodes.items[state].fail;
                var target: u32 = 0;
                while (true) {
                    if (self.nodes.items[fail].edges.get(byte)) |next_state| {
                        target = next_state;
                        break;
                    }
                    if (fail == 0) break;
                    fail = self.nodes.items[fail].fail;
                }
                self.nodes.items[child].fail = target;

                // 输出链接：在失败状态结束的每个模式也会在这里结束
                // （失败状态更浅，且已完成处理）。
                for (self.nodes.items[target].outputs.items) |pattern| {
                    try self.nodes.items[child].outputs.append(gpa, pattern);
                }

                try queue.append(gpa, child);
            }
        }
    }

    /// `text` 中的所有匹配，解析为标准的最左优先非重叠集合。
    fn collectMatches(self: *const WordFilter, gpa: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]Match {
        var found: std.ArrayList(Match) = .empty;
        defer found.deinit(gpa);

        var state: u32 = 0;
        for (text, 0..) |byte, index| {
            const folded = foldByte(byte);
            while (true) {
                if (self.nodes.items[state].edges.get(folded)) |next_state| {
                    state = next_state;
                    break;
                }
                if (state == 0) break;
                state = self.nodes.items[state].fail;
            }
            for (self.nodes.items[state].outputs.items) |pattern| {
                const len = self.patterns[pattern].len;
                try found.append(gpa, .{
                    .start = index + 1 - len,
                    .end = index + 1,
                    .pattern = pattern,
                });
            }
        }

        std.mem.sort(Match, found.items, {}, struct {
            fn lessThan(_: void, a: Match, b: Match) bool {
                if (a.start != b.start) return a.start < b.start;
                return a.pattern < b.pattern;
            }
        }.lessThan);

        // 排序后按源坐标跳过重叠项，保证最左优先且非重叠。
        var resolved: std.ArrayList(Match) = .empty;
        errdefer resolved.deinit(gpa);
        var cursor: usize = 0;
        for (found.items) |match| {
            if (match.start < cursor) continue;
            try resolved.append(gpa, match);
            cursor = match.end;
        }

        return resolved.toOwnedSlice(gpa);
    }
};

/// 将索引回退到最近的 UTF-8 字符边界（绝不前进）。
/// `at` 处的续字节属于一个更早开始的字符。
fn floorCharBoundary(text: []const u8, at: usize) usize {
    if (at >= text.len) return text.len;
    var index = at;
    while (index > 0 and (text[index] & 0xC0) == 0x80) : (index -= 1) {}
    return index;
}

/// 跨块流式过滤器：处理网络层拆成任意长度的流式文本（例如 SSE）。
///
/// 过滤词可能跨越块边界（`"my sec"` + `"ret here"`），单独看哪一块都不匹配。
/// 因此 `push` 只输出**已确定不再参与匹配**的前缀，并将其余部分保留在
/// `pending` 中供下一块使用。拆分发生在替换前的源坐标系统中，只替换待
/// 发送的前缀 —— 反过来（先替换，再按源长度拆分）会错位，甚至可能因
/// 替换改变长度而越界 panic。
pub const StreamFilter = struct {
    gpa: std.mem.Allocator,
    filter: *const WordFilter,
    /// 尚未确认可发送的**源文本**（未替换）。
    pending: std.ArrayList(u8) = .empty,

    /// 从共享的 [`WordFilter`] 创建流式过滤器。过滤器必须比流式过滤器
    /// 活得更久（对应 Rust 的 `Arc<WordFilter>` 借用）。
    pub fn init(gpa: std.mem.Allocator, filter: *const WordFilter) StreamFilter {
        return .{ .gpa = gpa, .filter = filter };
    }

    pub fn deinit(self: *StreamFilter) void {
        self.pending.deinit(self.gpa);
        self.* = undefined;
    }

    /// 推送一个块，返回已确认可安全输出的（过滤后）文本。
    /// 返回的切片归调用方所有。
    ///
    /// 空词表时块不经缓冲直接通过；缓冲只会毫无理由地增加首字符延迟。
    ///
    /// 契约：按顺序拼接所有 `push` 返回值，再追加 [`flush`] 的结果，等价于
    /// 对完整源文本调用一次 [`WordFilter.filter`]。单次调用返回多少字节
    /// 属于内部保留策略。
    pub fn push(self: *StreamFilter, chunk: []const u8) std.mem.Allocator.Error![]u8 {
        if (self.filter.isEmpty()) return try self.gpa.dupe(u8, chunk);

        try self.pending.appendSlice(self.gpa, chunk);

        const at = try self.filter.emitBoundary(self.gpa, self.pending.items);
        if (at == 0) return try self.gpa.alloc(u8, 0);

        const result = try self.filter.filter(self.gpa, self.pending.items[0..at]);
        const emitted: []u8 = switch (result) {
            .borrowed => |text| try self.gpa.dupe(u8, text),
            .owned => |text| text,
        };

        // 只丢弃已发送的源前缀，尾部仍按未替换的源坐标保留。
        const tail_len = self.pending.items.len - at;
        std.mem.copyForwards(u8, self.pending.items[0..tail_len], self.pending.items[at..]);
        self.pending.shrinkRetainingCapacity(tail_len);
        return emitted;
    }

    /// 流结束时发送 `pending` 中剩余的全部内容（已过滤）。
    ///
    /// 随后状态重置，因此同一实例可以服务下一条流。
    pub fn flush(self: *StreamFilter) std.mem.Allocator.Error![]u8 {
        const result = try self.filter.filter(self.gpa, self.pending.items);
        const emitted: []u8 = switch (result) {
            .borrowed => |text| try self.gpa.dupe(u8, text),
            .owned => |text| text,
        };
        self.pending.clearRetainingCapacity();
        return emitted;
    }
};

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

    // 空词表时，`WordFilter.isEmpty` 返回 true，过滤器返回原文本
    // （零分配）。
    test "空词表时过滤器原样返回文本" {
        const gpa = std_ct.testing.allocator;
        var filter = try security.WordFilter.init(gpa, .{ .words = &.{}, .replacement = "***" });
        defer filter.deinit();
        try std_ct.testing.expect(filter.isEmpty());

        // 没有匹配时，过滤器返回借用切片（零分配）。
        const text = "Hello world";
        const result = try filter.filter(gpa, text);
        defer result.deinit(gpa);
        try std_ct.testing.expect(isBorrowed(result));
        try std_ct.testing.expectEqualStrings(text, result.slice());

        // `hasMatch` 应为 false。
        try std_ct.testing.expect(!filter.hasMatch(text));
    }

    // 必须丢弃配置中的空条目。
    //
    // 回归测试：空模式会在每个字符边界匹配，因此 `words = [""]` 会把
    // `"a bad thing"` 变成 `"XaX XbXaXdX XtXhXiXnXgX"`，让 `hasMatch` 永远
    // 为真，破坏零分配快速路径。配置是信任边界。
    test "丢弃配置中的空匹配模式" {
        const gpa = std_ct.testing.allocator;
        var only_empty = try security.WordFilter.init(gpa, .{ .words = &.{""}, .replacement = "X" });
        defer only_empty.deinit();
        try std_ct.testing.expect(only_empty.isEmpty());
        try std_ct.testing.expect(!only_empty.hasMatch("anything"));
        const untouched = try only_empty.filter(gpa, "a bad thing");
        defer untouched.deinit(gpa);
        try std_ct.testing.expect(isBorrowed(untouched));
        try std_ct.testing.expectEqualStrings("a bad thing", untouched.slice());

        // 空条目与真实条目混合时：真实条目仍然生效，空条目不会污染输出。
        var mixed = try security.WordFilter.init(gpa, .{ .words = &.{ "", "bad" }, .replacement = "***" });
        defer mixed.deinit();
        const replaced = try mixed.filter(gpa, "a bad thing");
        defer replaced.deinit(gpa);
        try std_ct.testing.expectEqualStrings("a *** thing", replaced.slice());
        try std_ct.testing.expect(!mixed.hasMatch("clean text"));
        const clean = try mixed.filter(gpa, "clean text");
        defer clean.deinit(gpa);
        try std_ct.testing.expect(isBorrowed(clean));
    }

    // 大小写不敏感替换有效：混合大小写的 "Secret" 必须变成 "***"。
    test "匹配不区分大小写" {
        const gpa = std_ct.testing.allocator;
        var filter = try security.WordFilter.init(gpa, .{ .words = &.{"secret"}, .replacement = "***" });
        defer filter.deinit();
        try std_ct.testing.expect(filter.hasMatch("Secret"));
        const exact = try filter.filter(gpa, "Secret");
        defer exact.deinit(gpa);
        try std_ct.testing.expectEqualStrings("***", exact.slice());
        const inline_result = try filter.filter(gpa, "my secret text");
        defer inline_result.deinit(gpa);
        try std_ct.testing.expectEqualStrings("my *** text", inline_result.slice());
    }

    // 多个且重叠的匹配都能被正确替换（自动机保证正确性）。
    test "正确替换多个匹配项" {
        const gpa = std_ct.testing.allocator;
        var filter = try security.WordFilter.init(gpa, .{ .words = &.{ "bad", "word" }, .replacement = "***" });
        defer filter.deinit();
        const result = try filter.filter(gpa, "This is a bad word and another bad.");
        defer result.deinit(gpa);
        try std_ct.testing.expectEqualStrings("This is a *** *** and another ***.", result.slice());
    }

    // 跨块匹配："secret" 被拆成 "my sec" + "ret here"，单独看哪一块都不
    // 匹配。这正是 `StreamFilter` 存在的唯一理由 —— 逐块调用 `WordFilter`
    // 会漏掉该词。
    test "StreamFilter 匹配跨块单词" {
        try expectDrive(&.{"secret"}, "***", &.{ "my sec", "ret here" }, "my *** here");

        // 对照组：逐块执行一次性过滤会漏掉该词，证明跨块逻辑并非多余。
        const gpa = std_ct.testing.allocator;
        var one_shot = try security.WordFilter.init(gpa, .{ .words = &.{"secret"}, .replacement = "***" });
        defer one_shot.deinit();
        var leaked: std_ct.ArrayList(u8) = .empty;
        defer leaked.deinit(gpa);
        for ([_][]const u8{ "my sec", "ret here" }) |chunk| {
            const result = try one_shot.filter(gpa, chunk);
            defer result.deinit(gpa);
            try leaked.appendSlice(gpa, result.slice());
        }
        try std_ct.testing.expectEqualStrings("my secret here", leaked.items);
    }

    // UTF-8 边界：一个 CJK 字符占 3 字节，因此按字节计算的保留边界可能
    // 落在字符中间，必须回退到字符边界。
    //
    // 每次输入一个字符，强制在每个拆分点做出边界决策。
    test "StreamFilter 正确处理 UTF-8 字符中间拆分" {
        const text = "this is sensitive content";
        var chunks: [text.len][]const u8 = undefined;
        for (text, 0..) |_, i| chunks[i] = text[i .. i + 1];
        try expectDrive(&.{"sensitive"}, "***", &chunks, "this is *** content");

        // 混合拆分：词落在不同块中，两侧都是 ASCII。
        try expectDrive(&.{"sensitive"}, "#", &.{ "absens", "itivecd" }, "ab#cd");
    }

    // 词跨越三个块：基本情况输入 2 字节块，变体在同一拆分点两侧补上 ASCII。
    test "StreamFilter 匹配跨越三个块的单词" {
        try expectDrive(&.{"abcdef"}, "***", &.{ "ab", "cd", "ef" }, "***");
        try expectDrive(&.{"abcdef"}, "***", &.{ "xab", "cd", "efy" }, "x***y");
    }

    // 相邻重复词：`ab` 在 `abababab` 中首尾相接，仅按固定长度计算的保留
    // 边界会把词拆开并导致漏匹配。这是回归测试 —— 以前的实现在这里
    // 既会 panic 也会泄漏。
    test "StreamFilter 正确处理相邻重复单词" {
        try expectDrive(&.{"ab"}, "", &.{"ababababab"}, "");
        try expectDrive(&.{"ab"}, "-", &.{ "aba", "bab", "ab" }, "----");
    }

    // `flush` 后状态重置，因此同一实例可以服务下一条流。
    test "StreamFilter 在 flush 后重置状态" {
        const gpa = std_ct.testing.allocator;
        var filter = try security.WordFilter.init(gpa, .{ .words = &.{"secret"}, .replacement = "***" });
        defer filter.deinit();
        var stream = security.StreamFilter.init(gpa, &filter);
        defer stream.deinit();

        const first_push = try stream.push("secret");
        defer gpa.free(first_push);
        const first_flush = try stream.flush();
        defer gpa.free(first_flush);
        var first: std_ct.ArrayList(u8) = .empty;
        defer first.deinit(gpa);
        try first.appendSlice(gpa, first_push);
        try first.appendSlice(gpa, first_flush);
        try std_ct.testing.expectEqualStrings("***", first.items);

        // `flush` 后不会残留上一条流的字节。
        const second_push = try stream.push("plain");
        defer gpa.free(second_push);
        const second_flush = try stream.flush();
        defer gpa.free(second_flush);
        var second: std_ct.ArrayList(u8) = .empty;
        defer second.deinit(gpa);
        try second.appendSlice(gpa, second_push);
        try second.appendSlice(gpa, second_flush);
        try std_ct.testing.expectEqualStrings("plain", second.items);
    }

    // 替换文本比词更长或更短时不得发生偏移：长度变化不影响保留边界的计算。
    test "StreamFilter 正确处理替换文本长度变化" {
        // 缩短：6 字节 → 0 字节
        try expectDrive(&.{"secret"}, "", &.{"a secret b"}, "a  b");
        // 延长：1 字节 → 4 字节
        try expectDrive(&.{"x"}, "LONG", &.{"axbxc"}, "aLONGbLONGc");
    }

    // 空词表：不缓冲、不分配，原样通过。缓冲只会毫无理由地增加首 token 延迟。
    test "空词表时 StreamFilter 原样透传" {
        try expectDrive(&.{}, "***", &.{ "hello ", "world" }, "hello world");
    }
};
test {
    std.testing.refAllDecls(test_security_tests_filter);
}
