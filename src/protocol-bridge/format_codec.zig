//! 单格式双向编解码器 —— 两跳翻译抽象。
//!
//! 每种格式只与提供方无关的 IR（[`ir`]）互转；注册表把 `src → dst` 拆成
//! 固定两跳 `src.decode → IR → dst.encode`。增加一种格式只需实现一个接口，复杂度
//! 从 N×M 降到 N+M。
//!
//! ## 无状态解码 / 有状态编码
//!
//! 逐事件解码（如 Claude SSE `input_json_delta` → `OpenAI` `tool_calls[].arguments`）
//! 是 1:1 映射，不需要跨事件状态；真正需要逐流状态的是**编码侧** —— Claude/Responses
//! 输出必须按块索引补 `content_block_start` / `output_item.added` 边界帧，并把 IR 的
//! `tool_call_delta` 片段累积成完整 JSON。因此只有 [`FormatCodec.streamEncoder`] 返回的
//! [`StreamEncoder`] 持有可变状态（`*self`），而 [`FormatCodec.decodeEvent`] 保持无状态。
//!
//! 分帧不是编解码器的职责：`decodeEvent` 消费一个完整 SSE 帧的 data 载荷，跨块的
//! 行重组属于管线层共享扫描器（见 [`sse`]）。
//!
//! [`ir`]: ir.zig
//! [`sse`]: sse.zig

const std = @import("std");
const Allocator = std.mem.Allocator;

const adapter = @import("adapter.zig");
const ir = @import("ir.zig");

pub const Protocol = adapter.Protocol;
pub const AdapterError = adapter.AdapterError;

/// 为 `T` 生成 `StreamEncoder` 的函数表适配器：`T` 须提供 encodeEvent /
/// finish / markDone / deinit。每种协议的流编码器持有自己的状态，因此按类型参数生成结构体。
fn StreamEncoderImpl(comptime T: type) type {
    return struct {
        fn encodeEvent(context: *anyopaque, allocator: Allocator, event: *const ir.StreamEvent) anyerror![][]const u8 {
            // context 由 from(T, instance) 写入，始终来自同地址的 *T。
            const self: *T = @ptrCast(@alignCast(context));
            return self.encodeEvent(allocator, event);
        }
        fn finish(context: *anyopaque, allocator: Allocator) anyerror![][]const u8 {
            const self: *T = @ptrCast(@alignCast(context));
            return self.finish(allocator);
        }
        fn markDone(context: *anyopaque) void {
            const self: *T = @ptrCast(@alignCast(context));
            self.markDone();
        }
        fn deinit(context: *anyopaque) void {
            const self: *T = @ptrCast(@alignCast(context));
            self.deinit();
        }
    };
}

/// 一条流一个编码器：`*self` 持有流状态（块索引 / 工具片段累积）。
///
/// 生命周期：逐事件调用 `encodeEvent`，流结束时调用一次 `finish`（发出块结束/收尾帧）。
/// 同一流的调用共享状态；两条流必须各自取 `streamEncoder()`，状态绝不串流。
///
/// 释放责任：编码器实例由 `streamEncoder()` 分配，调用方必须调用
/// [`StreamEncoder.deinit`] 释放。
pub const StreamEncoder = struct {
    context: *anyopaque,
    vtable: *const Vtable,

    pub const Vtable = struct {
        /// 一个 IR 事件 → 零个或多个本格式的 SSE 帧字节（状态机缓冲时为零）。
        encode_event: *const fn (context: *anyopaque, allocator: Allocator, event: *const ir.StreamEvent) anyerror![][]const u8,
        /// 流结束：冲出缓冲的收尾帧。
        finish: *const fn (context: *anyopaque, allocator: Allocator) anyerror![][]const u8,
        /// 上游已经发过显式终止信号（`OpenAI` 的 `[DONE]` / Claude 的 `message_stop`）。
        ///
        /// 调用方看到原始终止帧时调用；之后的 `finish()` 不得再补一个，否则客户端会收到
        /// 两次流终止。默认是空操作：不认识终止帧的格式本来也不该补。
        mark_done: *const fn (context: *anyopaque) void,
        /// 释放编码器实例。
        deinit: *const fn (context: *anyopaque) void,
    };

    pub fn encodeEvent(self: StreamEncoder, allocator: Allocator, event: *const ir.StreamEvent) anyerror![][]const u8 {
        return self.vtable.encode_event(self.context, allocator, event);
    }

    pub fn finish(self: StreamEncoder, allocator: Allocator) anyerror![][]const u8 {
        return self.vtable.finish(self.context, allocator);
    }

    pub fn markDone(self: StreamEncoder) void {
        self.vtable.mark_done(self.context);
    }

    pub fn deinit(self: StreamEncoder) void {
        self.vtable.deinit(self.context);
    }

    /// 由具体编码器类型构造类型擦除句柄。`T` 必须提供：
    /// `encodeEvent(allocator, *const StreamEvent)`、`finish(allocator)`、
    /// `markDone()`、`deinit()`。
    pub fn from(comptime T: type, instance: *T) StreamEncoder {
        const Impl = StreamEncoderImpl(T);
        return .{
            .context = instance,
            .vtable = &.{
                .encode_event = Impl.encodeEvent,
                .finish = Impl.finish,
                .mark_done = Impl.markDone,
                .deinit = Impl.deinit,
            },
        };
    }
};

