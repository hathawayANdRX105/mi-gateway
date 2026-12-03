//! `responses_stream` —— 有状态的 Responses 流编码器（`responses` 编解码器的内部
//! 组成部分）。
//!
//! Responses 是**事件生命周期**协议（`response.created` → `output_item.added` →
//! `*_delta` → `*_done` → `response.completed`），而 IR 事件流没有这些边界；本编码器
//! 从状态里把它们补出来 —— 这正是编码侧必须有状态的原因（哪些条目已打开、工具参数
//! 累积到哪一步）。它只被 [`responses`] 的 `streamEncoder` 使用。
//!
//! [`responses`]: responses.zig

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const ir = @import("ir.zig");
const codec_kit = @import("codec_kit.zig");
const sse = @import("sse.zig");

/// 帧收集器：一个 IR 事件可以产出零到多帧。
const Frames = struct {
    list: std.ArrayListUnmanaged([]const u8) = .empty,

    fn append(self: *Frames, allocator: Allocator, frame: []const u8) Allocator.Error!void {
        try self.list.append(allocator, frame);
    }

    fn take(self: *Frames, allocator: Allocator) Allocator.Error![][]const u8 {
        return self.list.toOwnedSlice(allocator);
    }
};

/// 一个已打开工具条目的编码状态。
///
/// `output_index` 是**本格式的条目序号**（与文本条目的自增序列共用），不是 IR 事件
/// 索引 —— 两者是不同命名空间，直接混用会让文本与工具条目在数字上相撞。
const ToolState = struct {
    opened: bool = false,
    item_id: []const u8 = "",
    call_id: []const u8 = "",
    name: []const u8 = "",
    arguments: std.ArrayListUnmanaged(u8) = .empty,
    output_index: u32 = 0,

    fn deinit(self: *ToolState, allocator: Allocator) void {
        if (self.item_id.len != 0) allocator.free(self.item_id);
        if (self.call_id.len != 0) allocator.free(self.call_id);
        if (self.name.len != 0) allocator.free(self.name);
        self.arguments.deinit(allocator);
    }
};

/// 进程内单调递增的 id 序号：Zig 0.17 的 std 没有全局熵源（随机数经 `Io` 获取），
/// 响应 id 只需要在本进程内唯一，因此用序号 + 实例地址播种 PRNG。
var id_sequence = std.atomic.Value(u64).init(0);

/// Rust 侧是 uuid v4 的 simple 形式：`resp_` + 32 位小写十六进制。
fn generatedId(allocator: Allocator, seed_address: usize) Allocator.Error![]const u8 {
    const seed = id_sequence.fetchAdd(1, .monotonic) ^ @as(u64, @truncate(seed_address));
    var prng = std.Random.DefaultPrng.init(seed);
    var bytes: [16]u8 = undefined;
    prng.random().bytes(&bytes);
    const generated = try allocator.alloc(u8, 5 + 32);
    @memcpy(generated[0..5], "resp_");
    @memcpy(generated[5..], &std.fmt.bytesToHex(bytes, .lower));
    return generated;
}

/// 替换一个自有字符串：先分配新值再释放旧值，失败时不留下悬垂指针。
fn setOwned(allocator: Allocator, target: *[]const u8, value: []const u8) Allocator.Error!void {
    const copy = try allocator.dupe(u8, value);
    if (target.*.len != 0) allocator.free(target.*);
    target.* = copy;
}

/// 收尾时待写入最终快照的条目；按 IR 索引排序（Rust `output.sort_by_key`）。
const ClosedItem = struct {
    index: u32,
    value: Value,
};

fn closedItemLessThan(_: void, left: ClosedItem, right: ClosedItem) bool {
    return left.index < right.index;
}

