//! 阶段接口、三态结果以及完整的阶段错误表。

const gateway_core = @import("gateway_core");
const ctx = @import("ctx.zig");

const UpstreamStatus = struct { code: u16, body_preview: []const u8 };

pub const UpstreamError = union(enum) {
    timeout,
    connect: []const u8,
    status: UpstreamStatus,
    ssrf,
    body: []const u8,
};

const QuotaShortfall = struct { remaining: i64, required: i64 };
const MissingRoute = struct { group: []const u8, model: []const u8 };
const UnavailableRoute = struct { group: []const u8, model: []const u8, retry_after_ms: u64 };

pub const StageError = union(enum) {
    unauthenticated: []const u8,
    quota_exhausted: QuotaShortfall,
    forbidden: []const u8,
    no_route: MissingRoute,
    unavailable: UnavailableRoute,
    rate_limited,
    not_ready,
    payload_too_large,
    upstream: UpstreamError,
    normalized: gateway_core.NormalizedError,
    internal: []const u8,
};

pub const StageOutcome = union(enum) {
    proceed,
    short_circuit: ctx.Response,
    stream: ctx.PipeStream,
};

/// 同时承载阶段载荷与领域错误：内存分配和 I/O
/// 失败仍由错误联合承载；领域拒绝仍作为数据返回。
pub const StageRunOutcome = union(enum) {
    outcome: StageOutcome,
    failure: StageError,
};

/// 为 `T` 生成 `Stage` 的函数表适配器：`T` 须提供 `name()` 与 `handle(*RequestCtx)`。
/// 每个阶段实现生成的回调都不同，因此按类型参数生成结构体，而不是共享一个具名单例。
fn StageImpl(comptime T: type) type {
    return struct {
        fn name(context: *anyopaque) []const u8 {
            const self: *T = @ptrCast(@alignCast(context));
            return self.name();
        }
        fn handle(context: *anyopaque, request: *ctx.RequestCtx) anyerror!StageRunOutcome {
            const self: *T = @ptrCast(@alignCast(context));
            return self.handle(request);
        }
    };
}

/// 类型擦除的同步阶段。每个工作线程处理一个阻塞连接，
/// 因此阶段接口是直接的 vtable 调用，阶段顺序与背压语义保持不变。
pub const Stage = struct {
    context: *anyopaque,
    vtable: *const Vtable,

    pub const Vtable = struct {
        name: *const fn (context: *anyopaque) []const u8,
        handle: *const fn (context: *anyopaque, request: *ctx.RequestCtx) anyerror!StageRunOutcome,
    };

    pub fn name(self: Stage) []const u8 {
        return self.vtable.name(self.context);
    }

    pub fn handle(self: Stage, request: *ctx.RequestCtx) anyerror!StageRunOutcome {
        return self.vtable.handle(self.context, request);
    }

    pub fn from(comptime T: type, instance: *T) Stage {
        const Impl = StageImpl(T);
        return .{ .context = instance, .vtable = &.{ .name = Impl.name, .handle = Impl.handle } };
    }
};