/// 为 `T` 生成 `FormatCodec` 的函数表适配器：`T` 须提供 format / decodeRequest /
/// encodeRequest / decodeResponse / encodeResponse / decodeEvent / streamEncoder。
/// 每种协议格式一个实现，因此按类型参数生成结构体。
fn FormatCodecImpl(comptime T: type) type {
    return struct {
        fn format(context: *anyopaque) Protocol {
            // context 由 from(T, instance) 写入，始终来自同地址的 *T。
            const self: *T = @ptrCast(@alignCast(context));
            return self.format();
        }
        fn decodeRequest(context: *anyopaque, allocator: Allocator, body: []const u8) anyerror!ir.LlmRequest {
            const self: *T = @ptrCast(@alignCast(context));
            return self.decodeRequest(allocator, body);
        }
        fn encodeRequest(context: *anyopaque, allocator: Allocator, request: *const ir.LlmRequest) anyerror![]const u8 {
            const self: *T = @ptrCast(@alignCast(context));
            return self.encodeRequest(allocator, request);
        }
        fn decodeResponse(context: *anyopaque, allocator: Allocator, body: []const u8) anyerror!ir.LlmResponse {
            const self: *T = @ptrCast(@alignCast(context));
            return self.decodeResponse(allocator, body);
        }
        fn encodeResponse(context: *anyopaque, allocator: Allocator, response: *const ir.LlmResponse) anyerror![]const u8 {
            const self: *T = @ptrCast(@alignCast(context));
            return self.encodeResponse(allocator, response);
        }
        fn decodeEvent(context: *anyopaque, allocator: Allocator, data: []const u8) anyerror![]const ir.StreamEvent {
            const self: *T = @ptrCast(@alignCast(context));
            return self.decodeEvent(allocator, data);
        }
        fn streamEncoder(context: *anyopaque, allocator: Allocator) anyerror!StreamEncoder {
            const self: *T = @ptrCast(@alignCast(context));
            return self.streamEncoder(allocator);
        }
    };
}

/// 单格式编解码器：本格式 ↔ IR 双向。增加一种格式 = 实现这一个接口。
///
/// 每个方法的另一侧都是 IR：`decode*` 把本格式字节解析成 IR，`encode*` 把 IR 渲染成
/// 本格式字节。一个接口覆盖请求与响应两个方向；旧实现按方向拆成不同编解码器，
/// 把方向编码进 `(source, target)` 对，用请求方向的编解码器处理响应正是 G1 记录的
/// 502 根因。
pub const FormatCodec = struct {
    context: *anyopaque,
    vtable: *const Vtable,

    pub const Vtable = struct {
        /// 本编解码器处理的协议格式。
        format: *const fn (context: *anyopaque) Protocol,
        /// 本格式请求体 → IR。
        decode_request: *const fn (context: *anyopaque, allocator: Allocator, body: []const u8) anyerror!ir.LlmRequest,
        /// IR → 本格式请求体。
        encode_request: *const fn (context: *anyopaque, allocator: Allocator, request: *const ir.LlmRequest) anyerror![]const u8,
        /// 本格式非流式响应体 → IR。
        decode_response: *const fn (context: *anyopaque, allocator: Allocator, body: []const u8) anyerror!ir.LlmResponse,
        /// IR → 本格式非流式响应体。
        encode_response: *const fn (context: *anyopaque, allocator: Allocator, response: *const ir.LlmResponse) anyerror![]const u8,
        /// 一个完整 SSE 帧的 data 载荷 → IR 事件（无状态：逐事件 1:1 映射）。
        ///
        /// 输入是**单帧**载荷：跨块行重组由调用方负责（见模块文档）。
        decode_event: *const fn (context: *anyopaque, allocator: Allocator, data: []const u8) anyerror![]const ir.StreamEvent,
        /// 为本格式创建流编码器（有状态：块边界帧、工具片段累积）。
        ///
        /// 每条流调用一次；返回的编码器在流生命周期内持有状态，不跨流共享。
        stream_encoder: *const fn (context: *anyopaque, allocator: Allocator) anyerror!StreamEncoder,
    };

    pub fn format(self: FormatCodec) Protocol {
        return self.vtable.format(self.context);
    }

    pub fn decodeRequest(self: FormatCodec, allocator: Allocator, body: []const u8) anyerror!ir.LlmRequest {
        return self.vtable.decode_request(self.context, allocator, body);
    }

    pub fn encodeRequest(self: FormatCodec, allocator: Allocator, request: *const ir.LlmRequest) anyerror![]const u8 {
        return self.vtable.encode_request(self.context, allocator, request);
    }

    pub fn decodeResponse(self: FormatCodec, allocator: Allocator, body: []const u8) anyerror!ir.LlmResponse {
        return self.vtable.decode_response(self.context, allocator, body);
    }

    pub fn encodeResponse(self: FormatCodec, allocator: Allocator, response: *const ir.LlmResponse) anyerror![]const u8 {
        return self.vtable.encode_response(self.context, allocator, response);
    }

    pub fn decodeEvent(self: FormatCodec, allocator: Allocator, data: []const u8) anyerror![]const ir.StreamEvent {
        return self.vtable.decode_event(self.context, allocator, data);
    }

    pub fn streamEncoder(self: FormatCodec, allocator: Allocator) anyerror!StreamEncoder {
        return self.vtable.stream_encoder(self.context, allocator);
    }

    /// 由具体编解码器类型构造类型擦除句柄。`T` 必须提供与 [`VTable`] 同名的方法，
    /// 参数顺序为 `(self, allocator, …)`。
    pub fn from(comptime T: type, instance: *T) FormatCodec {
        const Impl = FormatCodecImpl(T);
        return .{
            .context = instance,
            .vtable = &.{
                .format = Impl.format,
                .decode_request = Impl.decodeRequest,
                .encode_request = Impl.encodeRequest,
                .decode_response = Impl.decodeResponse,
                .encode_response = Impl.encodeResponse,
                .decode_event = Impl.decodeEvent,
                .stream_encoder = Impl.streamEncoder,
            },
        };
    }
};