/// `response.output_item.added`（`function_call`，状态 `in_progress`）。
fn toolItemAddedFrame(allocator: Allocator, entry: *const ToolState) Allocator.Error![]const u8 {
    var item = codec_kit.JsonObjectBuilder.init(allocator);
    try item.text("type", "function_call");
    try item.text("id", entry.item_id);
    try item.text("call_id", entry.call_id);
    try item.text("name", entry.name);
    try item.text("arguments", "");
    try item.text("status", "in_progress");
    var frame = codec_kit.JsonObjectBuilder.init(allocator);
    try frame.text("type", "response.output_item.added");
    try frame.number("output_index", @intCast(entry.output_index));
    try frame.obj("item", item);
    return sse.eventFrame(allocator, "response.output_item.added", frame.value());
}

/// 工具条目的收尾帧：`arguments.done` + `output_item.done`。
///
/// 注意 `output_index` 取的是 IR 索引 `index`（与 Rust 侧一致）：收尾帧沿用事件流的
/// 索引命名空间，而打开帧用的是本格式分配的条目序号。
fn closeToolItem(
    allocator: Allocator,
    out: *Frames,
    index: u32,
    state: *const ToolState,
) Allocator.Error!Value {
    var item = codec_kit.JsonObjectBuilder.init(allocator);
    try item.text("type", "function_call");
    try item.text("call_id", state.call_id);
    try item.text("name", state.name);
    try item.text("arguments", state.arguments.items);
    try item.text("status", "completed");

    var arguments_done = codec_kit.JsonObjectBuilder.init(allocator);
    try arguments_done.text("type", "response.function_call_arguments.done");
    try arguments_done.text("item_id", state.item_id);
    try arguments_done.number("output_index", @intCast(index));
    try arguments_done.text("name", state.name);
    try arguments_done.text("arguments", state.arguments.items);
    try out.append(allocator, try sse.eventFrame(
        allocator,
        "response.function_call_arguments.done",
        arguments_done.value(),
    ));

    var item_done = codec_kit.JsonObjectBuilder.init(allocator);
    try item_done.text("type", "response.output_item.done");
    try item_done.number("output_index", @intCast(index));
    try item_done.obj("item", item);
    try out.append(allocator, try sse.eventFrame(allocator, "response.output_item.done", item_done.value()));
    return item.value();
}

