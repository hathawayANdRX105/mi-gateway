//! 流式 token 扫描器 —— 挂在 `gateway_forward::stream` 管道里。
//!
//! usage 语义与 [`usage.extractUsage`] 对齐：同一帧同时接受 `OpenAI` 键名
//! （`prompt_tokens`/`completion_tokens`）与 Claude 键名（`input_tokens`/
//! `output_tokens`），三个缓存位置都识别；字段跨帧合并（后到的非零值获胜）；
//! 合并后 prompt/completion 仍为零表示上游没有给真实 usage，于是走估算回退，而不是
//! 把 `{0,0,0}` 当作计费依据。

const std = @import("std");
const Allocator = std.mem.Allocator;

const usage = @import("usage.zig");

/// 流结束时的最终计数。
pub const TokenCounts = struct {
    prompt: u64 = 0,
    completion: u64 = 0,
    cached: u64 = 0,
    /// 写入缓存的 prompt token（Claude `cache_creation_input_tokens`、
    /// `OpenAI` `prompt_tokens_details.cache_write_tokens`）。
    cache_creation: u64 = 0,
    /// `prompt` 是否已包含 `cached`（`OpenAI` `prompt_tokens`、Gemini
    /// `promptTokenCount`），而不是把缓存 token 报在它之外（Claude `input_tokens`）。
    /// `priceOf` 用它避免对缓存部分重复计费；落库的 `usage_logs.prompt_tokens` 保留
    /// 厂商原生值。
    prompt_includes_cache: bool = false,
    /// 推理/思考 token，在所有形状里都是 **`completion` 的子集**：
    /// OpenAI/Responses 已把它含在 `completion_tokens` 内，Gemini 的
    /// `thoughtsTokenCount` 在解析 `usageMetadata` 时并入 `completion`。
    /// 仅作诊断 —— `priceOf` 计价 `completion`，不碰这个字段。
    reasoning: u64 = 0,

    pub const initial: TokenCounts = .{};

    /// 跨帧按字段合并：零值表示该帧没有提供这个字段，因此保留先前的非零值。
    ///
    /// 理由见 [`StreamScanner.upstreamUsage`]：Claude 的 `input_tokens` 只出现在
    /// 第一帧，整帧替换会把它抹成 0。
    pub fn merge(self: *TokenCounts, frame: TokenCounts) void {
        if (frame.prompt != 0) self.prompt = frame.prompt;
        if (frame.completion != 0) self.completion = frame.completion;
        if (frame.cached != 0) self.cached = frame.cached;
        if (frame.cache_creation != 0) self.cache_creation = frame.cache_creation;
        if (frame.reasoning != 0) self.reasoning = frame.reasoning;

        self.prompt_includes_cache = self.prompt_includes_cache or frame.prompt_includes_cache;
    }

    /// 这些计数是否带有真实 usage：至少一个**主**计数器。
    ///
    /// 只有明细的计数（有 cache/reasoning 而没有 prompt/completion）来自畸形或截断的
    /// 帧。流式与非流式提取共用这条规则，两者都回退到估算，而不是把仅含明细的 usage
    /// 记成真实用量（绝不把 `{0,0,0}` 或只有 cache 的行当作真实用量结算）。
    pub fn hasPrimaryUsage(self: TokenCounts) bool {
        return self.prompt != 0 or self.completion != 0;
    }
};

/// [`StreamScanner.finish`] 的结果。
///
/// `finish_reason` 借自 scanner（到 [`StreamScanner.deinit`] 之前有效）——对应 Rust
/// `finish(self)` 消费 scanner、返回自有 `String` 的生命周期：调用方读完即可丢弃
/// scanner，两者的可观察寿命相同，Zig 侧不为此多分配一次。
pub const ScanOutcome = struct {
    counts: TokenCounts,
    finish_reason: ?[]const u8,
};