/// 单格式注册表：`Protocol → FormatCodec`（不再有 pair 表）。
///
/// [`translateRequest`] / [`translateResponse`] 把 `src → dst` 包成固定两跳
/// `src.decode → IR → dst.encode`，调用方看不到解码/编码的组装。
pub const FormatRegistry = struct {
    allocator: Allocator,
    codecs: std.AutoHashMap(Protocol, FormatCodec),

    /// 空注册表。
    pub fn init(allocator: Allocator) FormatRegistry {
        return .{ .allocator = allocator, .codecs = std.AutoHashMap(Protocol, FormatCodec).init(allocator) };
    }

    pub fn deinit(self: *FormatRegistry) void {
        self.codecs.deinit();
    }

    /// 装入四个内置格式编解码器。
    ///
    /// 这是生产装配使用的入口：任意两种格式都能经两跳互转，无需按对、按方向的转换器。
    pub fn withDefaults(allocator: Allocator) Allocator.Error!FormatRegistry {
        var registry = init(allocator);
        try registry.register(@import("openai.zig").codec());
        try registry.register(@import("claude.zig").codec());
        try registry.register(@import("gemini.zig").codec());
        try registry.register(@import("responses.zig").codec());
        return registry;
    }

    /// 注册单个格式编解码器；同 `format()` 的早期注册被替换。
    pub fn register(self: *FormatRegistry, codec: FormatCodec) Allocator.Error!void {
        try self.codecs.put(codec.format(), codec);
    }

    /// 查一个格式的编解码器；null = 该格式未注册。
    pub fn resolve(self: *const FormatRegistry, format: Protocol) ?FormatCodec {
        return self.codecs.get(format);
    }

    /// 两跳：源格式请求体 → IR → 目标格式请求体。`src == dst` 或任一侧为
    /// [`Protocol.Passthrough`] 时**零转换透传**（字节原样返回，不解析）。
    ///
    /// 返回值可能引用 `body`（透传路径），也可能由 `allocator` 新分配（转换路径）。
    pub fn translateRequest(self: *const FormatRegistry, allocator: Allocator, src: Protocol, dst: Protocol, body: []const u8) anyerror![]const u8 {
        if (isPassthrough(src, dst)) return body;

        const pair = try self.resolvePair(src, dst);
        const decoded = try pair.src.decodeRequest(allocator, body);

        return pair.dst.encodeRequest(allocator, &decoded);
    }

    /// 两跳：源格式响应体 → IR → 目标格式响应体。透传规则同 [`translateRequest`]。
    pub fn translateResponse(self: *const FormatRegistry, allocator: Allocator, src: Protocol, dst: Protocol, body: []const u8) anyerror![]const u8 {
        if (isPassthrough(src, dst)) return body;

        const pair = try self.resolvePair(src, dst);
        const decoded = try pair.src.decodeResponse(allocator, body);

        return pair.dst.encodeResponse(allocator, &decoded);
    }

    const Pair = struct { src: FormatCodec, dst: FormatCodec };

    /// 解析源/目标编解码器；任一缺失都报同一个 `NotRegistered`。
    fn resolvePair(self: *const FormatRegistry, src: Protocol, dst: Protocol) AdapterError!Pair {
        const src_codec = self.resolve(src) orelse return error.NotRegistered;
        const dst_codec = self.resolve(dst) orelse return error.NotRegistered;
        return .{ .src = src_codec, .dst = dst_codec };
    }

    /// 零转换透传条件：同格式，或任一侧显式声明透传。
    pub fn isPassthrough(src: Protocol, dst: Protocol) bool {
        return src == dst or src == .passthrough or dst == .passthrough;
    }
};

const __colocated_test_namespace = @This();

