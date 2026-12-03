//! SSE 帧扫描器 —— 字节保真转发 + 事件识别。
//!
//! 保证（对齐 new-api `scan_sse.go`）：
//! - 转发字节与上游逐字节相同（含厂商私有帧），不重排、不丢空白；
//! - 不伪造 `[DONE]`：上游截断就保持截断，并报告为 `truncated`；
//! - 写侧有界：缓冲字节（未完成行缓冲 + 累积的 `data:` 载荷）达到配置水位时冲刷，
//!   下游背压永远不会让保留量无限增长。透传字节不受影响，始终逐字节返回；冲刷只
//!   收尾保留状态（不完整行被提前收尾，因此跨冲刷点的事件可能提前触发或漏掉 ——
//!   需要历史精确语义的调用方应把输入控制在水位以下）。
//!
//! 默认水位为无界（`maxInt(usize)`），既有消费方行为不变；需要上界的调用方用
//! `SseScanner.init(allocator, waterline)` 构造。
//!
//! 与 `gateway_metering` 流扫描器的分工：本类型只处理**帧**（event/data/id 边界、
//! 保活、终止）；token 计数是计量的职责。

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// 扫描器识别的事件。
pub const SseEvent = enum {
    first_token,
    usage,
    ping,
};

/// 上游结束方式。
pub const SseEnd = enum {
    clean,
    truncated,
    errored,
};

/// 帧名是否代表一次正常终止。`[DONE]` 之外的三种主流形状：
/// Claude 的 `event: message_stop`、Responses 的 `event: response.completed`。
fn terminalEventName(name: []const u8) bool {
    return std.mem.eql(u8, name, "message_stop") or
        std.mem.eql(u8, name, "response.completed") or
        std.mem.eql(u8, name, "response.done");
}

/// 数据载荷是否携带正常终止标记：
/// - Claude 可能只发 data 行（`"type":"message_stop"`）；
/// - Responses 可能只发 data 行（`"type":"response.completed"`）；
/// - Gemini 用非空 `finishReason` 收尾（每个 chunk 都带这个键，只有终止帧非 null）。
fn terminalPayload(payload: []const u8) bool {
    if (std.mem.indexOf(u8, payload, "\"message_stop\"") != null) return true;
    if (std.mem.indexOf(u8, payload, "\"response.completed\"") != null) return true;
    if (std.mem.indexOf(u8, payload, "\"response.done\"") != null) return true;
    return hasNonNullField(payload, "\"finishReason\"");
}

/// `payload` 里的 `quoted_key` 后面跟的是非 null 值。
fn hasNonNullField(payload: []const u8, quoted_key: []const u8) bool {
    var offset: usize = 0;
    while (std.mem.indexOfPos(u8, payload, offset, quoted_key)) |at| {
        var index = at + quoted_key.len;
        offset = index;
        while (index < payload.len and (payload[index] == ' ' or payload[index] == '\t')) index += 1;
        if (index >= payload.len or payload[index] != ':') continue;
        index += 1;
        while (index < payload.len and (payload[index] == ' ' or payload[index] == '\t')) index += 1;
        if (index >= payload.len) return false;
        if (payload[index] != 'n') return true; // 值不是 `null`
    }
    return false;
}

/// `data: xxx` / `event: xxx` 冒号之后的值（行首空白与一个可选空格剥掉）。
fn lineValue(rest: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, rest, ": ")) return std.mem.trimStart(u8, rest[2..], " \t\r\n");
    if (std.mem.startsWith(u8, rest, ":")) return std.mem.trimStart(u8, rest[1..], " \t\r\n");
    return null;
}

/// 一次 `push` 的结果：透传字节（借用输入块）与识别出的事件。
pub const PushOutcome = struct {
    passthrough: []const u8,
    events: []const SseEvent,
};

