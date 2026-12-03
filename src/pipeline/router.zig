//! 与传输层无关的路由集成，以及 OpenAI 风格的阶段错误。

const std = @import("std");
const ctx = @import("ctx.zig");
const stage = @import("stage.zig");
const pipeline_mod = @import("pipeline.zig");

const Allocator = std.mem.Allocator;

pub const Router = struct {
    pipeline: *pipeline_mod.Pipeline,
    /// 受信代理链；决定是否采信 `x-forwarded-for`。默认不信任任何代理。
    trusted_proxies: ctx.TrustedProxies = .none,

    pub fn dispatch(
        self: *Router,
        allocator: Allocator,
        method: []const u8,
        path: []const u8,
        headers: []const ctx.Header,
        body: []const u8,
        client_ip: []const u8,
    ) anyerror!ctx.Response {
        if (!dataPlaneGuard(path)) return plainText(404, "not found");
        if (std.mem.eql(u8, path, "/healthz")) {
            return .{ .body = .{ .bytes = "{\"status\":\"ok\"}" } };
        }

        const request = try ctx.RequestCtx.fromPartsTrusted(
            allocator,
            method,
            path,
            headers,
            body,
            client_ip,
            self.trusted_proxies,
        );

        const result = self.pipeline.run(request) catch |err| {
            return errorToResponse(allocator, .{ .internal = @errorName(err) });
        };

        return switch (result) {
            .response => |response| response,
            .failure => |stage_error| try errorToResponse(allocator, stage_error),
        };
    }
};

pub fn buildRouter(pipeline: *pipeline_mod.Pipeline) Router {
    return .{ .pipeline = pipeline };
}

/// 只有数据面范围进入准入。未知管理路径必须保持普通 404，
/// 不能变成 token 闸门返回的误导性 401。
pub fn dataPlaneGuard(path: []const u8) bool {
    return std.mem.eql(u8, path, "/healthz") or
        std.mem.eql(u8, path, "/v1") or
        std.mem.startsWith(u8, path, "/v1/") or
        std.mem.startsWith(u8, path, "/v1beta");
}

const ErrorParts = struct {
    status: u16,
    code: []const u8,
    message: []const u8,
    retry_after_secs: ?u64 = null,
};

fn unavailableParts(
    allocator: Allocator,
    group: []const u8,
    model: []const u8,
    retry_after_ms: u64,
) Allocator.Error!ErrorParts {
    if (retry_after_ms > 0) return .{
        .status = 504,
        .code = "all_candidates_unavailable",
        .message = try std.fmt.allocPrint(
            allocator,
            "all candidates cooling for {s}/{s}; retry after {d}ms",
            .{ group, model, retry_after_ms },
        ),
        .retry_after_secs = (retry_after_ms + 999) / 1000,
    };
    return .{
        .status = 503,
        .code = "all_candidates_unavailable",
        .message = try std.fmt.allocPrint(
            allocator,
            "no available candidate for {s}/{s}; not cooling",
            .{ group, model },
        ),
    };
}

fn upstreamMessage(allocator: Allocator, upstream: stage.UpstreamError) Allocator.Error![]const u8 {
    return switch (upstream) {
        .timeout => allocator.dupe(u8, "connect timeout"),
        .connect => |message| std.fmt.allocPrint(allocator, "connect failed: {s}", .{message}),
        .status => |status| std.fmt.allocPrint(
            allocator,
            "upstream status {d}: {s}",
            .{ status.code, status.body_preview },
        ),
        .ssrf => allocator.dupe(u8, "ssrf detected"),
        .body => |message| std.fmt.allocPrint(allocator, "body read error: {s}", .{message}),
    };
}

fn errorParts(allocator: Allocator, stage_error: stage.StageError) Allocator.Error!ErrorParts {
    return switch (stage_error) {
        .unauthenticated => |message| .{
            .status = 401,
            .code = "unauthenticated",
            .message = message,
        },
        .quota_exhausted => |quota| .{
            .status = 402,
            .code = "quota_exhausted",
            .message = try std.fmt.allocPrint(
                allocator,
                "remaining={d} required={d}",
                .{ quota.remaining, quota.required },
            ),
        },
        .forbidden => |message| .{
            .status = 403,
            .code = "forbidden",
            .message = message,
        },
        .no_route => |route| .{
            .status = 404,
            .code = "no_route",
            .message = try std.fmt.allocPrint(
                allocator,
                "model not configured for {s}/{s}",
                .{ route.group, route.model },
            ),
        },
        .unavailable => |unavailable| try unavailableParts(
            allocator,
            unavailable.group,
            unavailable.model,
            unavailable.retry_after_ms,
        ),
        .rate_limited => .{
            .status = 429,
            .code = "rate_limited",
            .message = "all candidates rate limited",
        },
        .not_ready => .{
            .status = 503,
            .code = "service_not_ready",
            .message = "gateway not ready",
        },
        .payload_too_large => .{
            .status = 413,
            .code = "payload_too_large",
            .message = "request body too large",
        },
        .upstream => |upstream| .{
            .status = 502,
            .code = "upstream_error",
            .message = try upstreamMessage(allocator, upstream),
        },
        .normalized => |failure| .{
            .status = failure.status,
            .code = failure.code.text(),
            .message = failure.message,
            .retry_after_secs = if (failure.retry_after_ms) |ms| (ms + 999) / 1000 else null,
        },
        .internal => .{
            .status = 500,
            .code = "internal",
            .message = "internal error",
        },
    };
}