// ---- 合并自 protocol-bridge/tests/format_codec.zig ----
pub const test_protocol_bridge_tests_format_codec = struct {
    // `FormatRegistry` 两跳路由行为测试：方向隔离、零转换透传、未注册错误、
    // 每条流的编码器状态隔离。
    //
    // 用假编解码器（记录调用序列并在输出留可识别标记），不依赖任何具体格式 ——
    // 具体格式在各自文件与 registry_defaults 中测试；本文件只测派发语义。

    const std_ct = @import("std");

    const testing = std_ct.testing;

    const Value = std_ct.json.Value;

    const adapter_ct = @import("adapter.zig");

    const codec_kit = @import("codec_kit.zig");

    const format_codec = __colocated_test_namespace;

    const ir_ct = @import("ir.zig");

    // ---------- 假编解码器 ----------

    const CallLog = struct {
        allocator: Allocator,
        calls: std_ct.ArrayListUnmanaged([]const u8) = .empty,

        fn init(allocator: Allocator) CallLog {
            return .{ .allocator = allocator };
        }

        fn record(self: *CallLog, tag: []const u8, what: []const u8) !void {
            try self.calls.append(self.allocator, try std_ct.fmt.allocPrint(self.allocator, "{s}.{s}", .{ tag, what }));
        }

        fn contains(self: *const CallLog, needle: []const u8) bool {
            for (self.calls.items) |call| {
                if (std_ct.mem.indexOf(u8, call, needle) != null) return true;
            }
            return false;
        }
    };

    /// 记录调用序列并在输出留下 `"encoded_by": "<format>"` 的假编解码器 ——
    /// 断言输出真的来自目标格式的 encode，比断言 `isOk` 更强。
    const FakeCodec = struct {
        format_value: Protocol,
        log: *CallLog,

        pub fn tag(self: *const FakeCodec) []const u8 {
            return self.format_value.tag();
        }

        pub fn format(self: *FakeCodec) Protocol {
            return self.format_value;
        }

        pub fn decodeRequest(self: *FakeCodec, allocator: Allocator, body: []const u8) anyerror!ir_ct.LlmRequest {
            try self.log.record(self.tag(), "decodeRequest");
            const value = codec_kit.decodeBody(allocator, body) catch return error.DecodeFailed;
            return .{
                .model = try allocator.dupe(u8, codec_kit.textField(value, "model") orelse ""),
                .extra = std_ct.json.ObjectMap.empty,
            };
        }

        pub fn encodeRequest(self: *FakeCodec, allocator: Allocator, request: *const ir_ct.LlmRequest) anyerror![]const u8 {
            try self.log.record(self.tag(), "encodeRequest");
            var map = codec_kit.JsonObjectBuilder.init(allocator);
            try map.text("encoded_by", self.tag());
            try map.text("model", request.model);
            return codec_kit.encodeValue(allocator, map.value());
        }

        pub fn decodeResponse(self: *FakeCodec, allocator: Allocator, body: []const u8) anyerror!ir_ct.LlmResponse {
            try self.log.record(self.tag(), "decodeResponse");
            const value = codec_kit.decodeBody(allocator, body) catch return error.DecodeFailed;
            const outputs = try allocator.alloc(ir_ct.ContentBlock, 1);
            outputs[0] = .{ .text = "x" };
            return .{
                .id = try allocator.dupe(u8, codec_kit.textField(value, "id") orelse "fallback"),
                .model = "m",
                .outputs = outputs,
                .usage = .{ .prompt_tokens = 1, .completion_tokens = 2 },
                .stop_reason = .stop,
            };
        }

        pub fn encodeResponse(self: *FakeCodec, allocator: Allocator, response: *const ir_ct.LlmResponse) anyerror![]const u8 {
            try self.log.record(self.tag(), "encodeResponse");
            var map = codec_kit.JsonObjectBuilder.init(allocator);
            try map.text("encoded_by", self.tag());
            try map.text("id", response.id);
            return codec_kit.encodeValue(allocator, map.value());
        }

        pub fn decodeEvent(self: *FakeCodec, allocator: Allocator, data: []const u8) anyerror![]const ir_ct.StreamEvent {
            try self.log.record(self.tag(), "decodeEvent");
            const events = try allocator.alloc(ir_ct.StreamEvent, 1);
            events[0] = .{ .text_delta = .{ .index = 0, .text = try allocator.dupe(u8, data) } };
            return events;
        }

        pub fn streamEncoder(self: *FakeCodec, allocator: Allocator) anyerror!StreamEncoder {
            try self.log.record(self.tag(), "streamEncoder");
            const encoder = try allocator.create(FakeEncoder);
            encoder.* = .{ .tag_value = self.tag(), .allocator = allocator };
            return StreamEncoder.from(FakeEncoder, encoder);
        }
    };

    /// 累积式编码器：`encodeEvent` 只缓冲，`finish` 一次吐出全部 —— 故意反转
    /// “逐事件 1:1 透传” 的形状：状态若不在编码器里，`finish` 就看不到全部事件。
    const FakeEncoder = struct {
        tag_value: []const u8,
        allocator: Allocator,
        pending: std_ct.ArrayListUnmanaged([]const u8) = .empty,

        pub fn encodeEvent(self: *FakeEncoder, allocator: Allocator, event: *const ir_ct.StreamEvent) anyerror![][]const u8 {
            switch (event.*) {
                .text_delta => |delta| {
                    const owned = try allocator.dupe(u8, delta.text);
                    errdefer allocator.free(owned);
                    try self.pending.append(allocator, owned);
                },
                else => {},
            }
            return &.{};
        }

        pub fn finish(self: *FakeEncoder, allocator: Allocator) anyerror![][]const u8 {
            const joined = try std_ct.mem.join(allocator, "|", self.pending.items);
            const out = try allocator.alloc([]const u8, 1);
            out[0] = try std_ct.fmt.allocPrint(allocator, "{s}:{s}", .{ self.tag_value, joined });
            return out;
        }

        pub fn markDone(_: *FakeEncoder) void {}

        pub fn deinit(self: *FakeEncoder) void {
            self.allocator.destroy(self);
        }
    };

    // ---------- 夹具 ----------

    fn mkRequest(allocator: Allocator, model: []const u8) !ir_ct.LlmRequest {
        _ = allocator;
        return .{ .model = model, .extra = std_ct.json.ObjectMap.empty };
    }

    fn mkRegistry(allocator: Allocator, log: *CallLog, formats: []const Protocol, codecs: []FakeCodec) !FormatRegistry {
        var registry = FormatRegistry.init(allocator);
        for (formats, 0..) |fmt, index| {
            codecs[index] = .{ .format_value = fmt, .log = log };
            try registry.register(FormatCodec.from(FakeCodec, &codecs[index]));
        }
        return registry;
    }

    /// 不是合法 JSON 的二进制垃圾：任何真的解析它的编解码器都会失败。
    const garbage = "\x00\xff\x01prose not json";

    // ---------- 测试 ----------

    // 1. 两跳路由：src decode + dst encode；输出必须来自 dst 的 encode。
    test "请求转换经过两跳并返回目标格式编码" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        var log = CallLog.init(allocator);
        var codecs: [2]FakeCodec = undefined;
        var registry = try mkRegistry(allocator, &log, &.{ .anthropic, .gemini }, &codecs);

        const out = try registry.translateRequest(allocator, .anthropic, .gemini, "{\"model\":\"m1\"}");
        const value = try std_ct.json.parseFromSliceLeaky(Value, allocator, out, .{});
        try testing.expectEqualStrings("gemini", codec_kit.textField(value, "encoded_by").?);
        try testing.expectEqualStrings("m1", codec_kit.textField(value, "model").?);

        try testing.expectEqual(@as(usize, 2), log.calls.items.len);
        try testing.expectEqualStrings("claude.decodeRequest", log.calls.items[0]);
        try testing.expectEqualStrings("gemini.encodeRequest", log.calls.items[1]);
    }

    // 2. 方向隔离：请求方向只碰请求方法，响应方向只碰响应方法。
    test "转换隔离请求与响应方向" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        var log = CallLog.init(allocator);
        var codecs: [2]FakeCodec = undefined;
        var registry = try mkRegistry(allocator, &log, &.{ .anthropic, .openai }, &codecs);

        _ = try registry.translateRequest(allocator, .anthropic, .openai, "{\"model\":\"m\"}");
        try testing.expect(!log.contains("response"));

        log.calls.clearRetainingCapacity();
        _ = try registry.translateResponse(allocator, .openai, .anthropic, "{\"id\":\"r1\"}");
        try testing.expectEqual(@as(usize, 2), log.calls.items.len);
        try testing.expectEqualStrings("openai.decodeResponse", log.calls.items[0]);
        try testing.expectEqualStrings("claude.encodeResponse", log.calls.items[1]);
        try testing.expect(!log.contains("request"));
    }

    // 3. 零转换透传：同格式，或任一侧 Passthrough，字节原样返回。载荷是非法 JSON，
    //    任何真实解析都会失败 —— 让 “原样” 可证伪。
    test "透传转换逐字节返回原始载荷" {
        var registry = FormatRegistry.init(testing.allocator);
        defer registry.deinit();

        const cases = [_][2]Protocol{
            .{ .anthropic, .anthropic },
            .{ .openai, .openai },
            .{ .openai_responses, .openai_responses },
            .{ .passthrough, .anthropic },
            .{ .gemini, .passthrough },
        };
        for (cases) |case| {
            const request_out = try registry.translateRequest(testing.allocator, case[0], case[1], garbage);
            try testing.expectEqualStrings(garbage, request_out);
            const response_out = try registry.translateResponse(testing.allocator, case[0], case[1], garbage);
            try testing.expectEqualStrings(garbage, response_out);
        }
    }

    // 4. 未注册格式：resolve 返回 null，translate 返回 NotRegistered（不 panic、不静默透传）。
    test "未注册格式返回 NotRegistered" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        var log = CallLog.init(allocator);
        var codecs: [1]FakeCodec = undefined;
        var registry = try mkRegistry(allocator, &log, &.{.anthropic}, &codecs);

        try testing.expect(registry.resolve(.gemini) == null);
        try testing.expect(registry.resolve(.anthropic) != null);

        try testing.expectError(error.NotRegistered, registry.translateRequest(allocator, .anthropic, .gemini, "{\"model\":\"m\"}"));
        // 未注册的源格式也必须失败（不能因为目标存在就放过）。
        try testing.expectError(error.NotRegistered, registry.translateResponse(allocator, .gemini, .anthropic, "{}"));
        try testing.expectEqual(@as(usize, 0), log.calls.items.len);
    }

    // 5. 每条流拿新编码器，状态绝不混合。
    test "流编码器不共享状态" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        var log = CallLog.init(allocator);
        var codecs: [1]FakeCodec = undefined;
        var registry = try mkRegistry(allocator, &log, &.{.anthropic}, &codecs);
        const codec = registry.resolve(.anthropic).?;

        const encoder_a = try codec.streamEncoder(allocator);
        defer encoder_a.deinit();
        const encoder_b = try codec.streamEncoder(allocator);
        defer encoder_b.deinit();

        _ = try encoder_a.encodeEvent(allocator, &.{ .text_delta = .{ .index = 0, .text = "alpha" } });
        _ = try encoder_b.encodeEvent(allocator, &.{ .text_delta = .{ .index = 0, .text = "beta" } });

        const out_a = try encoder_a.finish(allocator);
        const out_b = try encoder_b.finish(allocator);
        try testing.expectEqualStrings("claude:alpha", out_a[0]);
        try testing.expectEqualStrings("claude:beta", out_b[0]);
    }

    // 6. 编码器真的跨事件持有状态：同一流里的多个事件在 finish 时全部可见。
    test "流编码器跨事件累积状态" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        var log = CallLog.init(allocator);
        var codecs: [1]FakeCodec = undefined;
        var registry = try mkRegistry(allocator, &log, &.{.openai_responses}, &codecs);
        const codec = registry.resolve(.openai_responses).?;

        const encoder = try codec.streamEncoder(allocator);
        defer encoder.deinit();

        for ([_][]const u8{ "one", "two", "three" }) |text| {
            const frames = try encoder.encodeEvent(allocator, &.{ .text_delta = .{ .index = 0, .text = text } });
            try testing.expectEqual(@as(usize, 0), frames.len);
        }

        const out = try encoder.finish(allocator);
        try testing.expectEqualStrings("openai_resp:one|two|three", out[0]);
        try testing.expectEqual(@as(usize, 1), log.calls.items.len);
        try testing.expectEqualStrings("openai_resp.streamEncoder", log.calls.items[0]);
    }

    // 7. 编解码器工厂把 IR 请求原样带进第二跳。
    test "FormatCodec 请求编解码往返" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        var log = CallLog.init(allocator);
        var fake = FakeCodec{ .format_value = .anthropic, .log = &log };
        const codec = FormatCodec.from(FakeCodec, &fake);

        try testing.expectEqual(Protocol.anthropic, codec.format());
        const request = try mkRequest(allocator, "m");
        const body = try codec.encodeRequest(allocator, &request);
        const decoded = try codec.decodeRequest(allocator, body);
        try testing.expectEqualStrings("m", decoded.model);

        const events = try codec.decodeEvent(allocator, "payload");
        try testing.expectEqual(@as(usize, 1), events.len);
        try testing.expectEqualStrings("payload", events[0].text_delta.text);
    }
};

