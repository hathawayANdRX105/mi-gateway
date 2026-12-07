//! 单次上游转发：准备、协议转换、执行、整形响应。
//!
//! 请求头必须已由阶段清洗干净，本模块只负责优先级
//!（渠道覆盖 > 适配器认证 > 客户端头）与去重。

const std = @import("std");
const gateway_core = @import("gateway_core");
const gateway_metering = @import("gateway_metering");
const gateway_pipeline = @import("gateway_pipeline");
const gateway_protocol_bridge = @import("gateway_protocol_bridge");

const adapter = @import("adapter.zig");
const egress = @import("egress.zig");
const status = @import("status.zig");

const Allocator = std.mem.Allocator;
const Header = gateway_pipeline.Header;
const NormalizedError = gateway_core.NormalizedError;
const Protocol = gateway_protocol_bridge.Protocol;

const error_preview_limit: usize = 2048;
const max_non_stream_body_bytes: usize = 16 * 1024 * 1024;

pub const ForwardTask = struct {
    candidate: *const gateway_pipeline.SelectedRoute,
    path: []const u8,
    /// 已由阶段清洗；认证与逐跳头均不存在。
    headers: []const Header,
    body: []const u8,
    stream: bool,
    inbound: gateway_pipeline.ProtocolKind,
};

pub const ForwardOutcome = union(enum) {
    response: egress.ForwardedResponse,
    failure: NormalizedError,
};

const RequestBodyOutcome = union(enum) {
    rewritten: []const u8,
    failure: NormalizedError,
};

const BodyReadOutcome = union(enum) {
    complete: []const u8,
    failure: NormalizedError,
};

/// 合并头而不负责其字符串释放；同名时首个胜出，
/// 大小写不敏感，顺序为：渠道覆盖、适配器认证、客户端。
/// 返回切片归 `allocator` 所有；字符串不负责释放，在同步的
/// `Egress.execute` 调用期间保持有效。
pub fn mergeHeaders(
    allocator: Allocator,
    prepared: *const adapter.PreparedRequest,
    client_headers: []const Header,
) Allocator.Error![]Header {
    var merged: std.ArrayListUnmanaged(Header) = .empty;
    errdefer merged.deinit(allocator);
    try merged.ensureTotalCapacity(allocator, prepared.extra_headers.len + 1 + client_headers.len);

    try appendUniqueHeader(&merged, allocator, prepared.auth_header);
    try appendUniqueHeaders(&merged, allocator, prepared.extra_headers);
    try appendUniqueHeaders(&merged, allocator, client_headers);

    // 先过一遍 auth 只是为了拿到容量下界；渠道覆盖必须排在首段，
    // 因此按契约顺序重建。
    merged.clearRetainingCapacity();
    try appendUniqueHeaders(&merged, allocator, prepared.extra_headers);
    try appendUniqueHeader(&merged, allocator, prepared.auth_header);
    try appendUniqueHeaders(&merged, allocator, client_headers);
    return merged.toOwnedSlice(allocator);
}

fn appendUniqueHeaders(
    merged: *std.ArrayListUnmanaged(Header),
    allocator: Allocator,
    headers: []const Header,
) Allocator.Error!void {
    for (headers) |header| try appendUniqueHeader(merged, allocator, header);
}

fn appendUniqueHeader(
    merged: *std.ArrayListUnmanaged(Header),
    allocator: Allocator,
    header: Header,
) Allocator.Error!void {
    for (merged.items) |existing| {
        if (std.ascii.eqlIgnoreCase(existing.name, header.name)) return;
    }
    try merged.append(allocator, header);
}