/// SSE 扫描器：一次喂一个块，返回透传字节与识别到的事件。
pub const SseScanner = struct {
    allocator: Allocator,
    /// 残余行缓冲（跨块的不完整行）。
    line_buf: std.ArrayListUnmanaged(u8) = .empty,
    /// `first_token` 是否已报告（幂等，只报一次）。
    saw_first_token: bool = false,
    /// `[DONE]` 是否已见。
    saw_done_flag: bool = false,
    /// 上游是否发过正常终止信号（`[DONE]` 之外）：Claude 的
    /// `event: message_stop`、Responses 的 `response.completed`、Gemini 的非空
    /// `finishReason`。这些协议用各自的终止事件收尾，不发 `[DONE]`。
    saw_terminal_event: bool = false,
    /// 流是否已截断：`[DONE]` 之后的帧被丢弃，永不入队。
    done_cutoff: bool = false,
    /// 当前帧累积的 `data:` 载荷（多行按 SSE 规范用换行连接）。
    frame_data: std.ArrayListUnmanaged([]const u8) = .empty,
    /// 完整帧载荷队列（由空行分隔符终结）。
    ready_frames: std.ArrayListUnmanaged([]const u8) = .empty,
    /// `line_buf` + `frame_data` 的字节高水位。保留字节达到它时，`push` 把缓冲帧
    /// 冲入 `ready_frames`，上游保留量永不无限增长。`maxInt(usize)` 关闭冲刷。
    ///
    /// 范围说明：水位约束的是保留字节，冲刷可能把不完整 `data:` 行中途收尾 ——
    /// 跨水位的载荷在冲刷点作为一帧发出，其后续作为另一帧到达。只有消费者能接受
    /// 分帧语义时才启用。
    waterline: usize,
    /// 是否保留完整帧载荷供协议转换；纯透传路径关闭以限制流内存。
    retain_frames: bool = true,

    /// 创建扫描器：保留字节（`line_buf` + `frame_data`）达到 `waterline` 时冲刷。
    /// 传 `maxInt(usize)` 关闭冲刷。
    pub fn init(allocator: Allocator, waterline: usize) SseScanner {
        return .{ .allocator = allocator, .waterline = waterline };
    }

    pub fn deinit(self: *SseScanner) void {
        self.line_buf.deinit(self.allocator);

        // `frame_data` / `ready_frames` 的元素都是本扫描器分配的自有载荷，必须逐个
        // 释放；只 deinit 列表会泄漏每个帧的内容。
        for (self.frame_data.items) |payload| self.allocator.free(payload);
        self.frame_data.deinit(self.allocator);

        for (self.ready_frames.items) |payload| self.allocator.free(payload);
        self.ready_frames.deinit(self.allocator);
    }

    /// 无界默认（历史行为）。
    pub fn initUnbounded(allocator: Allocator) SseScanner {
        return init(allocator, std.math.maxInt(usize));
    }
    /// 纯透传扫描器：不保留帧载荷，只产出事件与字节。
    pub fn initPassthrough(allocator: Allocator) SseScanner {
        return .{ .allocator = allocator, .waterline = std.math.maxInt(usize), .retain_frames = false };
    }

    /// 喂入一个上游字节块。
    ///
    /// `passthrough` 借用 `chunk`；`events` 由本扫描器分配、归调用方所有，调用方
    /// 必须用同一 allocator 释放。
    pub fn push(self: *SseScanner, chunk: []const u8) Allocator.Error!PushOutcome {
        var events = std.ArrayListUnmanaged(SseEvent).empty;
        errdefer events.deinit(self.allocator);

        var full = std.ArrayListUnmanaged(u8).empty;
        defer full.deinit(self.allocator);
        try full.appendSlice(self.allocator, self.line_buf.items);
        try full.appendSlice(self.allocator, chunk);
        self.line_buf.clearRetainingCapacity();

        // 先确定残余行（最后一个 `\n` 之后），与 Rust `take_lines` 的时序一致：
        // 处理行时 line_buf 已经持有尾部。
        var tail_start: usize = 0;
        var index: usize = 0;
        while (index < full.items.len) : (index += 1) {
            if (full.items[index] == '\n') tail_start = index + 1;
        }
        try self.line_buf.appendSlice(self.allocator, full.items[tail_start..]);

        var start: usize = 0;
        index = 0;
        while (index < full.items.len) : (index += 1) {
            if (full.items[index] != '\n') continue;
            try self.handleLine(full.items[start..index], &events);
            start = index + 1;
            if (self.bufferedBytes() >= self.waterline) try self.flushWaterline(&events);
        }

        // 没有换行的块把一切留在 `line_buf`：同样冲刷。
        if (self.bufferedBytes() >= self.waterline) try self.flushWaterline(&events);

        return .{ .passthrough = chunk, .events = try events.toOwnedSlice(self.allocator) };
    }

    /// 扫描器当前保留的字节：未完成行缓冲 + 累积的 `data:` 载荷。
    /// `ready_frames` 不计入 —— 它是 `takeDataFrames` 排空的冲刷目的地。
    fn bufferedBytes(self: *const SseScanner) usize {
        var total = self.line_buf.items.len;
        for (self.frame_data.items) |payload| total += payload.len;
        return total;
    }

    /// 达到高水位时冲刷保留状态。
    ///
    /// 尾部不完整行被收尾为完整行，任何累积的 `data:` 载荷被封入 `ready_frames`，
    /// 保留量回到水位以下。冲刷绝不凭空造 `[DONE]`，也不改动透传字节；由于不完整行
    /// 被提前收尾，跨冲刷点的事件可能提前触发或漏掉。
    fn flushWaterline(self: *SseScanner, events: *std.ArrayListUnmanaged(SseEvent)) Allocator.Error!void {
        if (self.line_buf.items.len != 0) {
            const line = try self.allocator.dupe(u8, self.line_buf.items);
            defer self.allocator.free(line);
            self.line_buf.clearRetainingCapacity();
            try self.handleLine(line, events);
        }
        if (self.frame_data.items.len != 0) {
            if (try self.sealFrame()) |frame| try self.ready_frames.append(self.allocator, frame);
        }
    }

    /// 把累积的 `data:` 行封成一帧：多行按 SSE 规范用 `\n` 连接，连接后释放各行
    /// 的副本（否则每次封帧都会泄漏掉已合并的行）。返回的载荷归调用方（本扫描器
    /// 的 `ready_frames` 或 `takeDataFrames` 的调用方）所有。
    fn sealFrame(self: *SseScanner) Allocator.Error!?[]const u8 {
        if (self.frame_data.items.len == 0) return null;

        const joined = try self.joinFrameData();

        for (self.frame_data.items) |payload| self.allocator.free(payload);
        self.frame_data.clearRetainingCapacity();

        return joined;
    }

    fn joinFrameData(self: *SseScanner) Allocator.Error![]const u8 {
        return std.mem.join(self.allocator, "\n", self.frame_data.items);
    }

    /// 处理一整行：累积 `data:` 载荷并发出事件。
    fn handleLine(self: *SseScanner, raw_line: []const u8, events: *std.ArrayListUnmanaged(SseEvent)) Allocator.Error!void {
        // 尾部 `\r`（CRLF 上游）不属于载荷。
        const line = if (std.mem.endsWith(u8, raw_line, "\r")) raw_line[0 .. raw_line.len - 1] else raw_line;

        if (line.len == 0) {
            // 空行是帧分隔符：把累积的 data 载荷封成完整帧。
            if (try self.sealFrame()) |frame| try self.ready_frames.append(self.allocator, frame);
            return;
        }

        if (line[0] == ':') {
            try events.append(self.allocator, .ping);
            return;
        }

        // `event: message_stop` / `event: response.completed` 是正常终止：这类协议
        // 不发 `[DONE]`，只靠这个帧收尾。
        if (std.mem.startsWith(u8, line, "event")) {
            if (lineValue(line["event".len..])) |name| {
                if (terminalEventName(name)) self.saw_terminal_event = true;
            }
            return;
        }

        const after_data = if (std.mem.startsWith(u8, line, "data")) line[4..] else return;
        const payload = lineValue(after_data) orelse return;

        if (std.mem.startsWith(u8, payload, "[DONE]")) {
            self.saw_done_flag = true;
            // `[DONE]` 终止流：同一块中它之后的数据帧（SSE 规范禁止，但真实上游会做）
            // 不得进入 ready_frames，否则会被取出并编码，在终止帧之后给客户端送内容。
            self.done_cutoff = true;
            return;
        }

        // 已终止的流不再接受任何数据帧。
        if (self.done_cutoff) return;

        // 终止标记可能只出现在 data 载荷里（Responses 的 `"type":"response.completed"`、
        // Gemini 的非空 `finishReason`）。
        if (terminalPayload(payload)) self.saw_terminal_event = true;

        if (!self.saw_first_token) {
            self.saw_first_token = true;
            try events.append(self.allocator, .first_token);
        }

        if (std.mem.indexOf(u8, payload, "\"usage\"") != null) {
            try events.append(self.allocator, .usage);
        }

        if (!self.retain_frames) return;

        // 字节保真转发之外，额外保留一份载荷供协议转换使用。
        const owned = try self.allocator.dupe(u8, payload);
        errdefer self.allocator.free(owned);
        try self.frame_data.append(self.allocator, owned);
    }

    /// 取走目前可用的完整帧载荷（`data:` 行内容，多行用 `\n` 连接）。
    ///
    /// 用于跨格式转换：调用方拿到**完整帧**，无需自己处理跨块半行 —— 旧实现
    /// （`ClaudeCodec::adapt_response`）靠 “块里有没有 `data:` 行” 猜边界，会静默丢掉
    /// JSON 解析失败的半行。
    ///
    /// **所有权转移**：返回的切片和其中每个载荷都由调用方拥有（都用本扫描器的
    /// allocator 分配），扫描器不再持有它们。调用方必须对每个元素调用
    /// `allocator.free`，最后 `allocator.free` 整个切片。
    ///
    /// 取走即清空；尚未遇到空行分隔符的尾部数据留在内部，等下一块补齐。
    pub fn takeDataFrames(self: *SseScanner) Allocator.Error![]const []const u8 {
        const out = try self.allocator.dupe([]const u8, self.ready_frames.items);

        self.ready_frames.clearRetainingCapacity();
        return out;
    }

    /// 取走未终结的尾帧（流已结束，永远不会再补齐）。
    ///
    /// 上游若在最后一帧后没有空行就断开（SSE 规范不要求尾部空行），该帧留在
    /// `frame_data`；不冲刷就会丢掉最后一帧 —— 对流式转换而言，那可能是整个响应的
    /// 收尾帧（`message_delta` / `finish_reason`）。
    ///
    /// **所有权转移**：与 [`takeDataFrames`] 相同，返回的切片与载荷归调用方所有。
    pub fn flushPendingFrame(self: *SseScanner) Allocator.Error![]const []const u8 {
        const pending = try self.sealFrame() orelse return &.{};
        const out = try self.allocator.alloc([]const u8, 1);
        out[0] = pending;
        return out;
    }

    /// 上游是否显式发过 `[DONE]`。
    ///
    /// 用于跨格式转换：目标格式编码器据此决定 `finish()` 是否还需要追加终止帧
    /// （已经发过就不能再发，否则客户端会看到两次流终止）。
    pub fn sawDone(self: *const SseScanner) bool {
        return self.saw_done_flag;
    }

    /// 上游结束：报告终止方式。
    ///
    /// `[DONE]` 是 `[OI]` 的终止符；Claude / Responses / Gemini 用各自的终止事件
    /// 收尾（`message_stop`、`response.completed`、非空 `finishReason`），同样算
    /// 干净结束 —— 不能因为“没见到 `[DONE]`”就把所有正常结束都判成截断。
    pub fn finish(self: *const SseScanner) SseEnd {
        return if (self.saw_done_flag or self.saw_terminal_event) .clean else .truncated;
    }
};