// ---- 合并自 protocol-bridge/tests/registry_defaults.zig ----
pub const test_protocol_bridge_tests_registry_defaults = struct {
    // 四格式编解码器经注册表组合的集成测试。
    //
    // `tests/format_codec.zig` 用假编解码器验证注册表的派发语义；本文件换上
    // `withDefaults()` 装配的**真实编解码器**，验证四种格式确实能互相转换 —— 这是两跳
    // 抽象的核心承诺（N 个编解码器覆盖 N×(N-1) 个方向），也是 WP6 接线前的最后安全网。

    const std_ct = @import("std");

    const testing = std_ct.testing;

    const Value = std_ct.json.Value;

    const adapter_ct = @import("adapter.zig");

    const codec_kit = @import("codec_kit.zig");

    const format_codec = __colocated_test_namespace;

    const ir_ct = @import("ir.zig");

    fn parse(allocator: Allocator, text: []const u8) !Value {
        return std_ct.json.parseFromSliceLeaky(Value, allocator, text, .{});
    }

    /// 每种格式都能表达的最小请求体（一条 user 消息）。
    fn requestFor(allocator: Allocator, fmt: Protocol) ![]const u8 {
        const text = switch (fmt) {
            .openai =>
            \\{"model":"m","messages":[{"role":"user","content":"ping"}]}
            ,
            .anthropic =>
            \\{"model":"m","max_tokens":64,"messages":[{"role":"user","content":"ping"}]}
            ,
            .gemini =>
            \\{"contents":[{"role":"user","parts":[{"text":"ping"}]}]}
            ,
            .openai_responses =>
            \\{"model":"m","input":"ping"}
            ,
            .passthrough =>
            \\{"whatever":true}
            ,
        };
        return allocator.dupe(u8, text);
    }

    /// 从 Content 字段抽取用户文本。Claude/[OI] 同时接受 “字符串” 与 “块数组” 两种形式，
    /// 两种都必须识别。
    fn textFromContent(content: Value) ?[]const u8 {
        switch (content) {
            .string => |text| return text,
            .array => |array| {
                for (array.items) |block| {
                    if (codec_kit.textField(block, "text")) |text| return text;
                }
            },
            else => {},
        }
        return null;
    }

    /// 用户文本在各格式请求体中应出现的位置（用于断言内容真的搬过去了）。
    fn userTextOf(fmt: Protocol, value: Value) ?[]const u8 {
        switch (fmt) {
            .openai, .anthropic => {
                const messages = codec_kit.arrayField(value, "messages") orelse return null;
                if (messages.items.len == 0) return null;
                const content = codec_kit.field(messages.items[0], "content") orelse return null;
                return textFromContent(content);
            },
            .gemini => {
                const contents = codec_kit.arrayField(value, "contents") orelse return null;
                if (contents.items.len == 0) return null;
                const parts = codec_kit.arrayField(contents.items[0], "parts") orelse return null;
                if (parts.items.len == 0) return null;
                return codec_kit.textField(parts.items[0], "text");
            },
            .openai_responses => {
                const input = codec_kit.arrayField(value, "input") orelse return null;
                if (input.items.len == 0) return null;
                const content = codec_kit.arrayField(input.items[0], "content") orelse return null;
                if (content.items.len == 0) return null;
                return codec_kit.textField(content.items[0], "text");
            },
            .passthrough => return null,
        }
    }

    // 全部格式对：12 个有序方向（四格式，排除自转换与 Passthrough）都必须成功，产出字节
    // 必须是目标格式可解析的形状，且用户文本原样到达。
    test "真实编解码器经注册表互通" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        var registry = try FormatRegistry.withDefaults(allocator);
        const formats = [_]Protocol{ .openai, .anthropic, .gemini, .openai_responses };

        for (formats) |src| {
            for (formats) |dst| {
                if (src == dst) continue;
                const body = try requestFor(allocator, src);
                const out = registry.translateRequest(allocator, src, dst, body) catch |err| {
                    std_ct.debug.print("{s} -> {s} failed: {s}\n", .{ src.tag(), dst.tag(), @errorName(err) });
                    return err;
                };
                const value = try parse(allocator, out);
                const text = userTextOf(dst, value) orelse {
                    std_ct.debug.print("{s} -> {s} output has no user text: {s}\n", .{ src.tag(), dst.tag(), out });
                    return error.TestUnexpectedOutcome;
                };
                try testing.expectEqualStrings("ping", text);
            }
        }
    }

    // 关键混合路径：Claude 客户端 → [OI] 上游。
    test "claude 客户端到 openai 上游保留工具定义" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        var registry = try FormatRegistry.withDefaults(allocator);
        const body =
            \\{"model":"claude-x","max_tokens":128,"messages":[{"role":"user","content":"search something"}],
            \\"tools":[{"name":"search","description":"find","input_schema":{"type":"object","properties":{"q":{"type":"string"}}}}]}
        ;
        const out = try registry.translateRequest(allocator, .anthropic, .openai, body);
        const value = try parse(allocator, out);

        const tools = codec_kit.arrayField(value, "tools").?;
        const function = codec_kit.field(tools.items[0], "function").?;
        try testing.expectEqualStrings("search", codec_kit.textField(function, "name").?);
        const parameters = codec_kit.field(function, "parameters").?;
        const q = codec_kit.field(codec_kit.field(parameters, "properties").?, "q").?;
        try testing.expectEqualStrings("string", codec_kit.textField(q, "type").?);
        try testing.expectEqual(@as(i64, 128), codec_kit.intField(value, "max_tokens").?);
        // system 位置不同：Claude 有时会变成 Chat 的 system 消息（本例没有）。
        try testing.expectEqual(@as(usize, 1), codec_kit.arrayField(value, "messages").?.items.len);
    }

    // 反方向：[OI] 客户端 → Claude 上游。Claude 要求 max_tokens，缺了上游会 400，
    // 所以两跳必须补默认值。
    test "openai 客户端到 claude 上游补齐必填 max_tokens" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        var registry = try FormatRegistry.withDefaults(allocator);
        const body =
            \\{"model":"gpt-x","messages":[{"role":"user","content":"hi"}]}
        ;
        const out = try registry.translateRequest(allocator, .openai, .anthropic, body);
        const value = try parse(allocator, out);

        const max_tokens = codec_kit.uintField(value, "max_tokens") orelse return error.TestUnexpectedOutcome;
        try testing.expect(max_tokens > 0);
        const messages = codec_kit.arrayField(value, "messages").?;
        try testing.expectEqualStrings("hi", textFromContent(codec_kit.field(messages.items[0], "content").?).?);
    }

    // Responses 客户端 → Claude 上游（组合路由的最简形式）。
    test "responses 客户端请求可转换到 claude 上游" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        var registry = try FormatRegistry.withDefaults(allocator);
        const body =
            \\{"model":"gpt-5","instructions":"be brief","input":"hello"}
        ;
        const out = try registry.translateRequest(allocator, .openai_responses, .anthropic, body);
        const value = try parse(allocator, out);

        // instructions 必须落到 Claude 顶层 system。
        const system = codec_kit.field(value, "system").?;
        const system_text = switch (system) {
            .string => |text| text,
            .array => |array| if (array.items.len != 0) codec_kit.textField(array.items[0], "text") orelse "" else "",
            else => "",
        };
        try testing.expectEqualStrings("be brief", system_text);

        const messages = codec_kit.arrayField(value, "messages").?;
        try testing.expectEqualStrings("hello", textFromContent(codec_kit.field(messages.items[0], "content").?).?);
        try testing.expect((codec_kit.uintField(value, "max_tokens") orelse 0) > 0);
    }

    // 响应方向两跳：Claude 上游响应 → [OI] 客户端形状。
    test "claude 响应转换为 openai 结构" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        var registry = try FormatRegistry.withDefaults(allocator);
        const body =
            \\{"id":"msg_1","type":"message","role":"assistant","model":"claude-x",
            \\"content":[{"type":"text","text":"pong"}],"stop_reason":"end_turn",
            \\"usage":{"input_tokens":4,"output_tokens":2}}
        ;
        const out = try registry.translateResponse(allocator, .anthropic, .openai, body);
        const value = try parse(allocator, out);

        try testing.expectEqualStrings("chat.completion", codec_kit.textField(value, "object").?);
        const choices = codec_kit.arrayField(value, "choices").?;
        try testing.expectEqualStrings("pong", codec_kit.textField(codec_kit.field(choices.items[0], "message").?, "content").?);
        try testing.expectEqualStrings("stop", codec_kit.textField(choices.items[0], "finish_reason").?);
        try testing.expectEqual(@as(i64, 4), codec_kit.intField(codec_kit.field(value, "usage").?, "prompt_tokens").?);
    }

    // Passthrough 必须原样通过任何格式：连非法 JSON 都不得报错。
    test "真实注册表的 passthrough 模式直接透传" {
        var registry = try FormatRegistry.withDefaults(testing.allocator);
        defer registry.deinit();

        const garbage = "\x00\xff not json";
        for ([_]Protocol{ .openai, .anthropic, .gemini, .openai_responses }) |dst| {
            const out = try registry.translateRequest(testing.allocator, .passthrough, dst, garbage);
            try testing.expectEqualStrings(garbage, out);
        }
    }

    // IR 把 usage 归一化为子集语义（prompt/completion 是总量，cache/reasoning 是子集）。
    // 两个方向的不匹配都必须成立：Claude 的加性缓存字段要并入 prompt_tokens，[OI] 的
    // 已含缓存 prompt_tokens 要在变成 Claude input_tokens 之前减掉。
    test "usage 跨协议归一化" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        var registry = try FormatRegistry.withDefaults(allocator);

        // Claude → [OI]：cached/creation 并入 prompt_tokens。
        const claude =
            \\{"id":"msg_1","type":"message","role":"assistant","model":"claude-x",
            \\"content":[{"type":"text","text":"hi"}],"stop_reason":"end_turn",
            \\"usage":{"input_tokens":10,"output_tokens":20,"cache_read_input_tokens":4,"cache_creation_input_tokens":6}}
        ;
        const openai_out = try registry.translateResponse(allocator, .anthropic, .openai, claude);
        const openai_value = try parse(allocator, openai_out);
        const usage = codec_kit.field(openai_value, "usage").?;
        try testing.expectEqual(@as(i64, 20), codec_kit.intField(usage, "prompt_tokens").?);
        try testing.expectEqual(@as(i64, 4), codec_kit.intField(codec_kit.field(usage, "prompt_tokens_details").?, "cached_tokens").?);
        try testing.expectEqual(@as(i64, 40), codec_kit.intField(usage, "total_tokens").?);

        // [OI] → Claude：input_tokens 排除已缓存的子集（不重复计数）。
        const openai =
            \\{"id":"chatcmpl_1","object":"chat.completion","model":"gpt-x",
            \\"choices":[{"index":0,"message":{"role":"assistant","content":"hi"},"finish_reason":"stop"}],
            \\"usage":{"prompt_tokens":100,"completion_tokens":50,"prompt_tokens_details":{"cached_tokens":80}}}
        ;
        const claude_out = try registry.translateResponse(allocator, .openai, .anthropic, openai);
        const claude_value = try parse(allocator, claude_out);
        const claude_usage = codec_kit.field(claude_value, "usage").?;
        try testing.expectEqual(@as(i64, 20), codec_kit.intField(claude_usage, "input_tokens").?);
        try testing.expectEqual(@as(i64, 80), codec_kit.intField(claude_usage, "cache_read_input_tokens").?);
    }
};