const StageErrorEnvelope = struct {
    @"error": struct {
        code: []const u8,
        message: []const u8,
    },
};

pub fn errorToResponse(allocator: Allocator, stage_error: stage.StageError) Allocator.Error!ctx.Response {
    const parts = try errorParts(allocator, stage_error);
    const body = try std.json.Stringify.valueAlloc(allocator, StageErrorEnvelope{
        .@"error" = .{ .code = parts.code, .message = parts.message },
    }, .{});

    const count: usize = if (parts.retry_after_secs == null) 1 else 2;
    const headers = try allocator.alloc(ctx.Header, count);
    headers[0] = .{ .name = "content-type", .value = "application/json" };
    if (parts.retry_after_secs) |seconds| {
        headers[1] = .{
            .name = "retry-after",
            .value = try std.fmt.allocPrint(allocator, "{d}", .{seconds}),
        };
    }

    return .{
        .status = parts.status,
        .headers = headers,
        .body = .{ .bytes = body },
    };
}

fn plainText(status: u16, message: []const u8) ctx.Response {
    return .{
        .status = status,
        .headers = &.{.{ .name = "content-type", .value = "text/plain; charset=utf-8" }},
        .body = .{ .bytes = message },
    };
}

const __colocated_test_namespace = @This();

// ---- 同文件测试，来源于 gate/tests/gate.zig ----
const test_gate_tests_gate = struct {
    const std_ct = @import("std");

    // `StageError.RateLimited` → HTTP 429 映射（router 已实现；这里钉住契约：并发槽
    // 耗尽复用该变体，绝不能静默退化成 500）。
    test "StageError.rate_limited 映射为 429" {
        const gpa = std_ct.testing.allocator;
        const response = try errorToResponse(gpa, .rate_limited);
        defer {
            gpa.free(response.headers);
            gpa.free(response.body.bytes);
        }
        try std_ct.testing.expectEqual(@as(u16, 429), response.status);
    }
};
test {
    std.testing.refAllDecls(test_gate_tests_gate);
}