/// Responses 流编码器。
///
/// Responses 是**事件生命周期**协议：客户端解析器假定 `response.created` 先到、
/// 每个输出条目的 delta 之前必有 `output_item.added`、流以 `response.completed`
/// （或 `response.incomplete`）收尾。IR 事件流没有这些边界，本编码器负责补出 ——
/// 这就是编码侧需要状态（哪些条目已打开、参数累积到哪）的直接原因。
pub const ResponsesStreamEncoder = struct {
    allocator: Allocator,
    id: []const u8,
    model: []const u8,
    created_sent: bool = false,
    text_index: ?u32 = null,
    text: std.ArrayListUnmanaged(u8) = .empty,
    next_index: u32 = 0,
    tools: std.AutoHashMap(u32, ToolState),
    finished: bool = false,

    pub fn init(self: *ResponsesStreamEncoder, allocator: Allocator) Allocator.Error!void {
        const id = try generatedId(allocator, @intFromPtr(self));

        self.* = .{
            .allocator = allocator,
            .id = id,
            .model = "",
            .tools = std.AutoHashMap(u32, ToolState).init(allocator),
        };
    }

    pub fn deinit(self: *ResponsesStreamEncoder) void {
        if (self.id.len != 0) self.allocator.free(self.id);
        if (self.model.len != 0) self.allocator.free(self.model);
        self.text.deinit(self.allocator);
        var iterator = self.tools.valueIterator();
        while (iterator.next()) |state| state.deinit(self.allocator);
        self.tools.deinit();
        self.allocator.destroy(self);
    }

    fn setId(self: *ResponsesStreamEncoder, id: []const u8) Allocator.Error!void {
        try setOwned(self.allocator, &self.id, id);
    }

    fn setModel(self: *ResponsesStreamEncoder, model: []const u8) Allocator.Error!void {
        try setOwned(self.allocator, &self.model, model);
    }

    /// 整个响应的快照（`response.created` 与 `response.completed` 都携带它）。
    fn responseSnapshot(
        self: *const ResponsesStreamEncoder,
        allocator: Allocator,
        status: []const u8,
        output: Value,
    ) Allocator.Error!Value {
        var snapshot = codec_kit.JsonObjectBuilder.init(allocator);
        try snapshot.text("id", self.id);
        try snapshot.text("object", "response");
        try snapshot.number("created_at", 0);
        try snapshot.text("status", status);
        try snapshot.text("model", self.model);
        try snapshot.put("output", output);
        try snapshot.boolean("parallel_tool_calls", true);
        return snapshot.value();
    }

    /// 确保 `response.created` 已发出（只发一次）。
    fn ensureCreated(self: *ResponsesStreamEncoder, allocator: Allocator, out: *Frames) Allocator.Error!void {
        if (self.created_sent) return;
        self.created_sent = true;
        var payload = codec_kit.JsonObjectBuilder.init(allocator);
        try payload.text("type", "response.created");
        try payload.put("response", try self.responseSnapshot(
            allocator,
            "in_progress",
            codec_kit.JsonArrayBuilder.init(allocator).value(),
        ));
        try out.append(allocator, try sse.eventFrame(allocator, "response.created", payload.value()));
    }

    /// 确保文本条目及其内容 part 已打开，返回文本条目的 `output_index`。
    fn ensureTextItem(self: *ResponsesStreamEncoder, allocator: Allocator, out: *Frames) Allocator.Error!u32 {
        if (self.text_index) |index| return index;
        try self.ensureCreated(allocator, out);
        const index = self.next_index;
        self.next_index += 1;
        self.text_index = index;

        const item_id = try self.messageItemId(allocator, index);
        var item = codec_kit.JsonObjectBuilder.init(allocator);
        try item.text("type", "message");
        try item.text("id", item_id);
        try item.text("role", "assistant");
        try item.text("status", "in_progress");
        try item.arr("content", codec_kit.JsonArrayBuilder.init(allocator));
        var added = codec_kit.JsonObjectBuilder.init(allocator);
        try added.text("type", "response.output_item.added");
        try added.number("output_index", @intCast(index));
        try added.obj("item", item);
        try out.append(allocator, try sse.eventFrame(allocator, "response.output_item.added", added.value()));

        var part = codec_kit.JsonObjectBuilder.init(allocator);
        try part.text("type", "output_text");
        try part.text("text", "");
        try part.arr("annotations", codec_kit.JsonArrayBuilder.init(allocator));
        var part_added = codec_kit.JsonObjectBuilder.init(allocator);
        try part_added.text("type", "response.content_part.added");
        try part_added.text("item_id", item_id);
        try part_added.number("output_index", @intCast(index));
        try part_added.number("content_index", 0);
        try part_added.obj("part", part);
        try out.append(allocator, try sse.eventFrame(allocator, "response.content_part.added", part_added.value()));
        return index;
    }

    fn messageItemId(self: *const ResponsesStreamEncoder, allocator: Allocator, index: u32) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(allocator, "msg_{s}_{d}", .{ self.id, index });
    }

    fn toolItemId(self: *const ResponsesStreamEncoder, allocator: Allocator, index: u32) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(allocator, "fc_{s}_{d}", .{ self.id, index });
    }

    /// 取得或创建某个 IR 索引对应的工具条目，返回条目指针（帧已写入 `out`）。
    ///
    /// `call_id` / `name` 只用于初始化新建的条目；`update_identity` 为真
    /// （`ToolCallStart`）时，它们还会用非空输入补全**已存在**条目的身份 —— 先到的
    /// `ToolCallDelta` 必须不能拿占位 id 覆盖真实身份，所以它传 false。
    fn ensureToolItem(
        self: *ResponsesStreamEncoder,
        allocator: Allocator,
        out: *Frames,
        index: u32,
        call_id: []const u8,
        name: []const u8,
        update_identity: bool,
    ) Allocator.Error!*ToolState {
        try self.ensureCreated(allocator, out);

        // 已存在的条目保留它分配的 output_index；新条目从共享计数器取下一个值。
        const output_index = if (self.tools.get(index)) |state| state.output_index else blk: {
            const allocated = self.next_index;
            self.next_index += 1;
            break :blk allocated;
        };

        var entry: *ToolState = undefined;
        if (self.tools.getPtr(index)) |existing| {
            // 后续事件可能补全更完整的信息。
            if (update_identity and call_id.len != 0) try setOwned(self.allocator, &existing.call_id, call_id);
            if (update_identity and name.len != 0) try setOwned(self.allocator, &existing.name, name);
            entry = existing;
        } else {
            // 先把所有分配做完再插入：失败时哈希表里不会留下未初始化的值。
            const item_id = try self.toolItemId(allocator, output_index);
            errdefer self.allocator.free(item_id);
            const call_copy = try self.allocator.dupe(u8, call_id);
            errdefer self.allocator.free(call_copy);
            const name_copy = try self.allocator.dupe(u8, name);
            errdefer self.allocator.free(name_copy);

            try self.tools.put(index, .{
                .item_id = item_id,
                .call_id = call_copy,
                .name = name_copy,
                .output_index = output_index,
            });
            entry = self.tools.getPtr(index).?;
        }

        if (!entry.opened) {
            entry.opened = true;
            try out.append(allocator, try toolItemAddedFrame(allocator, entry));
        }

        return entry;
    }

    /// 文本条目的收尾三连：`text.done` → `content_part.done` → `output_item.done`。
    /// 返回供最终快照复用的条目 JSON。
    fn closeTextItem(
        self: *const ResponsesStreamEncoder,
        allocator: Allocator,
        out: *Frames,
        index: u32,
    ) Allocator.Error!Value {
        const item_id = try self.messageItemId(allocator, index);
        var part = codec_kit.JsonObjectBuilder.init(allocator);
        try part.text("type", "output_text");
        try part.text("text", self.text.items);
        try part.arr("annotations", codec_kit.JsonArrayBuilder.init(allocator));
        var content = codec_kit.JsonArrayBuilder.init(allocator);
        try content.map(part);

        var item = codec_kit.JsonObjectBuilder.init(allocator);
        try item.text("type", "message");
        try item.text("id", item_id);
        try item.text("role", "assistant");
        try item.text("status", "completed");
        try item.arr("content", content);

        var text_done = codec_kit.JsonObjectBuilder.init(allocator);
        try text_done.text("type", "response.output_text.done");
        try text_done.text("item_id", item_id);
        try text_done.number("output_index", @intCast(index));
        try text_done.number("content_index", 0);
        try text_done.text("text", self.text.items);
        try out.append(allocator, try sse.eventFrame(allocator, "response.output_text.done", text_done.value()));

        var part_done = codec_kit.JsonObjectBuilder.init(allocator);
        try part_done.text("type", "response.content_part.done");
        try part_done.text("item_id", item_id);
        try part_done.number("output_index", @intCast(index));
        try part_done.number("content_index", 0);
        try part_done.obj("part", part);
        try out.append(allocator, try sse.eventFrame(allocator, "response.content_part.done", part_done.value()));

        var item_done = codec_kit.JsonObjectBuilder.init(allocator);
        try item_done.text("type", "response.output_item.done");
        try item_done.number("output_index", @intCast(index));
        try item_done.obj("item", item);
        try out.append(allocator, try sse.eventFrame(allocator, "response.output_item.done", item_done.value()));

        return item.value();
    }

    /// 收尾事件：`response.completed`，截断时改为 `response.incomplete`。
    fn completionFrame(
        self: *const ResponsesStreamEncoder,
        allocator: Allocator,
        reason: ir.StopReason,
        items: Value,
    ) Allocator.Error![]const u8 {
        // 截断与工具调用是不同的停止原因；客户端据此决定是否续写。
        const truncated = reason == .length;
        const event_type = if (truncated) "response.incomplete" else "response.completed";
        const status = if (truncated) "incomplete" else "completed";
        var snapshot = try self.responseSnapshot(allocator, status, items);
        if (truncated) {
            var details = codec_kit.JsonObjectBuilder.init(allocator);
            try details.text("reason", "max_output_tokens");
            try snapshot.object.put(allocator, "incomplete_details", details.value());
        }
        var payload = codec_kit.JsonObjectBuilder.init(allocator);
        try payload.text("type", event_type);
        try payload.put("response", snapshot);
        return sse.eventFrame(allocator, event_type, payload.value());
    }

    /// `response.failed`：失败是终态；同时置 `finished`，让后续 `finish()` 不再发成功
    /// 事件。
    fn failureFrames(
        self: *ResponsesStreamEncoder,
        allocator: Allocator,
        message: []const u8,
    ) Allocator.Error![][]const u8 {
        var out = Frames{};
        errdefer out.list.deinit(allocator);
        try self.ensureCreated(allocator, &out);

        var error_body = codec_kit.JsonObjectBuilder.init(allocator);
        try error_body.text("code", "server_error");
        try error_body.text("message", message);
        var response = codec_kit.JsonObjectBuilder.init(allocator);
        try response.text("id", self.id);
        try response.text("status", "failed");
        try response.obj("error", error_body);
        var payload = codec_kit.JsonObjectBuilder.init(allocator);
        try payload.text("type", "response.failed");
        try payload.obj("response", response);
        try out.append(allocator, try sse.eventFrame(allocator, "response.failed", payload.value()));

        self.finished = true;
        return out.take(allocator);
    }

    /// 收尾：关闭已打开的条目并发出 `response.completed` / `response.incomplete`。
    fn finishStream(
        self: *ResponsesStreamEncoder,
        allocator: Allocator,
        reason: ir.StopReason,
    ) Allocator.Error![][]const u8 {
        if (self.finished) return &.{};
        self.finished = true;

        var out = Frames{};
        errdefer out.list.deinit(allocator);
        try self.ensureCreated(allocator, &out);

        var output = std.ArrayListUnmanaged(ClosedItem).empty;
        defer output.deinit(allocator);

        // 文本条目：补完收尾三连。
        if (self.text_index) |index| {
            const item = try self.closeTextItem(allocator, &out, index);
            try output.append(allocator, .{ .index = index, .value = item });
        }

        // 工具条目：补完 arguments.done + output_item.done（按 IR 索引升序）。
        var tool_indices = std.ArrayListUnmanaged(u32).empty;
        defer tool_indices.deinit(allocator);
        var iterator = self.tools.iterator();
        while (iterator.next()) |entry| {
            if (entry.value_ptr.opened) try tool_indices.append(allocator, entry.key_ptr.*);
        }

        std.mem.sort(u32, tool_indices.items, {}, std.sort.asc(u32));
        for (tool_indices.items) |index| {
            const state = self.tools.getPtr(index).?;
            const item = try closeToolItem(allocator, &out, index, state);
            try output.append(allocator, .{ .index = index, .value = item });
        }

        // 最终快照按 IR 索引排序，与各条目自身的 output_index 分配顺序无关。
        std.mem.sort(ClosedItem, output.items, {}, closedItemLessThan);
        var items = codec_kit.JsonArrayBuilder.init(allocator);
        for (output.items) |closed| try items.append(closed.value);

        try out.append(allocator, try self.completionFrame(allocator, reason, items.value()));
        return out.take(allocator);
    }

    pub fn encodeEvent(
        self: *ResponsesStreamEncoder,
        allocator: Allocator,
        event: *const ir.StreamEvent,
    ) anyerror![][]const u8 {
        switch (event.*) {
            .message_start => |start| {
                // 空 id 保留已生成的 id（不覆盖）；model 总是跟随事件。
                if (start.id.len != 0) try self.setId(start.id);
                try self.setModel(start.model);
                var out = Frames{};
                errdefer out.list.deinit(allocator);
                try self.ensureCreated(allocator, &out);
                return out.take(allocator);
            },
            .text_delta => |delta| {
                var out = Frames{};
                errdefer out.list.deinit(allocator);
                const index = try self.ensureTextItem(allocator, &out);
                try self.text.appendSlice(allocator, delta.text);
                var payload = codec_kit.JsonObjectBuilder.init(allocator);
                try payload.text("type", "response.output_text.delta");
                try payload.text("item_id", try self.messageItemId(allocator, index));
                try payload.number("output_index", @intCast(index));
                try payload.number("content_index", 0);
                try payload.text("delta", delta.text);
                try out.append(allocator, try sse.eventFrame(
                    allocator,
                    "response.output_text.delta",
                    payload.value(),
                ));
                return out.take(allocator);
            },
            .thinking_delta => {
                // Responses 的 reasoning 条目形状很重（summary part + 加密内容），
                // IR 的 ThinkingDelta 不足以重建它；这里不打开任何条目，只确保
                // `created` 已发出，客户端永远不会看到一个解析失败的半成品条目。
                var out = Frames{};
                errdefer out.list.deinit(allocator);
                try self.ensureCreated(allocator, &out);
                return out.take(allocator);
            },
            .tool_call_start => |start| {
                var out = Frames{};
                errdefer out.list.deinit(allocator);
                _ = try self.ensureToolItem(allocator, &out, start.index, start.id, start.name, true);
                return out.take(allocator);
            },
            .tool_call_delta => |delta| {
                // 即使没有 ToolCallStart 也必须打开条目：上游可能只发参数
                // （与 Claude 侧同形状）。
                var out = Frames{};
                errdefer out.list.deinit(allocator);
                const placeholder = try std.fmt.allocPrint(allocator, "call_{d}", .{delta.index});
                defer allocator.free(placeholder);
                const entry = try self.ensureToolItem(allocator, &out, delta.index, placeholder, "", false);
                try entry.arguments.appendSlice(allocator, delta.arguments_delta);
                var payload = codec_kit.JsonObjectBuilder.init(allocator);
                try payload.text("type", "response.function_call_arguments.delta");
                try payload.text("item_id", entry.item_id);
                try payload.number("output_index", @intCast(entry.output_index));
                try payload.text("delta", delta.arguments_delta);
                try out.append(allocator, try sse.eventFrame(
                    allocator,
                    "response.function_call_arguments.delta",
                    payload.value(),
                ));
                return out.take(allocator);
            },
            // Responses 没有独立的 usage 事件；usage 只出现在最终响应快照里，而本
            // 编码器的快照没有 usage 字段，因此这里不发帧（保持既有输出形状）。
            .message_delta, .raw => return &.{},
            .message_stop => |stop| return self.finishStream(allocator, stop.reason),
            // 原样透传的厂商事件在 Responses 里没有对应形状；显式忽略。
            .error_event => |err| return self.failureFrames(allocator, err.message),
        }
    }

    pub fn finish(self: *ResponsesStreamEncoder, allocator: Allocator) anyerror![][]const u8 {
        if (self.finished) return &.{};
        return self.finishStream(allocator, .stop);
    }

    /// Rust 侧沿用 trait 默认空操作：Responses 的终止帧是 `response.completed`，由
    /// `encodeEvent(MessageStop)` / `finish()` 处理；源协议的 `[DONE]` 恰恰要靠
    /// `finish()` 补出收尾帧，所以这里不能提前置 finished。
    pub fn markDone(_: *ResponsesStreamEncoder) void {}
};