pub const StreamScanner = struct {
    gpa: Allocator,
    /// 跨帧按字段合并的 usage（后到的非零值获胜）：Claude 的 `message_start` 只带
    /// `input_tokens` 且只出现一次，而 `message_delta` 的 `output_tokens` 是逐帧增长
    /// 的累计值（末帧最大）。整帧替换会把第一帧的 `input_tokens` 抹成 0，所以缺失
    /// 字段 / 零值保留先前的非零值。
    upstream_usage: ?TokenCounts = null,
    char_count: u64 = 0,
    /// 未完结的行（跨 chunk 携带）。
    line_buf: std.ArrayList(u8) = .empty,
    /// 从流帧捕获的 finish reason（后到的值覆盖先前的，最后一个非缺失值获胜）：
    /// `OpenAI` 末帧 `choices[0].finish_reason` / Claude `message_delta` 帧
    /// `delta.stop_reason`。只从解析成功的 JSON 帧取值，绝不重扫原始字节；中途截断
    /// 的流或上游不给 reason = null（结算列保持 NULL，绝不发明值）。
    finish_reason: ?[]u8 = null,

    /// 新建空扫描器（Rust `StreamScanner::new`）。
    pub fn init(gpa: Allocator) StreamScanner {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *StreamScanner) void {
        self.line_buf.deinit(self.gpa);
        self.line_buf = .empty;
        if (self.finish_reason) |reason| {
            self.gpa.free(reason);
            self.finish_reason = null;
        }
    }

    /// 上游是否在任意流帧里报告了 usage（后到的非零合并获胜）；上游完全没发 usage
    /// 时为 null。
    pub fn upstreamUsage(self: *const StreamScanner) ?TokenCounts {
        return self.upstream_usage;
    }

    /// 吞入一个流 chunk，扫描它闭合的每一整行。
    ///
    /// 没有待续行时（常见情形）chunk 字节原地扫描 —— 不复制 —— 只把尾部不完整的行存进
    /// `line_buf`。有待续行时，chunk 被追加一次、缓冲区扫描一次，然后丢弃已消费的
    /// 前缀以复用既有分配。
    ///
    /// 单次调用代价：换行扫描 O(chunk 字节)，加上本调用闭合的每行一次 `scanLine`
    /// 遍历 —— 跨 chunk 的行那次遍历也覆盖它携带的前缀，但那是该行第一次也是唯一一次
    /// `scanLine`。`line_buf` 里的字节不会重做换行扫描；扫描从 chunk 边界继续。
    /// 整条流上每个字节每趟恰好扫一次（均摊 O(1)/字节），只有跨 chunk 的行才会分配。
    /// 这跑在每个流式响应的每个 chunk 上：先前的克隆并重扫实现在一条被切成长
    /// 段的行上是 O(n²)。
    pub fn push(self: *StreamScanner, chunk: []const u8) Allocator.Error!void {
        if (self.line_buf.items.len == 0) {
            const consumed = try self.scanCompleteLines(chunk, 0);
            try self.line_buf.appendSlice(self.gpa, chunk[consumed..]);
            return;
        }

        // 待续行加上新 chunk 后整体扫描；`from = pending` 跳过已确认不含换行的前缀。
        const pending = self.line_buf.items.len;
        try self.line_buf.appendSlice(self.gpa, chunk);
        const consumed = try self.scanCompleteLines(self.line_buf.items, pending);
        const remaining = self.line_buf.items.len - consumed;

        if (remaining > 0 and consumed > 0) {
            std.mem.copyForwards(u8, self.line_buf.items[0..remaining], self.line_buf.items[consumed..]);
        }
        self.line_buf.shrinkRetainingCapacity(remaining);
    }

    /// 按顺序把 `bytes` 里每个 `\n` 结尾的行喂给 [`scanLine`]，返回最后一个 `\n` 之后
    /// 的偏移 —— 尾部不完整行的起点（`bytes` 恰好在行边界结束时为 `bytes.len`）。
    ///
    /// `from` 跳过已知不含 `\n` 的前缀（更早的 push 已扫过的字节）：该前缀仍是首行的
    /// 开头，所以行起点从 0 算起仍然正确。没有它，一条跨很多 chunk 的长行会在每次
    /// push 时重扫携带前缀 —— 二次方复杂度。
    fn scanCompleteLines(self: *StreamScanner, bytes: []const u8, from: usize) Allocator.Error!usize {
        var start: usize = 0;
        var index = from;
        while (index < bytes.len) : (index += 1) {
            if (bytes[index] == '\n') {
                try self.scanLine(bytes[start..index]);
                start = index + 1;
            }
        }
        return start;
    }

    /// 处理一整行（剥掉尾部 `\r`）：识别 `data:` 后的可选单空格；`[DONE]` 跳过。
    fn scanLine(self: *StreamScanner, line: []const u8) Allocator.Error!void {
        const stripped = stripSuffix(line, "\r") orelse line;
        const after_colon = stripPrefix(stripped, "data:") orelse return;
        const rest = if (std.mem.startsWith(u8, after_colon, " ")) after_colon[1..] else after_colon;
        if (std.mem.startsWith(u8, rest, "[DONE]")) return;
        self.char_count += rest.len;

        if (try usage.tryExtractUsage(self.gpa, rest)) |frame| {
            if (self.upstream_usage) |*merged| {
                merged.merge(frame);
            } else {
                self.upstream_usage = frame;
            }
        }

        if (try usage.frameFinishReason(self.gpa, rest)) |reason| {
            if (self.finish_reason) |previous| self.gpa.free(previous);
            self.finish_reason = reason;
        }
    }

    /// 结束扫描，返回最终 token 计数与从流里捕获的 finish reason。
    ///
    /// `prompt` 是上游 usage 缺失时的回退估算输入。返回值 `(TokenCounts, ?String)`：
    /// finish reason 来自最后一个非缺失值（见 [`finish_reason`] 字段文档）；上游不给
    /// 就是 null。
    ///
    /// 合并后 prompt/completion 仍全零 = 上游只发了空 usage 帧，等价于没发 usage；
    /// 与非流式 `extractUsage` 的全零规则一致，走估算回退。绝不把 `{0,0,0}` 当真实
    /// usage 结算（Claude 流式曾因此把整次请求计成 0）。
    pub fn finish(self: *StreamScanner, prompt: u64) ScanOutcome {
        const fallback = TokenCounts{
            .prompt = prompt,
            .completion = self.char_count / 4,
            .cached = 0,
            .cache_creation = 0,
            .reasoning = 0,
            .prompt_includes_cache = false,
        };

        const counts = if (self.upstream_usage) |upstream| blk: {
            if (upstream.hasPrimaryUsage()) break :blk upstream;
            break :blk fallback;
        } else fallback;

        return .{ .counts = counts, .finish_reason = self.finish_reason };
    }
};