// ---- 同文件测试，来源于 pipeline/tests/pipeline.zig ----
const test_pipeline_tests_pipeline = struct {
    // 行为测试：覆盖有序阶段、路由归属信息、请求元数据抽取以及
    // 路由错误映射。测试使用真实的阶段 vtable 与响应流。

    const std_ct = @import("std");

    const gateway_core = @import("gateway_core");

    const gateway_pipeline = @import("root.zig");

    fn request(gpa: std_ct.mem.Allocator, path: []const u8) !gateway_pipeline.RequestCtx {
        return gateway_pipeline.RequestCtx.fromParts(
            gpa,
            "POST",
            path,
            &.{},
            "",
            "127.0.0.1",
        );
    }

    const Behavior = union(enum) {
        proceed,
        short_circuit: u16,
        stream,
    };

    const SpyStage = struct {
        stage_name: []const u8,
        behavior: Behavior,
        calls: *std_ct.atomic.Value(u32),

        pub fn name(self: *SpyStage) []const u8 {
            return self.stage_name;
        }

        pub fn handle(self: *SpyStage, _: *gateway_pipeline.RequestCtx) !gateway_pipeline.StageRunOutcome {
            _ = self.calls.fetchAdd(1, .monotonic);
            return switch (self.behavior) {
                .proceed => .{ .outcome = .proceed },
                .short_circuit => |status| .{ .outcome = .{ .short_circuit = .{ .status = status } } },
                .stream => .{ .outcome = .{ .stream = gateway_pipeline.PipeStream.initSse(gateway_pipeline.ByteStream.empty()) } },
            };
        }
    };

    const AttributionStreamStage = struct {
        pub fn name(_: *AttributionStreamStage) []const u8 {
            return "attribution-stream";
        }

        pub fn handle(_: *AttributionStreamStage, ctx_ct: *gateway_pipeline.RequestCtx) !gateway_pipeline.StageRunOutcome {
            const a = ctx_ct.allocator;
            ctx_ct.route = .{
                .unit = .{
                    .meta = .{
                        .key = try a.dupe(u8, "u1"),
                        .schema_version = 1,
                        .logical_version = 1,
                        .origin = try a.dupe(u8, "test"),
                        .updated_at = .epoch,
                    },
                    .group = try a.dupe(u8, "g"),
                    .public_model = try a.dupe(u8, "m"),
                    .channel_key = try a.dupe(u8, "ch-uuid"),
                    .key_index = 0,
                    .upstream_model = try a.dupe(u8, "m"),
                    .weight = 10,
                    .status = 1,
                },
                .secret = try a.dupe(u8, "s"),
                .base_url = try a.dupe(u8, "https://u"),
                .upstream_model = try a.dupe(u8, "m"),
                .provider_type = try a.dupe(u8, "openai"),
                .settings = .{},
            };
            ctx_ct.selected_channel_key = "ch-uuid";
            ctx_ct.selected_channel_name = "Channel A";
            ctx_ct.requested_model = "m";
            return .{ .outcome = .{ .stream = gateway_pipeline.PipeStream.initSse(gateway_pipeline.ByteStream.empty()) } };
        }
    };

    const ErrStage = struct {
        pub fn name(_: *ErrStage) []const u8 {
            return "err";
        }
        pub fn handle(_: *ErrStage, _: *gateway_pipeline.RequestCtx) !gateway_pipeline.StageRunOutcome {
            return .{ .failure = .{ .unauthenticated = "bad key" } };
        }
    };

    // 代表性错误保留状态码、错误码以及 group/model 上下文。
    test "errorToResponse 映射状态码和错误上下文" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const gpa = arena.allocator();
        const quota = try gateway_pipeline.errorToResponse(gpa, .{
            .quota_exhausted = .{ .remaining = 0, .required = 10 },
        });
        try std_ct.testing.expectEqual(@as(u16, 402), quota.status);

        const no_route = try gateway_pipeline.errorToResponse(gpa, .{
            .no_route = .{ .group = "g", .model = "m" },
        });
        try std_ct.testing.expectEqual(@as(u16, 404), no_route.status);
        const parsed = try std_ct.json.parseFromSlice(std_ct.json.Value, gpa, no_route.body.bytes, .{});
        defer parsed.deinit();
        try std_ct.testing.expectEqualStrings("no_route", parsed.value.object.get("error").?.object.get("code").?.string);
        try std_ct.testing.expect(std_ct.mem.indexOf(u8, parsed.value.object.get("error").?.object.get("message").?.string, "for g/m") != null);

        const unauthenticated = try gateway_pipeline.errorToResponse(gpa, .{
            .unauthenticated = "no key",
        });
        try std_ct.testing.expectEqual(@as(u16, 401), unauthenticated.status);
    }

    // 冷却中返回 504 和 Retry-After；未冷却时返回 503，且不包含该响应头。
    test "unavailable 冷却中返回 504 和 Retry-After" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const gpa = arena.allocator();
        const response = try gateway_pipeline.errorToResponse(gpa, .{
            .unavailable = .{ .group = "g", .model = "m", .retry_after_ms = 8_000 },
        });
        try std_ct.testing.expectEqual(@as(u16, 504), response.status);
        try std_ct.testing.expectEqualStrings("8", response.header("retry-after").?);
    }

    test "unavailable 未冷却时返回 503 且无 Retry-After" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const gpa = arena.allocator();
        const response = try gateway_pipeline.errorToResponse(gpa, .{
            .unavailable = .{ .group = "g", .model = "m", .retry_after_ms = 0 },
        });
        try std_ct.testing.expectEqual(@as(u16, 503), response.status);
        try std_ct.testing.expect(response.header("retry-after") == null);
    }

    /// Retry-After 秒数取整的表驱动用例。
    const RetryAfterCase = struct { ms: u64, expected: []const u8 };

    // Retry-After 将冷却毫秒数向上取整为秒，不足一秒的部分也会进位。
    test "Retry-After 将 retry_after_ms 向上取整为秒" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const gpa = arena.allocator();
        const cases = [_]RetryAfterCase{
            .{ .ms = 1_000, .expected = "1" },
            .{ .ms = 1_999, .expected = "2" },
            .{ .ms = 8_000, .expected = "8" },
            .{ .ms = 8_500, .expected = "9" },
        };
        for (cases) |case| {
            const response = try gateway_pipeline.errorToResponse(gpa, .{
                .unavailable = .{ .group = "g", .model = "m", .retry_after_ms = case.ms },
            });
            try std_ct.testing.expectEqualStrings(case.expected, response.header("retry-after").?);
        }
    }
};
test {
    std.testing.refAllDecls(test_pipeline_tests_pipeline);
}