/// 执行一次已准备好的转发尝试。领域失败作为数据返回；
/// 分配失败留在错误联合中。`allocator` 必须是请求
/// arena，因为成功的非流式响应体及其流状态归 arena 所有。
pub fn forwardOnce(
    allocator: Allocator,
    task: *const ForwardTask,
    egress_executor: egress.Egress,
    formats: *const gateway_protocol_bridge.FormatRegistry,
    timeouts: *const gateway_core.Timeouts,
) anyerror!ForwardOutcome {
    const rewritten = try rewriteUpstreamModel(allocator, task.body, task.candidate.upstream_model);
    const request_body = switch (rewritten) {
        .rewritten => |body| body,
        .failure => |failure| return .{ .failure = failure },
    };

    const url_model = try resolveUpstreamModel(allocator, request_body, task.candidate.upstream_model);

    var prepared = try prepareForward(allocator, task, url_model);
    defer prepared.deinit(allocator);

    const merged_headers = try mergeHeaders(allocator, &prepared, task.headers);
    defer allocator.free(merged_headers);

    const inbound = Protocol.fromKind(task.inbound);
    const upstream = Protocol.fromProviderType(task.candidate.provider_type);
    const translated_request = formats.translateRequest(allocator, inbound, upstream, request_body) catch |err| {
        const message = try std.fmt.allocPrint(allocator, "request protocol translation failed: {s}", .{@errorName(err)});
        return .{ .failure = normalizedFailure(400, false, message) };
    };

    const upstream_response = egress_executor.execute(
        allocator,
        task.candidate.unit.public_model,
        prepared.url,
        merged_headers,
        translated_request,
        timeouts,
    ) catch |err| {
        if (err == error.OutOfMemory) return err;
        const message = try std.fmt.allocPrint(allocator, "upstream request failed: {s}", .{@errorName(err)});
        return .{ .failure = normalizedFailure(502, true, message) };
    };

    if (upstream_response.status < 200 or upstream_response.status > 299) {
        return classifyResponseFailure(allocator, &upstream_response);
    }

    if (task.stream) {
        if (inbound != upstream) {
            upstream_response.body.deinit();
            const message = try std.fmt.allocPrint(
                allocator,
                "cross-protocol streaming translation is not implemented: {s} -> {s}",
                .{ upstream.tag(), inbound.tag() },
            );
            return .{ .failure = normalizedFailure(502, false, message) };
        }
        return .{ .response = upstream_response };
    }

    return translateWholeResponse(allocator, &upstream_response, formats, upstream, inbound);
}

/// 提取 prepare 的构造过程，使 `extra_headers` 的 errdefer 作用域止于本函数返回；
/// 否则 `forwardOnce` 里 `prepare` 成功后的 errdefer 会与 `prepared.deinit` 叠加，
/// 在后续步骤（mergeHeaders / egress）失败时把 extra_headers 释放两次。
fn prepareForward(
    allocator: Allocator,
    task: *const ForwardTask,
    url_model: []const u8,
) Allocator.Error!adapter.PreparedRequest {
    const extra_headers = try adapter.extraHeadersFromSettings(allocator, &task.candidate.settings);
    errdefer adapter.freeHeaders(allocator, extra_headers);

    return try adapter.prepare(
        allocator,
        task.candidate,
        task.path,
        task.candidate.provider_type,
        task.inbound,
        task.stream,
        url_model,
        extra_headers,
    );
}

fn rewriteUpstreamModel(
    allocator: Allocator,
    body: []const u8,
    upstream_model: []const u8,
) Allocator.Error!RequestBodyOutcome {
    var parsed = (try gateway_metering.usage.parseJson(allocator, body)) orelse
        return .{ .failure = normalizedFailure(400, false, "request body must be valid JSON") };
    defer parsed.deinit();

    var object = switch (parsed.value) {
        .object => |object| object,
        else => return .{ .failure = normalizedFailure(400, false, "request body must be a JSON object") },
    };
    if (upstream_model.len == 0 or !object.contains("model")) return .{ .rewritten = body };

    if (object.get("model")) |current| {
        if (current == .string and std.mem.eql(u8, current.string, upstream_model)) {
            return .{ .rewritten = body };
        }
    }

    try object.put(allocator, "model", .{ .string = upstream_model });
    parsed.value = .{ .object = object };
    return .{ .rewritten = try std.json.Stringify.valueAlloc(allocator, parsed.value, .{}) };
}

fn resolveUpstreamModel(
    allocator: Allocator,
    body: []const u8,
    upstream_model: []const u8,
) Allocator.Error![]const u8 {
    const resolved = if (upstream_model.len != 0) upstream_model else blk: {
        var parsed = (try gateway_metering.usage.parseJson(allocator, body)) orelse return "";
        defer parsed.deinit();
        const model = switch (parsed.value) {
            .object => |object| if (object.get("model")) |value| switch (value) {
                .string => |text| text,
                else => break :blk "",
            } else break :blk "",
            else => break :blk "",
        };
        break :blk model;
    };
    return if (isSafeUrlModel(resolved)) resolved else "";
}

fn isSafeUrlModel(model: []const u8) bool {
    if (model.len == 0) return false;
    for (model) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '.' and byte != '-' and byte != '_') return false;
    }
    return true;
}