/// `str::strip_prefix` 的对应物（Zig 0.17 std 已无 `std.mem.stripPrefix`）。
fn stripPrefix(text: []const u8, prefix: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, text, prefix)) return null;
    return text[prefix.len..];
}

/// `str::strip_suffix` 的对应物（Zig 0.17 std 已无 `std.mem.stripSuffix`）。
fn stripSuffix(text: []const u8, suffix: []const u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, text, suffix)) return null;
    return text[0 .. text.len - suffix.len];
}

const __colocated_test_namespace = @This();

// ---- 来自 metering/tests/stream_scanner.zig 的就地测试 ----
const test_metering_tests_stream_scanner = struct {
    // 流式扫描器测试（`tests/stream_scanner.rs` 的逐项平移）。

    const std_ct = @import("std");

    const metering = @import("root.zig");

    test "流扫描器提取 OpenAI `usage`" {
        const gpa = std_ct.testing.allocator;
        var scanner = StreamScanner.init(gpa);
        defer scanner.deinit();
        try scanner.push(
            "data: {\"content\":\"hello\",\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":5}}\n\n",
        );
        const result = scanner.finish(10);
        try std_ct.testing.expectEqual(@as(u64, 10), result.counts.prompt);
        try std_ct.testing.expectEqual(@as(u64, 5), result.counts.completion);
        try std_ct.testing.expectEqual(
            @as(?[]const u8, null),
            result.finish_reason,
        );
    }

    test "流扫描器回退到估算" {
        const gpa = std_ct.testing.allocator;
        var scanner = StreamScanner.init(gpa);
        defer scanner.deinit();
        try scanner.push("data: {\"content\":\"hello world\"}\n\n");
        const result = scanner.finish(5);
        try std_ct.testing.expectEqual(@as(u64, 5), result.counts.prompt);
        try std_ct.testing.expect(result.counts.completion > 0);
    }

    test "流扫描器忽略 `[DONE]` 行" {
        const gpa = std_ct.testing.allocator;
        var scanner = StreamScanner.init(gpa);
        defer scanner.deinit();
        try scanner.push("data: [DONE]\n\n");
        const result = scanner.finish(0);
        try std_ct.testing.expectEqual(@as(u64, 0), result.counts.completion);
    }

    // 流式 finish-reason 捕获（拟合 `truncation_rate` 的原材料）：
    // - `OpenAI` 末帧 `choices[0].finish_reason`（中间帧的 null 不影响“最后一个非缺失值
    //   获胜”规则 —— 后续帧覆盖先前帧）；
    // - Claude `message_delta` 帧 `delta.stop_reason`；
    // - 没有 finish 字段的流保持 null（不发明值）。
    test "流扫描器捕获 OpenAI `finish_reason`" {
        const gpa = std_ct.testing.allocator;
        var scanner = StreamScanner.init(gpa);
        defer scanner.deinit();
        try scanner.push(
            "data: {\"choices\":[{\"delta\":{\"content\":\"hi\"},\"finish_reason\":null}]}\n\n",
        );
        try scanner.push(
            "data: {\"choices\":[{\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":3,\"completion_tokens\":1}}\n\n",
        );
        const result = scanner.finish(0);
        try std_ct.testing.expectEqualStrings("stop", result.finish_reason.?);
    }

    test "流扫描器捕获 Claude `delta.stop_reason`" {
        const gpa = std_ct.testing.allocator;
        var scanner = StreamScanner.init(gpa);
        defer scanner.deinit();
        try scanner.push(
            "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"max_tokens\"}}\n\n",
        );
        const result = scanner.finish(0);
        try std_ct.testing.expectEqualStrings("max_tokens", result.finish_reason.?);
    }

    // `OpenAI` 流式：中间帧没有 usage，末帧给出真实 usage ⇒ 按末帧结算，而不是 prompt 估算。
    test "OpenAI 末帧 `usage` 决定流计数" {
        const gpa = std_ct.testing.allocator;
        var scanner = StreamScanner.init(gpa);
        defer scanner.deinit();
        try scanner.push("data: {\"choices\":[{\"delta\":{\"content\":\"ok\"}}]}\n\n");
        try scanner.push("data: {\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":50}}\n\n");
        const result = scanner.finish(7);
        try std_ct.testing.expectEqual(@as(u64, 100), result.counts.prompt);
        try std_ct.testing.expectEqual(@as(u64, 50), result.counts.completion);
        try std_ct.testing.expectEqual(@as(u64, 0), result.counts.cached);
    }

    // `DeepSeek` 形状：缓存字段住在 `prompt_tokens_details.cached_tokens`。
    test "流扫描器提取 DeepSeek 嵌套 `cached_tokens`" {
        const gpa = std_ct.testing.allocator;
        var scanner = StreamScanner.init(gpa);
        defer scanner.deinit();
        try scanner.push(
            "data: {\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":50,\"prompt_tokens_details\":{\"cached_tokens\":80}}}\n\n",
        );
        const result = scanner.finish(7);
        try std_ct.testing.expectEqual(@as(u64, 100), result.counts.prompt);
        try std_ct.testing.expectEqual(@as(u64, 50), result.counts.completion);
        try std_ct.testing.expectEqual(@as(u64, 80), result.counts.cached);
    }

    // Claude 核心回归：`message_start` 只给 `input_tokens`（嵌在 message.usage 里），
    // 而 `message_delta` 的 `output_tokens` 是累计值。
    test "Claude 合并 `message_start` 与 `message_delta` 计数" {
        const gpa = std_ct.testing.allocator;
        var scanner = StreamScanner.init(gpa);
        defer scanner.deinit();
        try scanner.push(
            "data: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":25,\"output_tokens\":1}}}\n\n",
        );
        try scanner.push(
            "data: {\"type\":\"message_delta\",\"usage\":{\"output_tokens\":50}}\n\n",
        );
        const result = scanner.finish(7);
        // input_tokens 只出现一次：末帧不带它，第一帧的 25 不得被抹成 0；output_tokens
        // 逐帧累计：末帧的 50 覆盖第一帧的 1。
        try std_ct.testing.expectEqual(@as(u64, 25), result.counts.prompt);
        try std_ct.testing.expectEqual(@as(u64, 50), result.counts.completion);
    }

    // Claude 多个 `message_delta` 帧让 `output_tokens` 增长（1 → 30 → 50）：取最后
    // 一个非零值 50，既不相加到 81，也不保留第一帧的 1。
    test "Claude 多个 `message_delta` 的 `output_tokens` 取最后非零累计值" {
        const gpa = std_ct.testing.allocator;
        var scanner = StreamScanner.init(gpa);
        defer scanner.deinit();
        for ([_]u64{ 1, 30, 50 }) |n| {
            const frame = try std_ct.fmt.allocPrint(
                gpa,
                "data: {{\"type\":\"message_delta\",\"usage\":{{\"output_tokens\":{d}}}}}\n\n",
                .{n},
            );
            defer gpa.free(frame);
            try scanner.push(frame);
        }
        const result = scanner.finish(7);
        try std_ct.testing.expectEqual(@as(u64, 50), result.counts.completion);
    }

    // 缓存键覆盖：顶层 `cached_tokens`（OpenAI 兼容）。
    test "流扫描器读取顶层 `cached_tokens`" {
        const gpa = std_ct.testing.allocator;
        var scanner = StreamScanner.init(gpa);
        defer scanner.deinit();
        try scanner.push(
            "data: {\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":50,\"cached_tokens\":80}}\n\n",
        );
        const result = scanner.finish(7);
        try std_ct.testing.expectEqual(@as(u64, 80), result.counts.cached);
    }

    // 缓存键覆盖：Claude `cache_read_input_tokens`。
    test "流扫描器读取 Claude `cache_read_input_tokens`" {
        const gpa = std_ct.testing.allocator;
        var scanner = StreamScanner.init(gpa);
        defer scanner.deinit();
        try scanner.push(
            "data: {\"usage\":{\"input_tokens\":100,\"output_tokens\":50,\"cache_read_input_tokens\":80}}\n\n",
        );
        const result = scanner.finish(7);
        try std_ct.testing.expectEqual(@as(u64, 100), result.counts.prompt);
        try std_ct.testing.expectEqual(@as(u64, 50), result.counts.completion);
        try std_ct.testing.expectEqual(@as(u64, 80), result.counts.cached);
    }

    // 全零 usage 帧不是真实 usage：合并后 prompt/completion 仍为 0，所以必须走估算
    // 回退，而不是把 {0,0,0} 传给结算。
    test "全零 `usage` 回退到估算" {
        const gpa = std_ct.testing.allocator;
        var scanner = StreamScanner.init(gpa);
        defer scanner.deinit();
        try scanner.push("data: {\"usage\":{\"prompt_tokens\":0,\"completion_tokens\":0}}\n\n");
        const result = scanner.finish(7);
        // 回退：prompt 用入参 7；completion = 51 负载字节 / 4 = 12。
        try std_ct.testing.expectEqual(@as(u64, 7), result.counts.prompt);
        try std_ct.testing.expectEqual(@as(u64, 12), result.counts.completion);
        try std_ct.testing.expectEqual(@as(u64, 0), result.counts.cached);
    }

    // 上游完全不给 usage 的流：估算回退，prompt 取入参，completion 按负载字节 / 4。
    // 23 字节负载 ⇒ 5。
    test "无 `usage` 的流执行估算" {
        const gpa = std_ct.testing.allocator;
        var scanner = StreamScanner.init(gpa);
        defer scanner.deinit();
        try scanner.push("data: {\"delta\":\"hello world\"}\n\n");
        const result = scanner.finish(12);
        try std_ct.testing.expectEqual(@as(u64, 12), result.counts.prompt);
        try std_ct.testing.expectEqual(@as(u64, 5), result.counts.completion);
        try std_ct.testing.expectEqual(@as(u64, 0), result.counts.cached);
    }

    // 非 JSON 帧不产生 usage 计数，但它的负载仍计入估算回退（8 字节 ⇒ 2）。
    test "非 JSON 帧不贡献 `usage` 但参与回退估算" {
        const gpa = std_ct.testing.allocator;
        var scanner = StreamScanner.init(gpa);
        defer scanner.deinit();
        try scanner.push("data: not json\n\n");
        const result = scanner.finish(3);
        try std_ct.testing.expectEqual(@as(u64, 3), result.counts.prompt);
        try std_ct.testing.expectEqual(@as(u64, 2), result.counts.completion);
        try std_ct.testing.expectEqual(@as(u64, 0), result.counts.cached);
    }

    // 只有 cached、prompt/completion 全零的流：`finish` 的全零检查必须触发 ——
    // `{0,0,cached}` 里 cached 是唯一活字段的形状不得当作真实 usage 透传。
    test "仅有缓存计数的流回退到估算" {
        const gpa = std_ct.testing.allocator;
        var scanner = StreamScanner.init(gpa);
        defer scanner.deinit();
        try scanner.push("data: {\"usage\":{\"cached_tokens\":80}}\n\n");
        const result = scanner.finish(7);
        // 回退：prompt 用入参 7；completion = 29 负载字节 / 4 = 7；孤立的 cached 80
        // 不进入计费。
        try std_ct.testing.expectEqual(@as(u64, 7), result.counts.prompt);
        try std_ct.testing.expectEqual(@as(u64, 7), result.counts.completion);
        try std_ct.testing.expectEqual(@as(u64, 0), result.counts.cached);
    }

    test "流扫描器提取 `cache_write_tokens` 和 `reasoning_tokens`" {
        const gpa = std_ct.testing.allocator;
        var scanner = StreamScanner.init(gpa);
        defer scanner.deinit();
        try scanner.push(
            "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":40," ++
                "\"prompt_tokens_details\":{\"cached_tokens\":30,\"cache_write_tokens\":20}," ++
                "\"completion_tokens_details\":{\"reasoning_tokens\":12}}}\n\n",
        );
        const result = scanner.finish(0);
        try std_ct.testing.expectEqual(@as(u64, 100), result.counts.prompt);
        // OpenAI 已把 reasoning 含在 completion_tokens 里：不重复相加。
        try std_ct.testing.expectEqual(@as(u64, 40), result.counts.completion);
        try std_ct.testing.expectEqual(@as(u64, 30), result.counts.cached);
        try std_ct.testing.expectEqual(@as(u64, 20), result.counts.cache_creation);
        try std_ct.testing.expectEqual(@as(u64, 12), result.counts.reasoning);
    }

    test "流扫描器提取 Claude `cache_creation_input_tokens`" {
        const gpa = std_ct.testing.allocator;
        var scanner = StreamScanner.init(gpa);
        defer scanner.deinit();
        try scanner.push(
            "data: {\"type\":\"message_start\",\"message\":{\"usage\":" ++
                "{\"input_tokens\":10,\"cache_creation_input_tokens\":6,\"cache_read_input_tokens\":4}}}\n\n",
        );
        const result = scanner.finish(0);
        try std_ct.testing.expectEqual(@as(u64, 10), result.counts.prompt);
        try std_ct.testing.expectEqual(@as(u64, 6), result.counts.cache_creation);
        try std_ct.testing.expectEqual(@as(u64, 4), result.counts.cached);
    }

    test "Gemini `thoughtsTokenCount` 计入输出和推理" {
        const gpa = std_ct.testing.allocator;
        var scanner = StreamScanner.init(gpa);
        defer scanner.deinit();
        try scanner.push(
            "data: {\"candidates\":[],\"usageMetadata\":{\"promptTokenCount\":10," ++
                "\"candidatesTokenCount\":20,\"cachedContentTokenCount\":3,\"thoughtsTokenCount\":7}}\n\n",
        );
        const result = scanner.finish(0);
        try std_ct.testing.expectEqual(@as(u64, 10), result.counts.prompt);
        // 思考按输出计费：completion = candidates 20 + thoughts 7。
        try std_ct.testing.expectEqual(@as(u64, 27), result.counts.completion);
        try std_ct.testing.expectEqual(@as(u64, 3), result.counts.cached);
        try std_ct.testing.expectEqual(@as(u64, 7), result.counts.reasoning);
    }

    test "流扫描器跨帧合并用量" {
        const gpa = std_ct.testing.allocator;
        var scanner = StreamScanner.init(gpa);
        defer scanner.deinit();
        try scanner.push(
            "data: {\"type\":\"message_start\",\"message\":{\"usage\":" ++
                "{\"input_tokens\":10,\"cache_creation_input_tokens\":6}}}\n\n",
        );
        try scanner.push(
            "data: {\"type\":\"message_delta\",\"usage\":{\"output_tokens\":9}}\n\n",
        );
        const result = scanner.finish(0);
        try std_ct.testing.expectEqual(@as(u64, 10), result.counts.prompt);
        try std_ct.testing.expectEqual(@as(u64, 6), result.counts.cache_creation);
        try std_ct.testing.expectEqual(@as(u64, 9), result.counts.completion);
    }

    // cache 形状标志驱动计费：OpenAI/Gemini 把缓存 token 含在 prompt 计数器里，Claude
    // 报在它之外。
    test "流扫描器记录 `prompt` 是否包含缓存" {
        const cases = [_]struct { frame: []const u8, expected: bool }{
            .{ .frame = "data: {\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":1}}\n\n", .expected = true },
            .{ .frame = "data: {\"usage\":{\"input_tokens\":10,\"output_tokens\":1,\"cache_read_input_tokens\":2}}\n\n", .expected = false },
            .{ .frame = "data: {\"usageMetadata\":{\"promptTokenCount\":10,\"candidatesTokenCount\":1}}\n\n", .expected = true },
        };
        const gpa = std_ct.testing.allocator;
        for (cases) |case| {
            var scanner = StreamScanner.init(gpa);
            defer scanner.deinit();
            try scanner.push(case.frame);
            const result = scanner.finish(0);
            try std_ct.testing.expectEqual(case.expected, result.counts.prompt_includes_cache);
        }
    }

    // 目的：证明 `push` 逐字节一致地跨 chunk 携带不完整的行。
    // 场景：一个带 usage 的合法 SSE 负载（`OpenAI` 形状，`\r\n\r\n` 结尾）被拆成六次
    // push，切点刻意刁钻 —— `data: ` 前缀中间、JSON 体中间、以及 `\r\n` 行终结符内部 ——
    // 因此大多数调用必须把待续行带到下一次。
    // 验收：`finish()` 返回与单次 push 相同字节完全一致的 `TokenCounts` 字段与 finish
    // reason，且负载里的字面 usage 确实被解析（防止两个扫描器在空结果上“一致”）。
    test "流扫描器分块推送结果与单次推送一致" {
        const gpa = std_ct.testing.allocator;
        const chunks = [_][]const u8{
            "dat", // `data: ` 前缀中间
            "a: {\"choices\":[{\"finish_", // JSON 中间
            "reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":11,\"compl", // 仍在 JSON 中间
            "etion_tokens\":7}}\r", // 在行的 \n 之前结束
            "\n", // 在 `\r\n` 终结符内部切开
            "\n", // 闭合空的第二行
        };

        // 参照组：同一批字节一次 push。
        var whole = StreamScanner.init(gpa);
        defer whole.deinit();
        var joined: std_ct.ArrayList(u8) = .empty;
        defer joined.deinit(gpa);
        for (chunks) |chunk| try joined.appendSlice(gpa, chunk);
        try whole.push(joined.items);
        const want = whole.finish(0);

        var split = StreamScanner.init(gpa);
        defer split.deinit();
        for (chunks) |chunk| try split.push(chunk);
        const got = split.finish(0);

        try std_ct.testing.expectEqual(want.counts.prompt, got.counts.prompt);
        try std_ct.testing.expectEqual(want.counts.completion, got.counts.completion);
        try std_ct.testing.expectEqual(want.counts.cached, got.counts.cached);
        try std_ct.testing.expectEqual(want.counts.cache_creation, got.counts.cache_creation);
        try std_ct.testing.expectEqual(want.counts.reasoning, got.counts.reasoning);
        try std_ct.testing.expectEqual(want.counts.prompt_includes_cache, got.counts.prompt_includes_cache);
        if (want.finish_reason) |reason| {
            try std_ct.testing.expectEqualStrings(reason, got.finish_reason.?);
        } else {
            try std_ct.testing.expectEqual(@as(?[]const u8, null), got.finish_reason);
        }

        // 字面期望：拆分喂入必须真的解析了负载，而不只是与参照组在一个退化的全零结果
        // 上一致。
        try std_ct.testing.expectEqual(@as(u64, 11), got.counts.prompt);
        try std_ct.testing.expectEqual(@as(u64, 7), got.counts.completion);
        try std_ct.testing.expectEqualStrings("stop", got.finish_reason.?);
    }
};
test {
    std.testing.refAllDecls(test_metering_tests_stream_scanner);
}