// ==== 帧构造：四个编解码器共用的 SSE 输出形状 ====

/// 只有 `data:` 的 SSE 帧（`OpenAI` / Gemini 形状）。
pub fn dataFrame(allocator: Allocator, payload: Value) Allocator.Error![]u8 {
    const json = try std.json.Stringify.valueAlloc(allocator, payload, .{});
    defer allocator.free(json);
    return std.fmt.allocPrint(allocator, "data: {s}\n\n", .{json});
}

/// 带 `event:` 与 `data:` 的 SSE 帧（Claude / Responses 形状）。
pub fn eventFrame(allocator: Allocator, kind: []const u8, payload: Value) Allocator.Error![]u8 {
    const json = try std.json.Stringify.valueAlloc(allocator, payload, .{});
    defer allocator.free(json);
    return std.fmt.allocPrint(allocator, "event: {s}\ndata: {s}\n\n", .{ safeEventName(kind), json });
}

fn safeEventName(kind: []const u8) []const u8 {
    if (kind.len == 0) return "message";
    for (kind) |byte| {
        const valid = std.ascii.isAlphanumeric(byte) or byte == '.' or byte == '_' or byte == '-';
        if (!valid) return "message";
    }
    return kind;
}

const __colocated_test_namespace = @This();

// ---- 合并自 protocol-bridge/tests/sse_scanner.zig ----
const test_protocol_bridge_tests_sse_scanner = struct {
    // SSE 扫描器行为测试：逐字节透传、事件边界、水位冲刷。

    const std_ct = @import("std");

    const testing = std_ct.testing;

    const sse = __colocated_test_namespace;

    fn scanner(allocator: std_ct.mem.Allocator) SseScanner {
        return SseScanner.initUnbounded(allocator);
    }

    test "首个 data 行触发 first_token" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var s = scanner(arena.allocator());

        const chunk = "data: {\"role\":\"assistant\"}\n\n";
        const result = try s.push(chunk);
        try testing.expectEqualStrings(chunk, result.passthrough);
        try testing.expectEqual(@as(usize, 1), result.events.len);
        try testing.expectEqual(SseEvent.first_token, result.events[0]);
    }

    test "第二个 data 行不重复触发 first_token" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var s = scanner(arena.allocator());

        _ = try s.push("data: {\"role\":\"assistant\"}\n\n");
        const result = try s.push("data: {\"content\":\"hello\"}\n\n");
        try testing.expectEqual(@as(usize, 0), result.events.len);
    }

    test "[DONE] 触发正常结束" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var s = scanner(arena.allocator());

        _ = try s.push("data: {\"role\":\"assistant\"}\n\n");
        const result = try s.push("data: [DONE]\n\n");
        try testing.expectEqual(@as(usize, 0), result.events.len);
        try testing.expectEqual(SseEnd.clean, s.finish());
    }

    test "缺少 [DONE] 时判定为截断" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var s = scanner(arena.allocator());

        _ = try s.push("data: {\"role\":\"assistant\"}\n\n");
        try testing.expectEqual(SseEnd.truncated, s.finish());
    }

    test "ping 行触发 ping 事件" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var s = scanner(arena.allocator());

        const result = try s.push(": keepalive\n\n");
        try testing.expectEqual(@as(usize, 1), result.events.len);
        try testing.expectEqual(SseEvent.ping, result.events[0]);
    }

    test "usage 字段触发 usage 事件" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var s = scanner(arena.allocator());

        const result = try s.push("data: {\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":5}}\n\n");
        try testing.expectEqual(@as(usize, 2), result.events.len);
        try testing.expectEqual(SseEvent.first_token, result.events[0]);
        try testing.expectEqual(SseEvent.usage, result.events[1]);
    }

    test "跨数据块重组行" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var s = scanner(arena.allocator());

        const first = try s.push("data: {\"role\"");
        try testing.expectEqual(@as(usize, 0), first.events.len);
        const second = try s.push(":\"assistant\"}\n\n");
        try testing.expectEqual(@as(usize, 1), second.events.len);
        try testing.expectEqual(SseEvent.first_token, second.events[0]);

        // 透传必须逐字节保真：两块重新拼成原始字节，不吞不改。
        var passthrough = std_ct.ArrayListUnmanaged(u8).empty;
        try passthrough.appendSlice(arena.allocator(), first.passthrough);
        try passthrough.appendSlice(arena.allocator(), second.passthrough);
        try testing.expectEqualStrings("data: {\"role\":\"assistant\"}\n\n", passthrough.items);
    }

    test "空行分隔帧" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var s = scanner(arena.allocator());

        const result = try s.push("\n\n\n");
        try testing.expectEqual(@as(usize, 0), result.events.len);
    }

    test "处理 CRLF" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var s = scanner(arena.allocator());

        const result = try s.push("data: {\"role\":\"assistant\"}\r\n\r\n");
        try testing.expectEqual(@as(usize, 1), result.events.len);
        try testing.expectEqual(SseEvent.first_token, result.events[0]);
    }

    test "无换行流按上限分块冲刷" {
        // 场景：病态的无换行流，长度超过水位。
        // 验收：每次越过水位的 push 都把保留载荷冲成一帧，消费方可立即排空，保留量
        // 不随流长度增长；透传保持逐字节保真。
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var s = SseScanner.init(allocator, 32);

        // `data: ` 是 6 字节前缀，其余是保留载荷。
        const payload = "data: xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx";
        var flushed: usize = 0;
        var passthrough = std_ct.ArrayListUnmanaged(u8).empty;
        for (0..50) |_| {
            const result = try s.push(payload);
            try passthrough.appendSlice(allocator, result.passthrough);
            const frames = try s.takeDataFrames();
            try testing.expect(frames.len != 0);
            var piece: usize = 0;
            for (frames) |frame| piece += frame.len;
            try testing.expect(piece <= payload.len);
            flushed += piece;
        }
        try testing.expectEqual(50 * (payload.len - 6), flushed);
        var expected_pass = std_ct.ArrayListUnmanaged(u8).empty;
        for (0..50) |_| try expected_pass.appendSlice(allocator, payload);
        try testing.expectEqualStrings(expected_pass.items, passthrough.items);
        // 冲刷后不再保留任何东西。
        try testing.expectEqual(@as(usize, 0), (try s.takeDataFrames()).len);
        try testing.expectEqual(@as(usize, 0), (try s.flushPendingFrame()).len);
        try testing.expectEqual(SseEnd.truncated, s.finish());
    }

    test "冲刷后仍触发事件并识别 [DONE]" {
        // 场景：冲刷发生在行边界（安全点），位于流中。
        // 验收：FirstToken 仍在被冲出的帧上触发，该帧可立即排空，透传保持逐字节保真，
        // 之后的 [DONE] 仍能干净地终止流。
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var s = SseScanner.init(allocator, 16);
        var passthrough = std_ct.ArrayListUnmanaged(u8).empty;

        // 水位以下：不完整行被保留，不冲刷。
        const first = try s.push("data: {\"role\"");
        try passthrough.appendSlice(allocator, first.passthrough);
        try testing.expectEqual(@as(usize, 0), first.events.len);
        try testing.expectEqual(@as(usize, 0), (try s.takeDataFrames()).len);

        // 这一块补完整行并把保留字节推过水位，于是帧在流中被冲出，而不是等到 EOF。
        const second = try s.push(":\"assistant\"}\n\n");
        try passthrough.appendSlice(allocator, second.passthrough);
        try testing.expectEqual(@as(usize, 1), second.events.len);
        try testing.expectEqual(SseEvent.first_token, second.events[0]);
        const frames = try s.takeDataFrames();
        try testing.expectEqual(@as(usize, 1), frames.len);
        try testing.expectEqualStrings("{\"role\":\"assistant\"}", frames[0]);

        try testing.expectEqualStrings("data: {\"role\":\"assistant\"}\n\n", passthrough.items);

        // 冲刷之后的 [DONE] 仍被识别并干净结束。
        const third = try s.push("data: [DONE]\n\n");
        try testing.expectEqual(@as(usize, 0), third.events.len);
        try testing.expectEqual(SseEnd.clean, s.finish());
    }

    test "低于水位时逐字节透传" {
        // 场景：输入小于水位，含一个完整帧与 [DONE] 终止符。
        // 验收：与水位引入前完全一致 —— 逐字节透传、Ping 然后 FirstToken、帧在空行分隔
        // 符处释放、干净结束。
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var s = SseScanner.init(arena.allocator(), 4096);
        const input = ": keepalive\ndata: {\"role\":\"assistant\"}\n\ndata: [DONE]\n\n";

        const result = try s.push(input);
        try testing.expectEqualStrings(input, result.passthrough);
        try testing.expectEqual(@as(usize, 2), result.events.len);
        try testing.expectEqual(SseEvent.ping, result.events[0]);
        try testing.expectEqual(SseEvent.first_token, result.events[1]);

        const frames = try s.takeDataFrames();
        try testing.expectEqual(@as(usize, 1), frames.len);
        try testing.expectEqualStrings("{\"role\":\"assistant\"}", frames[0]);
        try testing.expectEqual(SseEnd.clean, s.finish());
    }

    test "默认保持无界行为" {
        // 场景：默认（无界水位）喂 2000 个块，全程没有空行分隔符。
        // 验收：流中不冲刷 —— 保留行为与水位引入前完全一致；透传逐字节保真，流结束一次性
        // 释放全部保留载荷。
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var s = SseScanner.initUnbounded(allocator);

        const chunk = "data: {\"role\":\"assistant\"}\n";
        const payload = "{\"role\":\"assistant\"}";
        var passthrough = std_ct.ArrayListUnmanaged(u8).empty;
        for (0..2000) |_| {
            const result = try s.push(chunk);
            try passthrough.appendSlice(allocator, result.passthrough);
        }

        try testing.expectEqual(@as(usize, 0), (try s.takeDataFrames()).len);

        var expected_payload = std_ct.ArrayListUnmanaged(u8).empty;
        for (0..2000) |index| {
            if (index > 0) try expected_payload.append(allocator, '\n');
            try expected_payload.appendSlice(allocator, payload);
        }
        const pending = try s.flushPendingFrame();
        try testing.expectEqual(@as(usize, 1), pending.len);
        try testing.expectEqualStrings(expected_payload.items, pending[0]);

        var expected_pass = std_ct.ArrayListUnmanaged(u8).empty;
        for (0..2000) |_| try expected_pass.appendSlice(allocator, chunk);
        try testing.expectEqualStrings(expected_pass.items, passthrough.items);
        try testing.expectEqual(SseEnd.truncated, s.finish());
    }

    // Claude / Responses / Gemini 的正常终止不发 `[DONE]`：它们的终止事件必须被识别为
    // 干净结束。捕获的缺陷：`finish` 只看 `[DONE]`，把三种协议的正常收尾全判成截断。
    test "协议终态事件正常结束流" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        // Claude：`event: message_stop`。
        var claude = scanner(allocator);
        _ = try claude.push("event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n");
        try testing.expectEqual(SseEnd.clean, claude.finish());

        // Responses：终止标记只在 data 载荷里（`"type":"response.completed"`）。
        var responses = scanner(allocator);
        _ = try responses.push("data: {\"type\":\"response.completed\"}\n\n");
        try testing.expectEqual(SseEnd.clean, responses.finish());

        // Gemini：非空 `finishReason`。
        var gemini = scanner(allocator);
        _ = try gemini.push("data: {\"candidates\":[{\"finishReason\":\"STOP\"}]}\n\n");
        try testing.expectEqual(SseEnd.clean, gemini.finish());
    }

    // `finishReason: null` 是 Gemini 的普通增量帧，不是终止；没有终止信号仍是截断。
    test "finishReason 为 null 时仍判为截断" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var s = scanner(arena.allocator());

        _ = try s.push("data: {\"candidates\":[{\"finishReason\":null}]}\n\n");
        try testing.expectEqual(SseEnd.truncated, s.finish());
    }

    // `deinit` 必须释放仍排队的帧载荷（`frame_data` + `ready_frames`）：只 deinit
    // 列表会让每个帧的内容泄漏。`testing.allocator` 会在 deinit 后报告泄漏。
    test "deinit 释放排队的帧载荷" {
        const gpa = std_ct.testing.allocator;
        var s = SseScanner.initUnbounded(gpa);
        defer s.deinit();

        const first = try s.push("data: {\"a\":1}\n\n");
        gpa.free(first.events);
        const second = try s.push("data: {\"b\":2}\n\ndata: {\"c\":3}\n");
        gpa.free(second.events);
        // `{"a":1}` / `{"b":2}` 在 ready_frames，`{"c":3}` 在 frame_data：deinit 释放它们。
    }

    // `takeDataFrames` 转移所有权：调用方释放每个载荷与切片本身，扫描器不得重复释放。
    test "takeDataFrames 转移帧所有权" {
        const gpa = std_ct.testing.allocator;
        var s = SseScanner.initUnbounded(gpa);
        defer s.deinit();

        const pushed = try s.push("data: {\"a\":1}\n\ndata: {\"b\":2}\n\n");
        gpa.free(pushed.events);

        const frames = try s.takeDataFrames();
        try testing.expectEqual(@as(usize, 2), frames.len);
        try testing.expectEqualStrings("{\"a\":1}", frames[0]);
        try testing.expectEqualStrings("{\"b\":2}", frames[1]);
        for (frames) |frame| gpa.free(frame);
        gpa.free(frames);

        // 取走后扫描器不再持有它们。
        try testing.expectEqual(@as(usize, 0), (try s.takeDataFrames()).len);
    }
};
test {
    std.testing.refAllDecls(test_protocol_bridge_tests_sse_scanner);
}