fn classifyResponseFailure(
    allocator: Allocator,
    response: *const egress.ForwardedResponse,
) anyerror!ForwardOutcome {
    var body = response.body;
    defer body.deinit();

    const preview = try readErrorPreview(allocator, &body);
    return .{ .failure = status.classifyUpstreamFailure(response.status, preview, response.retry_after_ms) };
}

fn readErrorPreview(allocator: Allocator, body: *gateway_pipeline.ByteStream) Allocator.Error![]const u8 {
    var buffer: [error_preview_limit]u8 = undefined;
    var used: usize = 0;
    while (used < buffer.len) {
        const chunk = body.next() catch break;
        const bytes = chunk orelse break;
        const take = @min(bytes.len, buffer.len - used);
        @memcpy(buffer[used .. used + take], bytes[0..take]);
        used += take;
        if (take < bytes.len) break;
    }
    return allocator.dupe(u8, buffer[0..used]);
}

fn translateWholeResponse(
    allocator: Allocator,
    response: *const egress.ForwardedResponse,
    formats: *const gateway_protocol_bridge.FormatRegistry,
    upstream: Protocol,
    inbound: Protocol,
) anyerror!ForwardOutcome {
    var body = response.body;
    defer body.deinit();

    const read = try readAllBody(allocator, &body);
    const upstream_body = switch (read) {
        .complete => |bytes| bytes,
        .failure => |failure| return .{ .failure = failure },
    };
    const translated = formats.translateResponse(allocator, upstream, inbound, upstream_body) catch |err| {
        const message = try std.fmt.allocPrint(allocator, "response protocol translation failed: {s}", .{@errorName(err)});
        return .{ .failure = normalizedFailure(502, true, message) };
    };

    return .{ .response = .{
        .status = response.status,
        .content_type = response.content_type,
        .retry_after_ms = response.retry_after_ms,
        .body = try singleChunkStream(allocator, translated),
    } };
}

fn readAllBody(
    allocator: Allocator,
    body: *gateway_pipeline.ByteStream,
) anyerror!BodyReadOutcome {
    var collected: std.ArrayListUnmanaged(u8) = .empty;
    errdefer collected.deinit(allocator);

    while (true) {
        const chunk = body.next() catch |err| {
            const message = try std.fmt.allocPrint(allocator, "failed to read upstream response body: {s}", .{@errorName(err)});
            return .{ .failure = normalizedFailure(502, true, message) };
        };
        const bytes = chunk orelse break;
        if (bytes.len > max_non_stream_body_bytes - collected.items.len) {
            const message = try std.fmt.allocPrint(
                allocator,
                "upstream response body exceeds {d} bytes",
                .{max_non_stream_body_bytes},
            );
            return .{ .failure = normalizedFailure(502, false, message) };
        }
        try collected.appendSlice(allocator, bytes);
    }

    return .{ .complete = try collected.toOwnedSlice(allocator) };
}

const SingleChunkStream = struct {
    bytes: []const u8,
    emitted: bool = false,
    deinitialized: bool = false,

    pub fn next(self: *SingleChunkStream) anyerror!?[]const u8 {
        if (self.deinitialized or self.emitted) return null;
        self.emitted = true;
        return self.bytes;
    }

    /// 对复制出来的 `ByteStream` 句柄幂等；字节与状态归请求 arena 所有。
    pub fn deinit(self: *SingleChunkStream) void {
        if (self.deinitialized) return;
        self.deinitialized = true;
        self.emitted = true;
        self.bytes = &.{};
    }
};

fn singleChunkStream(allocator: Allocator, bytes: []const u8) Allocator.Error!gateway_pipeline.ByteStream {
    const state = try allocator.create(SingleChunkStream);
    state.* = .{ .bytes = bytes };
    return gateway_pipeline.ByteStream.from(SingleChunkStream, state);
}

fn normalizedFailure(status_code: u16, retryable: bool, message: []const u8) NormalizedError {
    return .{
        .code = .upstream_error,
        .status = status_code,
        .retryable = retryable,
        .channel_scoped = false,
        .message = message,
        .retry_after_ms = null,
    };
}

const __colocated_test_namespace = @This();

pub const test_forward_tests_pipeline = struct {
    const std_ct = std;
    const testing = std_ct.testing;
    const pipeline = __colocated_test_namespace;
    const bridge = gateway_protocol_bridge;
    const core = gateway_core;
    const pipeline_types = gateway_pipeline;

    const StubBody = struct {
        chunks: []const []const u8 = &.{},
        index: usize = 0,
        next_calls: usize = 0,
        yielded_bytes: usize = 0,
        deinit_calls: usize = 0,
        read_failure: ?anyerror = null,

        pub fn next(self: *StubBody) anyerror!?[]const u8 {
            self.next_calls += 1;
            if (self.read_failure) |err| return err;
            if (self.index == self.chunks.len) return null;
            const chunk = self.chunks[self.index];
            self.index += 1;
            self.yielded_bytes += chunk.len;
            return chunk;
        }

        pub fn deinit(self: *StubBody) void {
            self.deinit_calls += 1;
        }
    };

    const StubResponse = struct {
        status: u16,
        content_type: []const u8,
        retry_after_ms: ?u64 = null,
        chunks: []const []const u8,
        read_failure: ?anyerror = null,
    };

    const StubPlan = union(enum) {
        response: StubResponse,
        failure: anyerror,
    };

    const RecordingEgress = struct {
        plan: StubPlan,
        calls: usize = 0,
        alias: []const u8 = "",
        url: []const u8 = "",
        headers: []pipeline_types.Header = &.{},
        body: []const u8 = "",
        response_body: StubBody = .{},

        pub fn execute(
            self: *RecordingEgress,
            allocator: Allocator,
            alias: []const u8,
            url: []const u8,
            headers: []const pipeline_types.Header,
            body: []const u8,
            timeouts: *const core.Timeouts,
        ) anyerror!egress.ForwardedResponse {
            _ = timeouts;
            self.calls += 1;
            self.alias = try allocator.dupe(u8, alias);
            self.url = try allocator.dupe(u8, url);
            self.headers = try allocator.alloc(pipeline_types.Header, headers.len);
            for (headers, 0..) |header, index| {
                self.headers[index] = .{
                    .name = try allocator.dupe(u8, header.name),
                    .value = try allocator.dupe(u8, header.value),
                };
            }
            self.body = try allocator.dupe(u8, body);

            switch (self.plan) {
                .failure => |err| return err,
                .response => |response| {
                    self.response_body = .{
                        .chunks = response.chunks,
                        .read_failure = response.read_failure,
                    };
                    return .{
                        .status = response.status,
                        .content_type = response.content_type,
                        .retry_after_ms = response.retry_after_ms,
                        .body = pipeline_types.ByteStream.from(StubBody, &self.response_body),
                    };
                },
            }
        }
    };

    const IdentityCodec = struct {
        format_value: Protocol,

        pub fn format(self: *IdentityCodec) Protocol {
            return self.format_value;
        }

        pub fn decodeRequest(self: *IdentityCodec, allocator: Allocator, body: []const u8) anyerror!bridge.ir.LlmRequest {
            _ = self;
            const value = std_ct.json.parseFromSliceLeaky(std_ct.json.Value, allocator, body, .{}) catch return error.DecodeFailed;
            const model = switch (value) {
                .object => |object| if (object.get("model")) |field| switch (field) {
                    .string => |text| text,
                    else => return error.DecodeFailed,
                } else return error.DecodeFailed,
                else => return error.DecodeFailed,
            };
            return .{ .model = try allocator.dupe(u8, model), .extra = std_ct.json.ObjectMap.empty };
        }

        pub fn encodeRequest(self: *IdentityCodec, allocator: Allocator, request: *const bridge.ir.LlmRequest) anyerror![]const u8 {
            _ = self;
            var object: std_ct.json.ObjectMap = .empty;
            try object.put(allocator, "model", .{ .string = request.model });
            return std_ct.json.Stringify.valueAlloc(allocator, std_ct.json.Value{ .object = object }, .{});
        }

        pub fn decodeResponse(_: *IdentityCodec, _: Allocator, _: []const u8) anyerror!bridge.ir.LlmResponse {
            return error.Unsupported;
        }

        pub fn encodeResponse(_: *IdentityCodec, _: Allocator, _: *const bridge.ir.LlmResponse) anyerror![]const u8 {
            return error.Unsupported;
        }

        pub fn decodeEvent(_: *IdentityCodec, _: Allocator, _: []const u8) anyerror![]const bridge.ir.StreamEvent {
            return error.Unsupported;
        }

        pub fn streamEncoder(_: *IdentityCodec, _: Allocator) anyerror!bridge.StreamEncoder {
            return error.Unsupported;
        }
    };

    fn candidate(provider: []const u8, upstream_model: []const u8) pipeline_types.SelectedRoute {
        return .{
            .unit = .{
                .meta = .{ .key = "u1", .schema_version = 1, .logical_version = 1, .origin = "test", .updated_at = .epoch },
                .group = "g",
                .public_model = "public-model",
                .channel_key = "ch1",
                .key_index = 0,
                .upstream_model = upstream_model,
                .weight = 10,
                .status = 1,
            },
            .secret = "sk-test",
            .base_url = "https://upstream.example",
            .upstream_model = upstream_model,
            .provider_type = provider,
            .settings = .{},
        };
    }

    fn task(route: *const pipeline_types.SelectedRoute, body: []const u8) pipeline.ForwardTask {
        return .{
            .candidate = route,
            .path = "/v1/chat/completions",
            .headers = &.{},
            .body = body,
            .stream = false,
            .inbound = .openai,
        };
    }

    fn registryWithIdentityCodecs(
        allocator: Allocator,
        codecs: []IdentityCodec,
        formats: []const Protocol,
    ) Allocator.Error!bridge.FormatRegistry {
        var registry = bridge.FormatRegistry.init(allocator);
        errdefer registry.deinit();
        for (formats, 0..) |format, index| {
            codecs[index].format_value = format;
            try registry.register(bridge.FormatCodec.from(IdentityCodec, &codecs[index]));
        }
        return registry;
    }

    const HeaderMergeCase = struct {
        name: []const u8,
        extra_headers: []const Header,
        auth_header: Header,
        client_headers: []const Header,
        expected: []const Header,
    };

    test "请求头合并按覆盖、认证、客户端排序且同名首个胜出" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        const extra = [_]Header{
            .{ .name = "authorization", .value = "Bearer channel" },
            .{ .name = "X-Trace", .value = "first" },
            .{ .name = "x-trace", .value = "second" },
        };
        const client = [_]Header{
            .{ .name = "AUTHORIZATION", .value = "Bearer client" },
            .{ .name = "x-trace", .value = "client" },
            .{ .name = "X-Client", .value = "kept" },
            .{ .name = "x-client", .value = "dropped" },
        };
        const expected = [_]Header{
            .{ .name = "authorization", .value = "Bearer channel" },
            .{ .name = "X-Trace", .value = "first" },
            .{ .name = "X-Client", .value = "kept" },
        };
        const cases = [_]HeaderMergeCase{
            .{
                .name = "channel overrides auth and client",
                .extra_headers = &extra,
                .auth_header = .{ .name = "Authorization", .value = "Bearer adapter" },
                .client_headers = &client,
                .expected = &expected,
            },
            .{
                .name = "auth wins over client when no override exists",
                .extra_headers = &.{},
                .auth_header = .{ .name = "Authorization", .value = "Bearer adapter" },
                .client_headers = &.{.{ .name = "authorization", .value = "Bearer client" }},
                .expected = &.{.{ .name = "Authorization", .value = "Bearer adapter" }},
            },
            .{
                .name = "first client duplicate wins",
                .extra_headers = &.{},
                .auth_header = .{ .name = "X-Api-Key", .value = "secret" },
                .client_headers = &.{
                    .{ .name = "X-Mode", .value = "first" },
                    .{ .name = "x-mode", .value = "second" },
                },
                .expected = &.{
                    .{ .name = "X-Api-Key", .value = "secret" },
                    .{ .name = "X-Mode", .value = "first" },
                },
            },
        };

        for (cases) |case| {
            const prepared = adapter.PreparedRequest{
                .url = "https://upstream.example",
                .auth_header = case.auth_header,
                .extra_headers = case.extra_headers,
            };
            const merged = try pipeline.mergeHeaders(allocator, &prepared, case.client_headers);
            try testing.expectEqual(case.expected.len, merged.len);
            for (case.expected, merged) |wanted, actual| {
                try testing.expectEqualStrings(wanted.name, actual.name);
                try testing.expectEqualStrings(wanted.value, actual.value);
            }
        }
    }

    const ModelRewriteCase = struct {
        input: []const u8,
        upstream_model: []const u8,
        expected_model: ?[]const u8,
        unchanged: bool = false,
    };

    test "协议转换前重写 model 并保留请求字段" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const cases = [_]ModelRewriteCase{
            .{ .input = "{\"model\":\"public\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}", .upstream_model = "real", .expected_model = "real" },
            .{ .input = "{\"model\":\"real\",\"messages\":[]}", .upstream_model = "real", .expected_model = "real", .unchanged = true },
            .{ .input = "{\"model\":\"public\",\"messages\":[]}", .upstream_model = "", .expected_model = "public", .unchanged = true },
            .{ .input = "{\"input\":\"hi\"}", .upstream_model = "real", .expected_model = null, .unchanged = true },
            .{ .input = "{\"model\":7,\"input\":\"hi\"}", .upstream_model = "real", .expected_model = "real" },
        };

        for (cases) |case| {
            const outcome = try pipeline.rewriteUpstreamModel(allocator, case.input, case.upstream_model);
            const rewritten = switch (outcome) {
                .rewritten => |body| body,
                .failure => return error.TestExpectedRewrittenBody,
            };
            if (case.unchanged) {
                try testing.expectEqualStrings(case.input, rewritten);
                continue;
            }

            const value = try std_ct.json.parseFromSliceLeaky(std_ct.json.Value, allocator, rewritten, .{});
            const model = switch (value) {
                .object => |object| if (object.get("model")) |field| switch (field) {
                    .string => |text| text,
                    else => return error.TestExpectedStringModel,
                } else return error.TestExpectedModelField,
                else => return error.TestExpectedObject,
            };
            try testing.expectEqualStrings(case.expected_model.?, model);
        }

        const outcome = try pipeline.rewriteUpstreamModel(
            allocator,
            "{\"model\":\"public\",\"nested\":{\"keep\":[1,2]}}",
            "real",
        );
        const rewritten = switch (outcome) {
            .rewritten => |body| body,
            .failure => return error.TestExpectedRewrittenBody,
        };
        const value = try std_ct.json.parseFromSliceLeaky(std_ct.json.Value, allocator, rewritten, .{});
        const nested = switch (value) {
            .object => |object| object.get("nested").?,
            else => return error.TestExpectedObject,
        };
        const nested_json = try std_ct.json.Stringify.valueAlloc(allocator, nested, .{});
        try testing.expectEqualStrings("{\"keep\":[1,2]}", nested_json);
    }

    test "非法 JSON 在调用 egress 前返回 400" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var registry = bridge.FormatRegistry.init(allocator);
        defer registry.deinit();
        const timeouts = core.Timeouts.initial;

        for ([_][]const u8{ "not json", "", "{", "[]", "{\"model\":\"public\"} trailing" }) |body| {
            const route = candidate("openai", "real");
            const forward_task = task(&route, body);
            var stub = RecordingEgress{ .plan = .{ .response = .{
                .status = 200,
                .content_type = "application/json",
                .chunks = &.{"{}"},
            } } };
            const outcome = try pipeline.forwardOnce(
                allocator,
                &forward_task,
                egress.Egress.from(RecordingEgress, &stub),
                &registry,
                &timeouts,
            );
            try testing.expectEqual(@as(usize, 0), stub.calls);
            switch (outcome) {
                .failure => |failure| {
                    try testing.expectEqual(@as(u16, 400), failure.status);
                    try testing.expect(!failure.retryable);
                },
                .response => return error.TestExpectedFailure,
            }
        }
    }

    test "同协议非流式读取完整响应并返回单块字节流" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var registry = bridge.FormatRegistry.init(allocator);
        defer registry.deinit();
        const timeouts = core.Timeouts.initial;

        var route = candidate("openai", "gpt-4-0613");
        const override_name = try allocator.dupe(u8, "authorization");
        try route.settings.headers.put(allocator, override_name, .{ .string = "Bearer channel" });
        var forward_task = task(&route, "{\"model\":\"gpt-4\",\"messages\":[]}");
        forward_task.headers = &.{.{ .name = "X-Client", .value = "kept" }};

        var stub = RecordingEgress{ .plan = .{ .response = .{
            .status = 201,
            .content_type = "application/json",
            .retry_after_ms = 123,
            .chunks = &.{ "{\"id\":\"chatcmpl-1\",", "\"choices\":[]}" },
        } } };
        const outcome = try pipeline.forwardOnce(
            allocator,
            &forward_task,
            egress.Egress.from(RecordingEgress, &stub),
            &registry,
            &timeouts,
        );

        try testing.expectEqual(@as(usize, 1), stub.calls);
        try testing.expectEqualStrings("public-model", stub.alias);
        try testing.expectEqualStrings("https://upstream.example/v1/chat/completions", stub.url);
        const sent = try std_ct.json.parseFromSliceLeaky(std_ct.json.Value, allocator, stub.body, .{});
        const sent_model = switch (sent) {
            .object => |object| if (object.get("model")) |field| switch (field) {
                .string => |text| text,
                else => return error.TestExpectedStringModel,
            } else return error.TestExpectedModelField,
            else => return error.TestExpectedObject,
        };
        try testing.expectEqualStrings("gpt-4-0613", sent_model);
        try testing.expectEqualStrings("Bearer channel", stub.headers[0].value);
        try testing.expectEqualStrings("X-Client", stub.headers[1].name);
        try testing.expectEqual(@as(usize, 1), stub.response_body.deinit_calls);

        const response = switch (outcome) {
            .response => |response| response,
            .failure => return error.TestExpectedResponse,
        };
        try testing.expectEqual(@as(u16, 201), response.status);
        try testing.expectEqualStrings("application/json", response.content_type);
        try testing.expectEqual(@as(?u64, 123), response.retry_after_ms);
        const first = (try response.body.next()).?;
        try testing.expectEqualStrings("{\"id\":\"chatcmpl-1\",\"choices\":[]}", first);
        try testing.expect((try response.body.next()) == null);
        response.body.deinit();
        response.body.deinit();
        try testing.expect((try response.body.next()) == null);
    }

    const FailureCase = struct {
        status: u16,
        retry_after_ms: ?u64 = null,
        expected_status: u16,
        code: core.ErrorCode,
        retryable: bool,
        channel_scoped: bool = false,
    };

    test "非 2xx 读取最多 2048 字节预览并按状态分类" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var registry = bridge.FormatRegistry.init(allocator);
        defer registry.deinit();
        const timeouts = core.Timeouts.initial;
        const chunk = try allocator.alloc(u8, 1024);
        @memset(chunk, 'x');
        const chunks = [_][]const u8{ chunk, chunk, chunk };
        const cases = [_]FailureCase{
            .{ .status = 401, .expected_status = 401, .code = .invalid_api_key, .retryable = false, .channel_scoped = true },
            .{ .status = 400, .expected_status = 400, .code = .upstream_error, .retryable = false },
            .{ .status = 408, .expected_status = 408, .code = .upstream_error, .retryable = true },
            .{ .status = 429, .retry_after_ms = 9_000, .expected_status = 429, .code = .rate_limited, .retryable = true },
            .{ .status = 503, .expected_status = 503, .code = .upstream_error, .retryable = true },
            .{ .status = 302, .expected_status = 502, .code = .upstream_error, .retryable = false },
        };

        for (cases) |case| {
            const route = candidate("openai", "real");
            const forward_task = task(&route, "{\"model\":\"public\"}");
            var stub = RecordingEgress{ .plan = .{ .response = .{
                .status = case.status,
                .content_type = "text/plain",
                .retry_after_ms = case.retry_after_ms,
                .chunks = &chunks,
            } } };
            const outcome = try pipeline.forwardOnce(
                allocator,
                &forward_task,
                egress.Egress.from(RecordingEgress, &stub),
                &registry,
                &timeouts,
            );
            try testing.expectEqual(@as(usize, 2), stub.response_body.next_calls);
            try testing.expectEqual(pipeline.error_preview_limit, stub.response_body.yielded_bytes);
            try testing.expectEqual(@as(usize, 1), stub.response_body.deinit_calls);
            const failure = switch (outcome) {
                .failure => |failure| failure,
                .response => return error.TestExpectedFailure,
            };
            try testing.expectEqual(case.expected_status, failure.status);
            try testing.expectEqual(case.code, failure.code);
            try testing.expectEqual(case.retryable, failure.retryable);
            try testing.expectEqual(case.channel_scoped, failure.channel_scoped);
            try testing.expectEqual(if (case.status == 429) case.retry_after_ms else null, failure.retry_after_ms);
            try testing.expectEqual(@as(usize, 200), failure.message.len);
        }
    }

    test "同协议流式直接透传上游 body" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var registry = bridge.FormatRegistry.init(allocator);
        defer registry.deinit();
        const timeouts = core.Timeouts.initial;
        const route = candidate("openai", "real");
        var forward_task = task(&route, "{\"model\":\"public\",\"stream\":true}");
        forward_task.stream = true;
        var stub = RecordingEgress{ .plan = .{ .response = .{
            .status = 200,
            .content_type = "text/event-stream",
            .chunks = &.{ "data: one\n\n", "data: [DONE]\n\n" },
        } } };

        const outcome = try pipeline.forwardOnce(
            allocator,
            &forward_task,
            egress.Egress.from(RecordingEgress, &stub),
            &registry,
            &timeouts,
        );
        try testing.expectEqual(@as(usize, 0), stub.response_body.deinit_calls);
        const response = switch (outcome) {
            .response => |response| response,
            .failure => return error.TestExpectedResponse,
        };
        try testing.expectEqualStrings("data: one\n\n", (try response.body.next()).?);
        try testing.expectEqualStrings("data: [DONE]\n\n", (try response.body.next()).?);
        try testing.expect((try response.body.next()) == null);
        response.body.deinit();
        try testing.expectEqual(@as(usize, 1), stub.response_body.deinit_calls);
    }

    const CrossProtocolStreamCase = struct {
        inbound: pipeline_types.ProtocolKind,
        provider: []const u8,
    };

    test "跨协议流式明确拒绝并关闭上游 body" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const timeouts = core.Timeouts.initial;
        const cases = [_]CrossProtocolStreamCase{
            .{ .inbound = .openai, .provider = "claude" },
            .{ .inbound = .anthropic, .provider = "gemini" },
            .{ .inbound = .openai, .provider = "openai-resp" },
        };

        for (cases) |case| {
            var codecs: [2]IdentityCodec = undefined;
            var registry = try registryWithIdentityCodecs(
                allocator,
                &codecs,
                &.{ Protocol.fromKind(case.inbound), Protocol.fromProviderType(case.provider) },
            );
            defer registry.deinit();
            const route = candidate(case.provider, "real");
            var forward_task = task(&route, "{\"model\":\"public\",\"stream\":true}");
            forward_task.inbound = case.inbound;
            forward_task.stream = true;
            var stub = RecordingEgress{ .plan = .{ .response = .{
                .status = 200,
                .content_type = "text/event-stream",
                .chunks = &.{"data: upstream\n\n"},
            } } };

            const outcome = try pipeline.forwardOnce(
                allocator,
                &forward_task,
                egress.Egress.from(RecordingEgress, &stub),
                &registry,
                &timeouts,
            );
            try testing.expectEqual(@as(usize, 1), stub.calls);
            try testing.expectEqual(@as(usize, 1), stub.response_body.deinit_calls);
            const failure = switch (outcome) {
                .failure => |failure| failure,
                .response => return error.TestExpectedFailure,
            };
            try testing.expectEqual(@as(u16, 502), failure.status);
            try testing.expect(!failure.retryable);
            try testing.expect(std_ct.mem.indexOf(u8, failure.message, "not implemented") != null);
        }
    }

    test "非流式响应超过上限时返回失败并关闭 body" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var registry = bridge.FormatRegistry.init(allocator);
        defer registry.deinit();
        const timeouts = core.Timeouts.initial;
        const oversized = try allocator.alloc(u8, pipeline.max_non_stream_body_bytes + 1);
        @memset(oversized, 'x');
        const route = candidate("openai", "real");
        const forward_task = task(&route, "{\"model\":\"public\"}");
        var stub = RecordingEgress{ .plan = .{ .response = .{
            .status = 200,
            .content_type = "application/octet-stream",
            .chunks = &.{oversized},
        } } };

        const outcome = try pipeline.forwardOnce(
            allocator,
            &forward_task,
            egress.Egress.from(RecordingEgress, &stub),
            &registry,
            &timeouts,
        );
        try testing.expectEqual(@as(usize, 1), stub.response_body.deinit_calls);
        const failure = switch (outcome) {
            .failure => |failure| failure,
            .response => return error.TestExpectedFailure,
        };
        try testing.expectEqual(@as(u16, 502), failure.status);
        try testing.expect(!failure.retryable);
        try testing.expect(std_ct.mem.indexOf(u8, failure.message, "exceeds") != null);
    }

    test "单块字节流重复 deinit 安全且只发出一次" {
        var arena = std_ct.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const stream = try pipeline.singleChunkStream(allocator, "one chunk");
        try testing.expectEqualStrings("one chunk", (try stream.next()).?);
        try testing.expect((try stream.next()) == null);
        stream.deinit();
        stream.deinit();
        try testing.expect((try stream.next()) == null);
    }
};
