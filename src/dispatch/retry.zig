//! 故障转移状态与完整的 select→attempt→report→exclude 重试循环。

const std = @import("std");
const candidate_mod = @import("candidate.zig");
const dispatcher = @import("dispatcher.zig");
const health = @import("health.zig");

const Allocator = std.mem.Allocator;
const Candidate = candidate_mod.Candidate;
const DispatchError = dispatcher.DispatchError;
pub const RetryPolicy = gateway_core.dispatch.RetryPolicy;
const gateway_core = @import("gateway_core");

fn TimeControlImpl(comptime T: type) type {
    return struct {
        fn sleep(context: *anyopaque, io: std.Io, ms: u64) anyerror!void {
            const self: *T = @ptrCast(@alignCast(context));
            return self.sleepMs(io, ms);
        }
    };
}

pub const TimeControl = struct {
    context: *anyopaque,
    sleep_fn: *const fn (context: *anyopaque, io: std.Io, ms: u64) anyerror!void,

    pub fn sleepMs(self: TimeControl, io: std.Io, ms: u64) anyerror!void {
        if (ms != 0) try self.sleep_fn(self.context, io, ms);
    }

    pub fn from(comptime T: type, instance: *T) TimeControl {
        const Impl = TimeControlImpl(T);
        return .{ .context = instance, .sleep_fn = Impl.sleep };
    }
};

pub const RealTimeControl = struct {
    pub fn sleepMs(_: *RealTimeControl, io: std.Io, ms: u64) !void {
        const duration_ms: i64 = @intCast(@min(ms, std.math.maxInt(i64)));
        try std.Io.sleep(io, .fromMilliseconds(duration_ms), .awake);
    }

    pub fn control(self: *RealTimeControl) TimeControl {
        return TimeControl.from(RealTimeControl, self);
    }
};

pub const FakeTimeControl = struct {
    cooled_ms: std.atomic.Value(u64) = .init(0),

    pub fn sleepMs(self: *FakeTimeControl, _: std.Io, ms: u64) !void {
        _ = self.cooled_ms.fetchAdd(ms, .seq_cst);
    }

    pub fn control(self: *FakeTimeControl) TimeControl {
        return TimeControl.from(FakeTimeControl, self);
    }
};

pub const AttemptOutcome = union(enum) {
    done: struct { status: u16, latency_ms: u32 },
    retryable: struct { class: health.FailureClass, latency_ms: ?u32 },
    fatal: struct { class: health.FailureClass, latency_ms: ?u32 },
    fatal_but_switchable: struct { class: health.FailureClass, latency_ms: ?u32 },
    throttled: struct { latency_ms: u32, retry_after_ms: ?u64 },
    window_overflow,

    pub fn latencyMs(self: AttemptOutcome) ?u32 {
        return switch (self) {
            .done => |done| done.latency_ms,
            .throttled => |throttled| throttled.latency_ms,
            .retryable => |outcome| outcome.latency_ms,
            .fatal => |outcome| outcome.latency_ms,
            .fatal_but_switchable => |outcome| outcome.latency_ms,
            .window_overflow => null,
        };
    }

    pub fn retryAfterMs(self: AttemptOutcome) ?u64 {
        return switch (self) {
            .throttled => |throttled| throttled.retry_after_ms,
            else => null,
        };
    }

    pub fn asHealthOutcome(self: AttemptOutcome) health.HealthOutcome {
        return switch (self) {
            .done => |done| .{ .value = done.status },
            .retryable => |outcome| .{ .failure = outcome.class },
            .fatal => |outcome| .{ .failure = outcome.class },
            .fatal_but_switchable => |outcome| .{ .failure = outcome.class },
            .throttled => .{ .value = 429 },
            .window_overflow => .{ .value = 400 },
        };
    }
};

pub const ModelRetryPolicies = struct {
    fallback_policy: RetryPolicy,
    per_model: std.StringHashMapUnmanaged(RetryPolicy) = .empty,

    pub fn init(fallback_policy: RetryPolicy) ModelRetryPolicies {
        return .{ .fallback_policy = fallback_policy };
    }

    pub fn deinit(self: *ModelRetryPolicies, allocator: Allocator) void {
        var iterator = self.per_model.iterator();
        while (iterator.next()) |entry| allocator.free(entry.key_ptr.*);
        self.per_model.deinit(allocator);
    }

    pub fn put(self: *ModelRetryPolicies, allocator: Allocator, model: []const u8, policy: RetryPolicy) Allocator.Error!void {
        const key = try allocator.dupe(u8, model);
        errdefer allocator.free(key);
        const result = try self.per_model.getOrPut(allocator, key);
        if (result.found_existing) allocator.free(key);
        result.value_ptr.* = policy;
    }

    pub fn policyFor(self: *const ModelRetryPolicies, model: []const u8) RetryPolicy {
        return self.per_model.get(model) orelse self.fallback_policy;
    }
};

pub const Attempt = struct {
    candidate: Candidate,
    attempt_no: u32,
};

pub const Failover = struct {
    allocator: Allocator,
    policy: RetryPolicy,
    tried: std.ArrayListUnmanaged([]const u8) = .empty,
    attempts: u32 = 0,
    min_context: ?u64,

    pub fn init(allocator: Allocator, policy: RetryPolicy, min_context: ?u64) Failover {
        return .{ .allocator = allocator, .policy = policy, .min_context = min_context };
    }

    pub fn deinit(self: *Failover) void {
        for (self.tried.items) |key| self.allocator.free(key);
        self.tried.deinit(self.allocator);
    }

    pub fn exclude(self: *const Failover) []const []const u8 {
        return self.tried.items;
    }

    pub fn minContext(self: *const Failover) ?u64 {
        return self.min_context;
    }

    pub fn raiseFloor(self: *Failover, overflowed_window: u64) void {
        const next = overflowed_window +| 1;
        self.min_context = if (self.min_context) |current| @max(current, next) else next;
    }

    pub fn nextAttempt(self: *Failover) ?u32 {
        if (self.attempts >= self.policy.max_attempts) return null;
        self.attempts += 1;
        return self.attempts;
    }

    pub fn markTried(self: *Failover, key: []const u8) Allocator.Error!void {
        for (self.tried.items) |existing| if (std.mem.eql(u8, existing, key)) return;
        const owned = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned);
        try self.tried.append(self.allocator, owned);
    }

    pub fn resetTried(self: *Failover) void {
        for (self.tried.items) |key| self.allocator.free(key);
        self.tried.clearRetainingCapacity();
    }

    pub fn isExhausted(self: *const Failover) bool {
        return self.attempts >= self.policy.max_attempts;
    }
};

const SelectFnDispatcherImpl = struct {
    fn call(
        context: *anyopaque,
        allocator: Allocator,
        group: []const u8,
        model: []const u8,
        exclude: []const []const u8,
        sticky: ?[]const u8,
        min_context: ?u64,
    ) anyerror!dispatcher.SelectionOutcome {
        const self: *dispatcher.Dispatcher = @ptrCast(@alignCast(context));
        return self.select(allocator, group, model, exclude, sticky, min_context);
    }
};

pub const SelectFn = struct {
    context: *anyopaque,
    call_fn: *const fn (
        context: *anyopaque,
        allocator: Allocator,
        group: []const u8,
        model: []const u8,
        exclude: []const []const u8,
        sticky: ?[]const u8,
        min_context: ?u64,
    ) anyerror!dispatcher.SelectionOutcome,

    pub fn call(
        self: SelectFn,
        allocator: Allocator,
        group: []const u8,
        model: []const u8,
        exclude: []const []const u8,
        sticky: ?[]const u8,
        min_context: ?u64,
    ) anyerror!dispatcher.SelectionOutcome {
        return self.call_fn(self.context, allocator, group, model, exclude, sticky, min_context);
    }

    pub fn fromDispatch(instance: *dispatcher.Dispatcher) SelectFn {
        return .{ .context = instance, .call_fn = SelectFnDispatcherImpl.call };
    }
};

pub const AttemptFn = struct {
    context: *anyopaque,
    call_fn: *const fn (context: *anyopaque, candidate: *const Candidate) anyerror!AttemptOutcome,

    pub fn call(self: AttemptFn, candidate: *const Candidate) anyerror!AttemptOutcome {
        return self.call_fn(self.context, candidate);
    }
};

const ReportFnDispatcherImpl = struct {
    fn call(context: *anyopaque, unit_key: []const u8, report: health.AttemptReport) void {
        const self: *dispatcher.Dispatcher = @ptrCast(@alignCast(context));
        self.report(unit_key, report);
    }
};

pub const ReportFn = struct {
    context: *anyopaque,
    call_fn: *const fn (context: *anyopaque, unit_key: []const u8, report: health.AttemptReport) void,

    pub fn call(self: ReportFn, unit_key: []const u8, report: health.AttemptReport) void {
        self.call_fn(self.context, unit_key, report);
    }

    pub fn fromDispatch(instance: *dispatcher.Dispatcher) ReportFn {
        return .{ .context = instance, .call_fn = ReportFnDispatcherImpl.call };
    }
};

pub const AttemptSummary = struct { attempt: Attempt, outcome: AttemptOutcome };
pub const RetryRunOutcome = union(enum) { value: AttemptSummary, failure: DispatchError };

const RetryBudget = struct {
    total_ms: u64,
    consumed_ms: u64 = 0,

    fn canWait(self: *const RetryBudget, wait_ms: u64) bool {
        return wait_ms > 0 and self.total_ms > 0 and self.consumed_ms + wait_ms <= self.total_ms;
    }
    fn consume(self: *RetryBudget, ms: u64) void {
        self.consumed_ms +|= ms;
    }
    fn exceeded(self: *const RetryBudget) bool {
        return self.total_ms > 0 and self.consumed_ms > self.total_ms;
    }
};

pub fn runRetryLoop(
    allocator: Allocator,
    io: std.Io,
    group: []const u8,
    model: []const u8,
    policy: RetryPolicy,
    sticky_channel_key: ?[]const u8,
    min_context: ?u64,
    select: SelectFn,
    attempt_fn: AttemptFn,
    report: ReportFn,
    time: TimeControl,
) anyerror!RetryRunOutcome {
    var failover = Failover.init(allocator, policy, min_context);
    defer failover.deinit();
    var last_switchable: ?AttemptSummary = null;
    // 暂存候选是深拷贝，任何未移交的都在退出时释放：覆盖、清空、失败返回、
    // 以及中途 `try` 出错都由这一处兜底（成功返回先 `takeLastSwitchable` 移交所有权）。
    defer clearLastSwitchable(allocator, &last_switchable);
    var budget = RetryBudget{ .total_ms = policy.total_budget_ms };

    while (true) {
        const selection = try selectCandidate(allocator, io, group, model, &failover, sticky_channel_key, select, &budget, time);

        var candidate = switch (selection) {
            .candidate => |candidate| candidate,
            .all_unavailable => |dispatch_error| {
                if (takeLastSwitchable(&last_switchable)) |finished| return .{ .value = finished };
                return .{ .failure = dispatch_error };
            },
            .fatal => |dispatch_error| return .{ .failure = dispatch_error },
        };

        var candidate_owned = true;
        defer if (candidate_owned) candidate.deinit(allocator);

        const attempt_no = failover.nextAttempt() orelse {
            if (takeLastSwitchable(&last_switchable)) |finished| return .{ .value = finished };
            return .{ .failure = try budgetExhausted(allocator, group, model, &failover, sticky_channel_key, select) };
        };

        const outcome = try attempt_fn.call(&candidate);
        report.call(candidate.unit.meta.key, .init(outcome.asHealthOutcome(), outcome.latencyMs(), outcome.retryAfterMs()));

        const failed_latency = outcome.latencyMs() orelse 0;
        if (try settleAttempt(allocator, outcome, candidate, attempt_no, &failover, &last_switchable)) |finished| {
            candidate_owned = false;
            return .{ .value = finished };
        }

        if (outcome == .fatal_but_switchable) candidate_owned = false;

        budget.consume(failed_latency);
        if (budget.exceeded()) {
            if (takeLastSwitchable(&last_switchable)) |finished| return .{ .value = finished };
            return .{ .failure = try budgetExhausted(allocator, group, model, &failover, sticky_channel_key, select) };
        }
    }
}

/// 释放并清空暂存的可切换候选。暂存槽只放一个候选，覆盖或丢弃前必须先释放，
/// 否则候选的深拷贝泄漏。
fn clearLastSwitchable(allocator: Allocator, last_switchable: *?AttemptSummary) void {
    if (last_switchable.*) |pending| {
        var owned = pending;
        owned.attempt.candidate.deinit(allocator);
    }
    last_switchable.* = null;
}

/// 取走暂存候选的所有权（调用方负责 `deinit`）；没有暂存时返回 null。
fn takeLastSwitchable(last_switchable: *?AttemptSummary) ?AttemptSummary {
    const finished = last_switchable.* orelse return null;
    last_switchable.* = null;
    return finished;
}

fn settleAttempt(
    allocator: Allocator,
    outcome: AttemptOutcome,
    candidate: Candidate,
    attempt_no: u32,
    failover: *Failover,
    last_switchable: *?AttemptSummary,
) Allocator.Error!?AttemptSummary {
    switch (outcome) {
        .done, .fatal => return .{ .attempt = .{ .candidate = candidate, .attempt_no = attempt_no }, .outcome = outcome },
        .window_overflow => {
            try failover.markTried(candidate.unit.meta.key);
            const window = candidate.settings.context_window;
            if (window > 0) failover.raiseFloor(window);
            if (window == 0) return .{ .attempt = .{ .candidate = candidate, .attempt_no = attempt_no }, .outcome = outcome };
        },
        .retryable, .throttled => {
            clearLastSwitchable(allocator, last_switchable);
            try failover.markTried(candidate.unit.meta.key);
        },
        .fatal_but_switchable => |failure| {
            try failover.markTried(candidate.unit.meta.key);
            // 新候选替换旧候选：旧候选的深拷贝在这里释放。
            clearLastSwitchable(allocator, last_switchable);
            last_switchable.* = .{
                .attempt = .{ .candidate = candidate, .attempt_no = attempt_no },
                .outcome = .{ .fatal_but_switchable = .{ .class = failure.class, .latency_ms = null } },
            };
        },
    }
    return null;
}

const Selection = union(enum) {
    candidate: Candidate,
    all_unavailable: DispatchError,
    fatal: DispatchError,
};

fn selectCandidate(
    allocator: Allocator,
    io: std.Io,
    group: []const u8,
    model: []const u8,
    failover: *Failover,
    sticky: ?[]const u8,
    select: SelectFn,
    budget: *RetryBudget,
    time: TimeControl,
) anyerror!Selection {
    while (true) {
        const result = try select.call(allocator, group, model, failover.exclude(), sticky, failover.minContext());
        switch (result) {
            .candidate => |candidate| return .{ .candidate = candidate },
            .failure => |dispatch_error| switch (dispatch_error) {
                .all_unavailable => |unavailable| {
                    if (budget.canWait(unavailable.retry_after_ms)) {
                        try time.sleepMs(io, unavailable.retry_after_ms);
                        budget.consume(unavailable.retry_after_ms);
                        failover.resetTried();
                        continue;
                    }
                    return .{ .all_unavailable = dispatch_error };
                },
                else => return .{ .fatal = dispatch_error },
            },
        }
    }
}

fn budgetExhausted(
    allocator: Allocator,
    group: []const u8,
    model: []const u8,
    failover: *Failover,
    sticky: ?[]const u8,
    select: SelectFn,
) anyerror!DispatchError {
    const result = try select.call(allocator, group, model, failover.exclude(), sticky, failover.minContext());
    const retry_after = switch (result) {
        .failure => |dispatch_error| switch (dispatch_error) {
            .all_unavailable => |unavailable| unavailable.retry_after_ms,
            else => 0,
        },
        // 这次探测性选择只是为了取回冷却信息；拿到的候选不参与本次请求，
        // 所有权归本函数，必须立即释放，否则整份深拷贝泄漏。
        .candidate => |candidate| probe: {
            var dropped = candidate;
            dropped.deinit(allocator);
            break :probe 0;
        },
    };
    return .{ .budget_exhausted = .{ .group = group, .model = model, .retry_after_ms = retry_after } };
}

pub const RetryLoop = struct {
    context: *anyopaque,
    run_fn: *const fn (context: *anyopaque) anyerror!RetryRunOutcome,

    pub fn run(self: RetryLoop) anyerror!RetryRunOutcome {
        return self.run_fn(self.context);
    }
};

const __colocated_test_namespace = @This();

// ---- 就近放置的测试，来源 dispatch/tests/budget.zig ----
const test_dispatch_tests_budget = struct {
    // 故障转移时间累计器（`runRetryLoop`）的行为测试。
    //
    // 预算语义：总预算只累计[失败尝试延迟] +
    // [冷却等待]；**成功连接耗时不计入**。它也不是
    // 墙钟时间：繁忙服务器处理请求期间的调度间隙也不
    // 计入。
    //
    // 时钟/睡眠注入：`runRetryLoop` 的最后一个参数是
    // `retry.TimeControl`。所有测试都使用 `FakeTimeControl`（冷却等待耗时为
    // 0ms 真实时间），并通过 `cooled_ms` 断言是否发生过等待 —— 不进行真实
    // 睡眠。断言只针对确定性的最终状态（错误变体 /
    // 尝试次数 / `cooled_ms`），绝不针对容易抖动的量。
    //
    // 从 Rust `crates/gateway-dispatch/tests/budget.rs` 移植。

    const std_ct = @import("std");

    const gateway_core_ct = @import("gateway_core");

    const dispatch = @import("root.zig");

    const FailureClass = dispatch.FailureClass;

    fn cand(a: Allocator, key: []const u8) !Candidate {
        return .{
            .unit = .{
                .meta = .{
                    .key = try a.dupe(u8, key),
                    .schema_version = 1,
                    .logical_version = 1,
                    .origin = try a.dupe(u8, "test"),
                    .updated_at = .epoch,
                },
                .group = try a.dupe(u8, "default"),
                .public_model = try a.dupe(u8, "m"),
                .channel_key = try a.dupe(u8, key),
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
    }

    /// 将测试局部的 `select(...)` 方法适配为 `retry.SelectFn`。
    fn selectFn(instance: anytype) dispatch.retry.SelectFn {
        const T = @TypeOf(instance.*);
        return .{ .context = @ptrCast(instance), .call_fn = struct {
            fn call(
                context: *anyopaque,
                allocator: Allocator,
                group: []const u8,
                model: []const u8,
                exclude: []const []const u8,
                sticky: ?[]const u8,
                min_context: ?u64,
            ) anyerror!dispatch.dispatcher.SelectionOutcome {
                const self: *T = @ptrCast(@alignCast(context));
                return self.select(allocator, group, model, exclude, sticky, min_context);
            }
        }.call };
    }

    /// 将测试局部的 `attempt(...)` 方法适配为 `retry.AttemptFn`。
    fn attemptFn(instance: anytype) dispatch.retry.AttemptFn {
        const T = @TypeOf(instance.*);
        return .{ .context = @ptrCast(instance), .call_fn = struct {
            fn call(context: *anyopaque, candidate: *const Candidate) anyerror!AttemptOutcome {
                const self: *T = @ptrCast(@alignCast(context));
                return self.attempt(candidate);
            }
        }.call };
    }

    /// 将测试局部的 `report(...)` 方法适配为 `retry.ReportFn`。
    fn reportFn(instance: anytype) dispatch.retry.ReportFn {
        const T = @TypeOf(instance.*);
        return .{ .context = @ptrCast(instance), .call_fn = struct {
            fn call(context: *anyopaque, unit_key: []const u8, report: dispatch.AttemptReport) void {
                const self: *T = @ptrCast(@alignCast(context));
                self.report(unit_key, report);
            }
        }.call };
    }

    // ---------------------------------------------------------------------------
    // 共享测试桩：各测试只参数化 `plan` / 返回值，不再各自复制
    // Select/Attempt/Report 类型。
    // ---------------------------------------------------------------------------

    /// `SelectFn` 的返回计划。
    const RetrySelectPlan = enum {
        /// 始终返回 `key` 对应的候选。
        candidate,
        /// 首次返回 `all_unavailable(retry_after_ms)`，之后返回候选。
        cooling_then_candidate,
        /// 始终返回 `all_unavailable(retry_after_ms)`。
        all_unavailable,
        /// 始终返回 `model_unknown`。
        model_unknown,
    };

    /// 记录调用次数、按计划返回的 select 桩。
    const RetrySelectStub = struct {
        allocator: Allocator,
        calls: u32 = 0,
        plan: RetrySelectPlan = .candidate,
        retry_after_ms: u64 = 0,
        key: []const u8 = "c1",

        fn select(
            self: *@This(),
            _: Allocator,
            group: []const u8,
            model: []const u8,
            _: []const []const u8,
            _: ?[]const u8,
            _: ?u64,
        ) anyerror!dispatch.dispatcher.SelectionOutcome {
            self.calls += 1;
            return switch (self.plan) {
                .candidate => .{ .candidate = try cand(self.allocator, self.key) },
                .cooling_then_candidate => blk: {
                    if (self.calls == 1) break :blk .{ .failure = .{ .all_unavailable = .{
                        .group = group,
                        .model = model,
                        .retry_after_ms = self.retry_after_ms,
                    } } };
                    break :blk .{ .candidate = try cand(self.allocator, self.key) };
                },
                .all_unavailable => .{ .failure = .{ .all_unavailable = .{
                    .group = group,
                    .model = model,
                    .retry_after_ms = self.retry_after_ms,
                } } },
                .model_unknown => .{ .failure = .{ .model_unknown = .{ .group = group, .model = model } } },
            };
        }
    };

    /// `AttemptFn` 的返回计划。
    const RetryAttemptPlan = enum {
        /// 200，1ms。
        done,
        /// 200，400ms（缓慢成功）。
        slow_done,
        /// 可重试失败，30ms。
        retryable,
    };

    /// 记录调用次数、按计划返回的 attempt 桩。
    const RetryAttemptStub = struct {
        calls: u32 = 0,
        plan: RetryAttemptPlan = .done,

        fn attempt(self: *@This(), _: *const Candidate) anyerror!AttemptOutcome {
            self.calls += 1;
            return switch (self.plan) {
                .done => .{ .done = .{ .status = 200, .latency_ms = 1 } },
                .slow_done => .{ .done = .{ .status = 200, .latency_ms = 400 } },
                .retryable => .{ .retryable = .{ .class = FailureClass.retryable, .latency_ms = 30 } },
            };
        }
    };

    /// 记录上报次数的 report 桩。
    const RetryReportStub = struct {
        calls: u32 = 0,

        fn report(self: *@This(), _: []const u8, _: dispatch.AttemptReport) void {
            self.calls += 1;
        }
    };

    fn expectDone(result: RetryRunOutcome, status: u16) !void {
        try std_ct.testing.expect(result == .value);
        switch (result.value.outcome) {
            .done => |done| try std_ct.testing.expectEqual(status, done.status),
            else => return error.TestUnexpectedOutcome,
        }
    }

    fn expectAllUnavailable(result: RetryRunOutcome, retry_after_ms: u64) !void {
        try std_ct.testing.expect(result == .failure);
        switch (result.failure) {
            .all_unavailable => |unavailable| try std_ct.testing.expectEqual(retry_after_ms, unavailable.retry_after_ms),
            else => return error.TestUnexpectedOutcome,
        }
    }

    // ---------------------------------------------------------------------------
    // P1 + S2：单个冷却中的渠道在预算内恢复 → 成功；
    // 冷却等待不消耗尝试次数（`max_attempts = 1` 仍留给
    // 真实上游尝试），假时钟会记录这次等待。
    // ---------------------------------------------------------------------------

    test "预算内等待冷却恢复且不消耗尝试次数" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var select_ctx = RetrySelectStub{ .allocator = a, .plan = .cooling_then_candidate, .retry_after_ms = 10 };
        var attempt_ctx = RetryAttemptStub{};
        var report_ctx = RetryReportStub{};
        var fake = dispatch.FakeTimeControl{};

        const result = try dispatch.runRetryLoop(
            a,
            std_ct.testing.io,
            "default",
            "m",
            RetryPolicy{ .max_attempts = 1, .total_budget_ms = 500 },
            null,
            null,
            selectFn(&select_ctx),
            attemptFn(&attempt_ctx),
            reportFn(&report_ctx),
            fake.control(),
        );

        try expectDone(result, 200);
        try std_ct.testing.expectEqual(@as(u32, 1), attempt_ctx.calls);
        try std_ct.testing.expectEqual(@as(u64, 10), fake.cooled_ms.load(.seq_cst));
    }

    // ---------------------------------------------------------------------------
    // 所有渠道都在冷却，但恢复时间（10s）远超预算（50ms）→ 不等待；
    // 直接返回 AllUnavailable。假时钟的 cooled_ms 保持为 0。
    // ---------------------------------------------------------------------------

    test "全部渠道冷却且恢复时间超过预算时返回 all_unavailable" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var select_ctx = RetrySelectStub{ .allocator = a, .plan = .all_unavailable, .retry_after_ms = 10_000 };
        var attempt_ctx = RetryAttemptStub{};
        var report_ctx = RetryReportStub{};
        var fake = dispatch.FakeTimeControl{};

        const result = try dispatch.runRetryLoop(
            a,
            std_ct.testing.io,
            "default",
            "m",
            RetryPolicy{ .max_attempts = 3, .total_budget_ms = 50 },
            null,
            null,
            selectFn(&select_ctx),
            attemptFn(&attempt_ctx),
            reportFn(&report_ctx),
            fake.control(),
        );

        try expectAllUnavailable(result, 10_000);
        try std_ct.testing.expectEqual(@as(u32, 0), attempt_ctx.calls);
        try std_ct.testing.expectEqual(@as(u64, 0), fake.cooled_ms.load(.seq_cst));
    }

    // ---------------------------------------------------------------------------
    // 快照中完全没有该模型（缺少配置）→ 立即返回
    // ModelUnknown（404），不调用上游，也不等待。
    // ---------------------------------------------------------------------------

    test "model_unknown 立即返回且不发起尝试" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var select_ctx = RetrySelectStub{ .allocator = a, .plan = .model_unknown };
        var attempt_ctx = RetryAttemptStub{};
        var report_ctx = RetryReportStub{};
        var fake = dispatch.FakeTimeControl{};

        const result = try dispatch.runRetryLoop(
            a,
            std_ct.testing.io,
            "default",
            "m",
            RetryPolicy{ .max_attempts = 3, .total_budget_ms = 500 },
            null,
            null,
            selectFn(&select_ctx),
            attemptFn(&attempt_ctx),
            reportFn(&report_ctx),
            fake.control(),
        );

        try std_ct.testing.expect(result == .failure);
        switch (result.failure) {
            .model_unknown => {},
            else => return error.TestUnexpectedOutcome,
        }
        try std_ct.testing.expectEqual(@as(u32, 0), attempt_ctx.calls);
    }

    // ---------------------------------------------------------------------------
    // 时间预算：累计失败尝试延迟；一旦超过 50ms，
    // 结果即为 BudgetExhausted。每次失败耗时 30ms → 恰好尝试 2 次。
    // ---------------------------------------------------------------------------

    test "失败尝试耗时累计至预算耗尽" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var select_ctx = RetrySelectStub{ .allocator = a };
        var attempt_ctx = RetryAttemptStub{ .plan = .retryable };
        var report_ctx = RetryReportStub{};
        var fake = dispatch.FakeTimeControl{};

        const result = try dispatch.runRetryLoop(
            a,
            std_ct.testing.io,
            "default",
            "m",
            // 足够高，使时间预算先耗尽（而不是尝试次数先耗尽）。
            RetryPolicy{ .max_attempts = 100, .total_budget_ms = 50 },
            null,
            null,
            selectFn(&select_ctx),
            attemptFn(&attempt_ctx),
            reportFn(&report_ctx),
            fake.control(),
        );

        try std_ct.testing.expect(result == .failure);
        switch (result.failure) {
            .budget_exhausted => {},
            else => return error.TestUnexpectedOutcome,
        }
        try std_ct.testing.expectEqual(@as(u32, 2), attempt_ctx.calls);
    }

    // ---------------------------------------------------------------------------
    // P1：健康渠道在第一次尝试时成功 —— 预算没有被
    // “预先烧掉”。
    // ---------------------------------------------------------------------------

    test "健康渠道首次尝试即成功" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var select_ctx = RetrySelectStub{ .allocator = a };
        var attempt_ctx = RetryAttemptStub{};
        var report_ctx = RetryReportStub{};
        var fake = dispatch.FakeTimeControl{};

        const result = try dispatch.runRetryLoop(
            a,
            std_ct.testing.io,
            "default",
            "m",
            RetryPolicy{ .max_attempts = 3, .total_budget_ms = 45_000 },
            null,
            null,
            selectFn(&select_ctx),
            attemptFn(&attempt_ctx),
            reportFn(&report_ctx),
            fake.control(),
        );

        try expectDone(result, 200);
        try std_ct.testing.expectEqual(@as(u32, 1), attempt_ctx.calls);
    }

    // ---------------------------------------------------------------------------
    // P1 核心不变量：成功连接耗时不计入
    // 故障转移预算。缓慢的成功（400ms，远高于 50ms 预算）仍为
    // Ok，而不是 BudgetExhausted。
    // ---------------------------------------------------------------------------

    test "成功耗时再长也不计入故障转移预算" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var select_ctx = RetrySelectStub{ .allocator = a };
        var attempt_ctx = RetryAttemptStub{ .plan = .slow_done };
        var report_ctx = RetryReportStub{};
        var fake = dispatch.FakeTimeControl{};

        const result = try dispatch.runRetryLoop(
            a,
            std_ct.testing.io,
            "default",
            "m",
            RetryPolicy{ .max_attempts = 3, .total_budget_ms = 50 },
            null,
            null,
            selectFn(&select_ctx),
            attemptFn(&attempt_ctx),
            reportFn(&report_ctx),
            fake.control(),
        );

        try expectDone(result, 200);
    }

    // ---------------------------------------------------------------------------
    // 所有渠道都不可用，但没有渠道处于冷却 → retry_after_ms == 0；循环
    // 不睡眠，直接返回该变体。
    // ---------------------------------------------------------------------------

    test "all_unavailable 且无冷却时 retry_after_ms 为 0" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var select_ctx = RetrySelectStub{ .allocator = a, .plan = .all_unavailable, .retry_after_ms = 0 };
        var attempt_ctx = RetryAttemptStub{};
        var report_ctx = RetryReportStub{};
        var fake = dispatch.FakeTimeControl{};

        const result = try dispatch.runRetryLoop(
            a,
            std_ct.testing.io,
            "default",
            "m",
            RetryPolicy{ .max_attempts = 1, .total_budget_ms = 0 },
            null,
            null,
            selectFn(&select_ctx),
            attemptFn(&attempt_ctx),
            reportFn(&report_ctx),
            fake.control(),
        );

        try expectAllUnavailable(result, 0);
        try std_ct.testing.expectEqual(@as(u64, 0), fake.cooled_ms.load(.seq_cst));
    }

    // ---------------------------------------------------------------------------
    // 终止行为（缺陷回归）：关闭预算（total_budget_ms=0）且存在
    // 冷却（ra>0）时，网关侧不得睡眠等待冷却结束。
    // 直接返回 AllUnavailable{ra}；客户端通过 504+Retry-After 等待。
    // ---------------------------------------------------------------------------

    test "时间预算关闭时遇冷却不等待、不循环" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var select_ctx = RetrySelectStub{ .allocator = a, .plan = .all_unavailable, .retry_after_ms = 8_000 };
        var attempt_ctx = RetryAttemptStub{};
        var report_ctx = RetryReportStub{};
        var fake = dispatch.FakeTimeControl{};

        const result = try dispatch.runRetryLoop(
            a,
            std_ct.testing.io,
            "default",
            "m",
            RetryPolicy{ .max_attempts = 3, .total_budget_ms = 0 },
            null,
            null,
            selectFn(&select_ctx),
            attemptFn(&attempt_ctx),
            reportFn(&report_ctx),
            fake.control(),
        );

        try expectAllUnavailable(result, 8_000);
        try std_ct.testing.expectEqual(@as(u64, 0), fake.cooled_ms.load(.seq_cst));
    }
};
test {
    std.testing.refAllDecls(test_dispatch_tests_budget);
}

// ---- 就近放置的测试，来源 dispatch/tests/channel_downgrade.zig ----
const test_dispatch_tests_channel_downgrade = struct {
    // P1-B 渠道级 4xx 降级 —— `runRetryLoop`
    // 的循环决策契约。
    //
    // 被测行为（涵盖“是否切换候选 / 客户端最终看到什么”的
    // 所有可观察结果，而非接线）：
    // 1. 首个候选发生渠道级 4xx（401/403/404 形态 → `FatalButSwitchable`）→
    //    该候选进入排除集，第二个候选被选中并成功；health_ct 上报负载为
    //    `Err(Fatal)`，即 `health_ct.classify` 的 Neutral 语义（不改 EWMA，不记
    //    streak）。
    // 2. 单个候选发生请求级 4xx（400 形态 → `Fatal`）→
    //    直接透传：一次尝试即结束循环，不进行第二次选择。
    // 3. 最后一个候选发生 `FatalButSwitchable` → 循环把结果
    //    作为 Ok 交给上层透传，而不是伪装成
    //    `Unavailable`（无冷却为 503 / 有冷却为 504）。
    // 4. “只有最后一个候选才透传”的反向情况：可切换失败后
    //    尝试了一个 Retryable 候选，但已无候选剩余
    //    → 仍为 Err(AllUnavailable)；暂存的 4xx 不得重新出现。
    //
    // 从 Rust `crates/gateway-dispatch/tests/channel_downgrade.rs` 移植。

    const std_ct = @import("std");

    const dispatch = @import("root.zig");

    const FailureClass = dispatch.FailureClass;

    const HealthOutcome = dispatch.health.HealthOutcome;

    fn candidate(a: Allocator, key: []const u8) !Candidate {
        return .{
            .unit = .{
                .meta = .{
                    .key = try a.dupe(u8, key),
                    .schema_version = 1,
                    .logical_version = 1,
                    .origin = try a.dupe(u8, "test"),
                    .updated_at = .epoch,
                },
                .group = try a.dupe(u8, "g"),
                .public_model = try a.dupe(u8, "m"),
                .channel_key = try std_ct.fmt.allocPrint(a, "ch-{s}", .{key}),
                .key_index = 0,
                .upstream_model = try a.dupe(u8, "m"),
                .weight = 10,
                .status = 1,
            },
            .secret = try a.dupe(u8, "sk-test"),
            .base_url = try std_ct.fmt.allocPrint(a, "http://upstream-{s}.invalid", .{key}),
            .upstream_model = try a.dupe(u8, "m"),
            .provider_type = try a.dupe(u8, "openai"),
            .settings = .{},
        };
    }

    /// 单次尝试的预设结果。
    const Plan = enum {
        /// 上游 200。
        value,
        /// 渠道级 4xx（出口 401/403/404 → channel_scoped 的循环负载）。
        switch_channel,
        /// 可重试失败（5xx / 传输层形态）。
        retry,
        /// 请求级 4xx（400 形态，不切换渠道）。
        fatal,
    };

    fn outcome(plan: Plan) AttemptOutcome {
        return switch (plan) {
            .value => .{ .done = .{ .status = 200, .latency_ms = 1 } },
            .switch_channel => .{ .fatal_but_switchable = .{ .class = .fatal, .latency_ms = null } },
            .retry => .{ .retryable = .{ .class = .retryable, .latency_ms = null } },
            .fatal => .{ .fatal = .{ .class = .fatal, .latency_ms = null } },
        };
    }

    const ReportRecord = struct {
        unit_key: []const u8,
        outcome: HealthOutcome,
    };

    const ResultTriple = struct {
        result: dispatch.retry.RetryRunOutcome,
        selects: []const []const []const u8,
        reports: []const ReportRecord,
    };

    const PlanEntry = struct { key: []const u8, plan: Plan };

    const Harness = struct {
        allocator: Allocator,
        pool: []const []const u8,
        plans: []const PlanEntry,
        fake: FakeTimeControl = .{},
        /// 每次 select 收到的排除集。
        selects: std_ct.ArrayListUnmanaged([]const []const u8) = .empty,
        /// 每次 report 收到的 (unit_key, outcome)。
        reports: std_ct.ArrayListUnmanaged(ReportRecord) = .empty,

        fn select(
            self: *Harness,
            allocator: Allocator,
            group: []const u8,
            model: []const u8,
            exclude: []const []const u8,
            _: ?[]const u8,
            _: ?u64,
        ) anyerror!dispatch.dispatcher.SelectionOutcome {
            const recorded = try allocator.alloc([]const u8, exclude.len);
            for (exclude, 0..) |key, index| recorded[index] = try allocator.dupe(u8, key);
            try self.selects.append(allocator, recorded);

            for (self.pool) |key| {
                var excluded = false;
                for (exclude) |entry| {
                    if (std_ct.mem.eql(u8, entry, key)) {
                        excluded = true;
                        break;
                    }
                }
                if (!excluded) return .{ .candidate = try candidate(self.allocator, key) };
            }
            return .{ .failure = .{ .all_unavailable = .{
                .group = group,
                .model = model,
                .retry_after_ms = 0,
            } } };
        }

        fn attempt(self: *Harness, selected: *const Candidate) anyerror!AttemptOutcome {
            for (self.plans) |entry| {
                if (std_ct.mem.eql(u8, entry.key, selected.unit.meta.key)) return outcome(entry.plan);
            }
            return error.MissingPlan;
        }

        fn report(self: *Harness, unit_key: []const u8, report_value: dispatch.AttemptReport) void {
            // 复制键：上报发生在候选被释放之前，但记录要活到测试断言之后，
            // 借用切片会悬垂。
            const owned = self.allocator.dupe(u8, unit_key) catch @panic("out of memory");
            self.reports.append(self.allocator, .{
                .unit_key = owned,
                .outcome = report_value.outcome,
            }) catch @panic("out of memory");
        }

        fn run(self: *Harness, allocator: Allocator) !ResultTriple {
            return .{
                .result = try dispatch.runRetryLoop(
                    allocator,
                    std_ct.testing.io,
                    "g",
                    "m",
                    dispatch.RetryPolicy.initial,
                    // 粘性键（null = 不粘性）：与现状逐字节一致。
                    null,
                    // 上下文窗口下限（null = 不限制；本测试夹具只固定路由行为）。
                    null,
                    selectFn(self),
                    attemptFn(self),
                    reportFn(self),
                    self.fake.control(),
                ),
                .selects = self.selects.items,
                .reports = self.reports.items,
            };
        }
    };

    fn selectFn(instance: *Harness) dispatch.retry.SelectFn {
        return .{ .context = @ptrCast(instance), .call_fn = struct {
            fn call(
                context: *anyopaque,
                allocator: Allocator,
                group: []const u8,
                model: []const u8,
                exclude: []const []const u8,
                sticky: ?[]const u8,
                min_context: ?u64,
            ) anyerror!dispatch.dispatcher.SelectionOutcome {
                const self: *Harness = @ptrCast(@alignCast(context));
                return self.select(allocator, group, model, exclude, sticky, min_context);
            }
        }.call };
    }

    fn attemptFn(instance: *Harness) dispatch.retry.AttemptFn {
        return .{ .context = @ptrCast(instance), .call_fn = struct {
            fn call(context: *anyopaque, selected: *const Candidate) anyerror!AttemptOutcome {
                const self: *Harness = @ptrCast(@alignCast(context));
                return self.attempt(selected);
            }
        }.call };
    }

    fn reportFn(instance: *Harness) dispatch.retry.ReportFn {
        return .{ .context = @ptrCast(instance), .call_fn = struct {
            fn call(context: *anyopaque, unit_key: []const u8, report_value: dispatch.AttemptReport) void {
                const self: *Harness = @ptrCast(@alignCast(context));
                self.report(unit_key, report_value);
            }
        }.call };
    }

    test "首个候选渠道级 4xx 后切换到第二个并成功" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var harness = Harness{
            .allocator = a,
            .pool = &.{ "A", "B" },
            .plans = &.{ .{ .key = "A", .plan = .switch_channel }, .{ .key = "B", .plan = .value } },
        };
        const result = try harness.run(a);

        try std_ct.testing.expect(result.result == .value);
        const win = result.result.value;
        try std_ct.testing.expectEqualStrings("B", win.attempt.candidate.unit.meta.key);
        try std_ct.testing.expectEqual(@as(u32, 2), win.attempt.attempt_no);
        switch (win.outcome) {
            .done => |done| {
                try std_ct.testing.expectEqual(@as(u16, 200), done.status);
                try std_ct.testing.expectEqual(@as(u32, 1), done.latency_ms);
            },
            else => return error.TestUnexpectedOutcome,
        }

        // Candidate 切换依赖排除集：第二次 select 必须
        // 排除 A。
        try std_ct.testing.expectEqual(@as(usize, 2), result.selects.len);
        try std_ct.testing.expectEqual(@as(usize, 0), result.selects[0].len);
        try std_ct.testing.expectEqual(@as(usize, 1), result.selects[1].len);
        try std_ct.testing.expectEqualStrings("A", result.selects[1][0]);

        // 健康上报：A 走 Err(Fatal) = Neutral 语义（不会
        // 污染 EWMA），B 记录 200。
        try std_ct.testing.expectEqual(@as(usize, 2), result.reports.len);
        try std_ct.testing.expectEqualStrings("A", result.reports[0].unit_key);
        try std_ct.testing.expect(result.reports[0].outcome == .failure);
        try std_ct.testing.expectEqual(FailureClass.fatal, result.reports[0].outcome.failure);
        try std_ct.testing.expectEqualStrings("B", result.reports[1].unit_key);
        try std_ct.testing.expect(result.reports[1].outcome == .value);
        try std_ct.testing.expectEqual(@as(u16, 200), result.reports[1].outcome.value);
    }

    test "单候选请求级 400 立即透传且不重试" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var harness = Harness{
            .allocator = a,
            .pool = &.{"A"},
            .plans = &.{.{ .key = "A", .plan = .fatal }},
        };
        const result = try harness.run(a);

        try std_ct.testing.expect(result.result == .value);
        const win = result.result.value;
        try std_ct.testing.expectEqualStrings("A", win.attempt.candidate.unit.meta.key);
        try std_ct.testing.expectEqual(@as(u32, 1), win.attempt.attempt_no);
        try std_ct.testing.expect(win.outcome == .fatal);
        // 关键行为：不切换渠道 = 恰好一次 select。
        try std_ct.testing.expectEqual(@as(usize, 1), result.selects.len);
        try std_ct.testing.expectEqual(@as(usize, 1), result.reports.len);
        try std_ct.testing.expectEqualStrings("A", result.reports[0].unit_key);
        try std_ct.testing.expect(result.reports[0].outcome == .failure);
        try std_ct.testing.expectEqual(FailureClass.fatal, result.reports[0].outcome.failure);
    }

    test "最后候选的渠道级 4xx 透传而非返回 all_unavailable" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var harness = Harness{
            .allocator = a,
            .pool = &.{"A"},
            .plans = &.{.{ .key = "A", .plan = .switch_channel }},
        };
        const result = try harness.run(a);

        // 唯一候选返回 404：客户端应看到上游真实的
        // 4xx（循环会把可切换的终止结果带出），而不是掩盖它的
        // 503 `all_candidates_unavailable`。
        try std_ct.testing.expect(result.result == .value);
        const last = result.result.value;
        try std_ct.testing.expectEqualStrings("A", last.attempt.candidate.unit.meta.key);
        try std_ct.testing.expect(last.outcome == .fatal_but_switchable);
    }

    test "暂存的可切换结果不会在最后可重试失败后复活" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var harness = Harness{
            .allocator = a,
            .pool = &.{ "A", "B" },
            .plans = &.{ .{ .key = "A", .plan = .switch_channel }, .{ .key = "B", .plan = .retry } },
        };
        const result = try harness.run(a);

        // “只有最后一个候选才透传”：最终失败为 Retryable
        // （不可切换），暂存被清空；已无候选剩余时，
        // 循环返回 AllUnavailable（无冷却 → retry_after_ms=0）；A 暂存的
        // 4xx 不得重新出现。
        try std_ct.testing.expect(result.result == .failure);
        switch (result.result.failure) {
            .all_unavailable => {},
            else => return error.TestUnexpectedOutcome,
        }
    }
};
test {
    std.testing.refAllDecls(test_dispatch_tests_channel_downgrade);
}

// ---- 就近放置的测试，来源 dispatch/tests/dispatch.zig ----
const test_dispatch_tests_dispatch = struct {
    // 针对调度 health_ct 表、全局 P2C 选择、故障转移预算、候选解析、
    // 调度器与调度阶段的行为测试。
    //
    // 从 Rust `crates/gateway-dispatch/tests/dispatch.rs` 移植。

    const std_ct = @import("std");

    const gateway_core_ct = @import("gateway_core");

    const gateway_gate = @import("gateway_gate");

    const gateway_pipeline = @import("gateway_pipeline");

    const dispatch = @import("root.zig");

    const RouteUnitRecord = gateway_core_ct.RouteUnitRecord;

    const ChannelRecord = gateway_core_ct.ChannelRecord;

    const ChannelKey = gateway_core_ct.ChannelKey;

    const ChannelSettings = gateway_core_ct.ChannelSettings;

    const HealthTable = dispatch.HealthTable;

    const MemoryHealthTable = dispatch.MemoryHealthTable;

    const AttemptReport = dispatch.AttemptReport;

    const FailureClass = dispatch.FailureClass;

    const P2cSelector = dispatch.P2cSelector;

    const initial_explore_rate = dispatch.initial_explore_rate;

    // ---------------------------------------------------------------------------
    // 测试夹具
    // ---------------------------------------------------------------------------

    fn meta(a: Allocator, key: []const u8) !gateway_core_ct.SyncMeta {
        return .{
            .key = try a.dupe(u8, key),
            .schema_version = 1,
            .logical_version = 1,
            .origin = try a.dupe(u8, "test"),
            .updated_at = .epoch,
        };
    }

    fn unit(a: Allocator, group: []const u8, model: []const u8, key: []const u8, weight: u32, status: u8) !RouteUnitRecord {
        return .{
            .meta = try meta(a, key),
            .group = try a.dupe(u8, group),
            .public_model = try a.dupe(u8, model),
            .channel_key = try a.dupe(u8, key),
            .key_index = 0,
            .upstream_model = try a.dupe(u8, model),
            .weight = weight,
            .status = status,
        };
    }

    fn channelFrom(
        a: Allocator,
        key: []const u8,
        base_url: []const u8,
        keys: []ChannelKey,
        groups: []const []const u8,
        settings: ChannelSettings,
    ) !ChannelRecord {
        return .{
            .meta = try meta(a, key),
            .name = try a.dupe(u8, key),
            .provider_type = try a.dupe(u8, "openai"),
            .base_url = try a.dupe(u8, base_url),
            .keys = keys,
            .max_concurrency = 10,
            .status = gateway_core_ct.status_enabled,
            .groups = groups,
            .settings = settings,
        };
    }

    fn channel(a: Allocator, key: []const u8, secret: []const u8, base_url: []const u8) !ChannelRecord {
        const keys = try a.alloc(ChannelKey, 1);
        keys[0] = .{ .index = 0, .secret = try a.dupe(u8, secret), .rpm_limit = 0 };
        const groups = try a.alloc([]const u8, 1);
        groups[0] = try a.dupe(u8, "default");
        return channelFrom(a, key, base_url, keys, groups, .{});
    }

    fn cand(a: Allocator, key: []const u8) !dispatch.Candidate {
        return .{
            .unit = try unit(a, "g", "m", key, 10, gateway_core_ct.status_enabled),
            .secret = try a.dupe(u8, "s"),
            .base_url = try a.dupe(u8, "https://u"),
            .upstream_model = try a.dupe(u8, "m"),
            .provider_type = try a.dupe(u8, "openai"),
            .settings = .{},
        };
    }

    fn snapshotWith(a: Allocator, units: []const RouteUnitRecord, channels: []const ChannelRecord) !*dispatch.Snapshot {
        const snapshot = try a.create(dispatch.Snapshot);
        snapshot.* = dispatch.Snapshot.init(a);
        for (units) |record| try snapshot.addUnit(record);
        for (channels) |record| try snapshot.setChannel(record);
        return snapshot;
    }

    const Fixture = struct {
        health: MemoryHealthTable,
        concurrency: gateway_gate.concurrency.ConcurrencyState,
        dispatcher: dispatch.Dispatcher,

        fn init(a: Allocator, snapshot: ?*dispatch.Snapshot, clock: dispatch.Clock) !*Fixture {
            const self = try a.create(Fixture);
            self.health = MemoryHealthTable.initWithClock(a, .initial, clock);
            self.concurrency = gateway_gate.concurrency.ConcurrencyState.init(a);
            self.dispatcher = dispatch.Dispatcher.initWithClock(a, snapshot, &self.health, &self.concurrency, clock);
            return self;
        }

        fn deinit(self: *Fixture) void {
            self.dispatcher.deinit();
            self.concurrency.deinit();
            self.health.deinit();
        }
    };

    fn clockTable(a: Allocator, now: *const u64) MemoryHealthTable {
        return MemoryHealthTable.initWithClock(a, .initial, dispatch.Clock.fixed(now));
    }

    fn assertPick(
        a: Allocator,
        units: []const RouteUnitRecord,
        health_ct: *MemoryHealthTable,
        exclude: []const []const u8,
    ) !?*const RouteUnitRecord {
        const refs = try a.alloc(*const RouteUnitRecord, units.len);
        for (units, 0..) |_, index| refs[index] = &units[index];
        var concurrency = gateway_gate.concurrency.ConcurrencyState.init(a);
        defer concurrency.deinit();
        var selector = P2cSelector.init(&concurrency, 2, initial_explore_rate);
        var prng = std_ct.Random.DefaultPrng.init(42);
        return selector.pick(
            a,
            refs,
            HealthTable.from(MemoryHealthTable, health_ct),
            exclude,
            null,
            0,
            prng.random(),
        );
    }

    fn selectFn(instance: anytype) dispatch.retry.SelectFn {
        const T = @TypeOf(instance.*);
        return .{ .context = @ptrCast(instance), .call_fn = struct {
            fn call(
                context: *anyopaque,
                allocator: Allocator,
                group: []const u8,
                model: []const u8,
                exclude: []const []const u8,
                sticky: ?[]const u8,
                min_context: ?u64,
            ) anyerror!dispatch.dispatcher.SelectionOutcome {
                const self: *T = @ptrCast(@alignCast(context));
                return self.select(allocator, group, model, exclude, sticky, min_context);
            }
        }.call };
    }

    fn attemptFn(instance: anytype) dispatch.retry.AttemptFn {
        const T = @TypeOf(instance.*);
        return .{ .context = @ptrCast(instance), .call_fn = struct {
            fn call(context: *anyopaque, selected: *const dispatch.Candidate) anyerror!AttemptOutcome {
                const self: *T = @ptrCast(@alignCast(context));
                return self.attempt(selected);
            }
        }.call };
    }

    fn reportFn(instance: anytype) dispatch.retry.ReportFn {
        const T = @TypeOf(instance.*);
        return .{ .context = @ptrCast(instance), .call_fn = struct {
            fn call(context: *anyopaque, unit_key: []const u8, report: AttemptReport) void {
                const self: *T = @ptrCast(@alignCast(context));
                self.report(unit_key, report);
            }
        }.call };
    }

    // ---------------------------------------------------------------------------
    // 共享测试桩：重试循环测试只参数化 `plan`，不再各自复制
    // Select/Attempt/Report 类型。
    // ---------------------------------------------------------------------------

    /// `SelectFn` 的返回计划。
    const RetrySelectPlan = enum {
        /// 排除集为空时返回 "ch1"，否则返回 "ch2"。
        exclude_driven,
        /// 始终返回 "ch1"。
        first,
        /// 始终返回 `model_unknown`。
        model_unknown,
    };

    /// 记录调用次数、按计划返回的 select 桩。
    const RetrySelectStub = struct {
        allocator: Allocator,
        calls: u32 = 0,
        plan: RetrySelectPlan = .first,

        fn select(
            self: *@This(),
            _: Allocator,
            group: []const u8,
            model: []const u8,
            exclude: []const []const u8,
            _: ?[]const u8,
            _: ?u64,
        ) anyerror!dispatch.dispatcher.SelectionOutcome {
            self.calls += 1;
            return switch (self.plan) {
                .exclude_driven => .{ .candidate = try cand(self.allocator, if (exclude.len == 0) "ch1" else "ch2") },
                .first => .{ .candidate = try cand(self.allocator, "ch1") },
                .model_unknown => .{ .failure = .{ .model_unknown = .{ .group = group, .model = model } } },
            };
        }
    };

    /// `AttemptFn` 的返回计划。
    const RetryAttemptPlan = enum {
        /// 200，1ms。
        done,
        /// 首次可重试失败，之后 200/1ms。
        retryable_then_done,
        /// 始终可重试失败。
        retryable,
        /// 请求级致命失败。
        fatal,
    };

    /// 记录调用次数、按计划返回的 attempt 桩。
    const RetryAttemptStub = struct {
        calls: u32 = 0,
        plan: RetryAttemptPlan = .done,

        fn attempt(self: *@This(), _: *const dispatch.Candidate) anyerror!AttemptOutcome {
            self.calls += 1;
            return switch (self.plan) {
                .done => .{ .done = .{ .status = 200, .latency_ms = 1 } },
                .retryable_then_done => if (self.calls == 1)
                    .{ .retryable = .{ .class = FailureClass.retryable, .latency_ms = null } }
                else
                    .{ .done = .{ .status = 200, .latency_ms = 1 } },
                .retryable => .{ .retryable = .{ .class = FailureClass.retryable, .latency_ms = null } },
                .fatal => .{ .fatal = .{ .class = .fatal, .latency_ms = null } },
            };
        }
    };

    /// 记录上报次数的 report 桩。
    const RetryReportStub = struct {
        calls: u32 = 0,

        fn report(self: *@This(), _: []const u8, _: AttemptReport) void {
            self.calls += 1;
        }
    };

    // ---------------------------------------------------------------------------
    // 重试循环
    // ---------------------------------------------------------------------------

    test "runRetryLoop 一次故障转移后成功" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var select_ctx = RetrySelectStub{ .allocator = a, .plan = .exclude_driven };
        var attempt_ctx = RetryAttemptStub{ .plan = .retryable_then_done };
        var report_ctx = RetryReportStub{};
        var fake = dispatch.FakeTimeControl{};

        const result = try dispatch.runRetryLoop(
            a,
            std_ct.testing.io,
            "g",
            "m",
            RetryPolicy{ .max_attempts = 3, .total_budget_ms = 0 },
            null,
            null,
            selectFn(&select_ctx),
            attemptFn(&attempt_ctx),
            reportFn(&report_ctx),
            fake.control(),
        );

        try std_ct.testing.expect(result == .value);
        const win = result.value;
        try std_ct.testing.expectEqualStrings("ch2", win.attempt.candidate.unit.meta.key);
        try std_ct.testing.expectEqual(@as(u32, 2), win.attempt.attempt_no);
        try std_ct.testing.expectEqual(@as(u32, 2), attempt_ctx.calls);
        switch (win.outcome) {
            .done => |done| try std_ct.testing.expectEqual(@as(u16, 200), done.status),
            else => return error.TestUnexpectedOutcome,
        }
    }

    test "runRetryLoop 因可重试失败耗尽尝试预算" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var select_ctx = RetrySelectStub{ .allocator = a, .plan = .exclude_driven };
        var attempt_ctx = RetryAttemptStub{ .plan = .retryable };
        var report_ctx = RetryReportStub{};
        var fake = dispatch.FakeTimeControl{};

        const result = try dispatch.runRetryLoop(
            a,
            std_ct.testing.io,
            "g",
            "m",
            RetryPolicy{ .max_attempts = 2, .total_budget_ms = 0 },
            null,
            null,
            selectFn(&select_ctx),
            attemptFn(&attempt_ctx),
            reportFn(&report_ctx),
            fake.control(),
        );

        try std_ct.testing.expect(result == .failure);
        switch (result.failure) {
            .budget_exhausted => {},
            else => return error.TestUnexpectedOutcome,
        }
    }

    test "runRetryLoop 遇到致命失败立即停止" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var select_ctx = RetrySelectStub{ .allocator = a, .plan = .first };
        var attempt_ctx = RetryAttemptStub{ .plan = .fatal };
        var report_ctx = RetryReportStub{};
        var fake = dispatch.FakeTimeControl{};

        const result = try dispatch.runRetryLoop(
            a,
            std_ct.testing.io,
            "g",
            "m",
            RetryPolicy{ .max_attempts = 3, .total_budget_ms = 0 },
            null,
            null,
            selectFn(&select_ctx),
            attemptFn(&attempt_ctx),
            reportFn(&report_ctx),
            fake.control(),
        );

        try std_ct.testing.expectEqual(@as(u32, 1), attempt_ctx.calls);
        try std_ct.testing.expect(result == .value);
        try std_ct.testing.expectEqualStrings("ch1", result.value.attempt.candidate.unit.meta.key);
        try std_ct.testing.expectEqual(@as(u32, 1), result.value.attempt.attempt_no);
        try std_ct.testing.expect(result.value.outcome == .fatal);
    }

    test "runRetryLoop 透传 select 返回的 model_unknown" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var select_ctx = RetrySelectStub{ .allocator = a, .plan = .model_unknown };
        var attempt_ctx = RetryAttemptStub{};
        var report_ctx = RetryReportStub{};
        var fake = dispatch.FakeTimeControl{};

        const result = try dispatch.runRetryLoop(
            a,
            std_ct.testing.io,
            "g",
            "m",
            RetryPolicy{ .max_attempts = 3, .total_budget_ms = 0 },
            null,
            null,
            selectFn(&select_ctx),
            attemptFn(&attempt_ctx),
            reportFn(&report_ctx),
            fake.control(),
        );

        try std_ct.testing.expect(result == .failure);
        switch (result.failure) {
            .model_unknown => {},
            else => return error.TestUnexpectedOutcome,
        }
    }

    // ---------------------------------------------------------------------------
    // 故障转移记账
    // ---------------------------------------------------------------------------

    test "Failover 限制尝试次数并去重已试集合" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var failover = dispatch.Failover.init(a, RetryPolicy{ .max_attempts = 3, .total_budget_ms = 0 }, null);
        defer failover.deinit();
        try std_ct.testing.expectEqual(@as(?u32, 1), failover.nextAttempt());
        try std_ct.testing.expectEqual(@as(?u32, 2), failover.nextAttempt());
        try std_ct.testing.expectEqual(@as(?u32, 3), failover.nextAttempt());
        try std_ct.testing.expectEqual(@as(?u32, null), failover.nextAttempt());
        try std_ct.testing.expect(failover.isExhausted());

        var second = dispatch.Failover.init(a, RetryPolicy.initial, null);
        defer second.deinit();
        try std_ct.testing.expectEqual(@as(?u32, 1), second.nextAttempt());
        try second.markTried("k1");
        try second.markTried("k1"); // 去重
        try std_ct.testing.expectEqual(@as(usize, 1), second.exclude().len);
        try std_ct.testing.expectEqualStrings("k1", second.exclude()[0]);
    }

    test "Failover 端到端排除已试候选并切换" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const units = [_]RouteUnitRecord{
            try unit(a, "g", "m", "ch1", 10, 1),
            try unit(a, "g", "m", "ch2", 10, 1),
        };
        const channels = [_]ChannelRecord{
            try channel(a, "ch1", "s1", "https://u1"),
            try channel(a, "ch2", "s2", "https://u2"),
        };

        var fixture = try Fixture.init(a, try snapshotWith(a, &units, &channels), .{ .real = std_ct.testing.io });
        defer fixture.deinit();

        var failover = dispatch.Failover.init(a, RetryPolicy.initial, null);
        defer failover.deinit();
        try std_ct.testing.expectEqual(@as(?u32, 1), failover.nextAttempt());
        const first_result = try fixture.dispatcher.select(a, "g", "m", failover.exclude(), null, null);
        try std_ct.testing.expect(first_result == .candidate);
        const first = first_result.candidate;
        try failover.markTried(first.unit.meta.key);

        try std_ct.testing.expectEqual(@as(?u32, 2), failover.nextAttempt());
        const second_result = try fixture.dispatcher.select(a, "g", "m", failover.exclude(), null, null);
        try std_ct.testing.expect(second_result == .candidate);
        const second = second_result.candidate;
        try std_ct.testing.expect(!std_ct.mem.eql(u8, second.unit.meta.key, first.unit.meta.key));
        try std_ct.testing.expect(failover.exclude().len == 1);
        try std_ct.testing.expectEqualStrings(first.unit.meta.key, failover.exclude()[0]);
    }
};
test {
    std.testing.refAllDecls(test_dispatch_tests_dispatch);
}

// ---- 就近放置的测试，来源 dispatch/tests/retry_policy.zig ----
const test_dispatch_tests_retry_policy = struct {
    // 按模型查询重试策略：精确的逐模型条目优先，未知
    // 模型回退到默认策略。
    //
    // 从 Rust `crates/gateway-dispatch/tests/retry_policy.rs` 移植。

    const std_ct = @import("std");

    const dispatch = @import("root.zig");

    test "policyFor 优先命中逐模型策略，否则回退默认" {
        const fallback_policy = dispatch.RetryPolicy{
            .max_attempts = 5,
            .total_budget_ms = 45_000,
        };
        const per_model = dispatch.RetryPolicy{
            .max_attempts = 2,
            .total_budget_ms = 1_000,
        };

        var policies = dispatch.ModelRetryPolicies.init(fallback_policy);
        defer policies.deinit(std_ct.testing.allocator);
        try policies.put(std_ct.testing.allocator, "m", per_model);

        const hit = policies.policyFor("m");
        try std_ct.testing.expectEqual(@as(u32, 2), hit.max_attempts);
        try std_ct.testing.expectEqual(@as(u64, 1_000), hit.total_budget_ms);

        const fallback = policies.policyFor("unknown");
        try std_ct.testing.expectEqual(@as(u32, 5), fallback.max_attempts);
        try std_ct.testing.expectEqual(@as(u64, 45_000), fallback.total_budget_ms);
    }
};
test {
    std.testing.refAllDecls(test_dispatch_tests_retry_policy);
}

// ---- 新增：`runRetryLoop`/`budgetExhausted` 候选所有权的非 arena 回归 ----
const test_dispatch_tests_retry_ownership = struct {
    // `last_switchable` 与 `budgetExhausted` 的候选所有权回归：全部使用
    // `std.testing.allocator`（非 arena），任何未释放的候选深拷贝都会让测试失败。

    const std_ct = @import("std");

    const dispatch = @import("root.zig");

    const SelectPlan = union(enum) {
        candidate: []const u8,
        model_unknown,
        all_unavailable,
    };

    /// 按脚本顺序返回选择结果的桩；脚本耗尽后返回 `model_unknown`。
    const SelectScript = struct {
        allocator: Allocator,
        plans: []const SelectPlan,
        calls: usize = 0,

        fn select(
            self: *SelectScript,
            _: Allocator,
            group: []const u8,
            model: []const u8,
            _: []const []const u8,
            _: ?[]const u8,
            _: ?u64,
        ) anyerror!dispatch.dispatcher.SelectionOutcome {
            const plan: SelectPlan = if (self.calls < self.plans.len) self.plans[self.calls] else .model_unknown;
            self.calls += 1;
            return switch (plan) {
                .candidate => |key| .{ .candidate = try candidate(self.allocator, key) },
                .model_unknown => .{ .failure = .{ .model_unknown = .{ .group = group, .model = model } } },
                .all_unavailable => .{ .failure = .{ .all_unavailable = .{
                    .group = group,
                    .model = model,
                    .retry_after_ms = 0,
                } } },
            };
        }
    };

    const AttemptPlan = enum { switchable, retryable, done };

    /// 按脚本顺序返回尝试结果的桩；脚本耗尽后返回成功。
    const AttemptScript = struct {
        plans: []const AttemptPlan,
        calls: usize = 0,

        fn attempt(self: *AttemptScript, _: *const dispatch.Candidate) anyerror!dispatch.AttemptOutcome {
            const plan: AttemptPlan = if (self.calls < self.plans.len) self.plans[self.calls] else .done;
            self.calls += 1;
            return switch (plan) {
                .switchable => .{ .fatal_but_switchable = .{ .class = dispatch.FailureClass.fatal, .latency_ms = null } },
                .retryable => .{ .retryable = .{ .class = dispatch.FailureClass.retryable, .latency_ms = 1 } },
                .done => .{ .done = .{ .status = 200, .latency_ms = 1 } },
            };
        }
    };

    const ReportSink = struct {
        fn report(_: *ReportSink, _: []const u8, _: dispatch.AttemptReport) void {}
    };

    fn candidate(a: Allocator, key: []const u8) !dispatch.Candidate {
        return .{
            .unit = .{
                .meta = .{
                    .key = try a.dupe(u8, key),
                    .schema_version = 1,
                    .logical_version = 1,
                    .origin = try a.dupe(u8, "test"),
                    .updated_at = .epoch,
                },
                .group = try a.dupe(u8, "g"),
                .public_model = try a.dupe(u8, "m"),
                .channel_key = try a.dupe(u8, key),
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
    }

    fn selectFn(instance: *SelectScript) dispatch.retry.SelectFn {
        return .{ .context = instance, .call_fn = struct {
            fn call(
                context: *anyopaque,
                allocator: Allocator,
                group: []const u8,
                model: []const u8,
                exclude: []const []const u8,
                sticky: ?[]const u8,
                min_context: ?u64,
            ) anyerror!dispatch.dispatcher.SelectionOutcome {
                const self: *SelectScript = @ptrCast(@alignCast(context));
                return self.select(allocator, group, model, exclude, sticky, min_context);
            }
        }.call };
    }

    fn attemptFn(instance: *AttemptScript) dispatch.retry.AttemptFn {
        return .{ .context = instance, .call_fn = struct {
            fn call(context: *anyopaque, selected: *const dispatch.Candidate) anyerror!dispatch.AttemptOutcome {
                const self: *AttemptScript = @ptrCast(@alignCast(context));
                return self.attempt(selected);
            }
        }.call };
    }

    fn reportFn(instance: *ReportSink) dispatch.retry.ReportFn {
        return .{ .context = instance, .call_fn = struct {
            fn call(context: *anyopaque, unit_key: []const u8, attempt_report: dispatch.AttemptReport) void {
                const self: *ReportSink = @ptrCast(@alignCast(context));
                self.report(unit_key, attempt_report);
            }
        }.call };
    }

    test "覆盖 last_switchable 时释放旧副本并移交新候选" {
        const a = std_ct.testing.allocator;
        var select_script = SelectScript{
            .allocator = a,
            .plans = &.{ .{ .candidate = "A" }, .{ .candidate = "B" }, .all_unavailable },
        };
        var attempt_script = AttemptScript{ .plans = &.{ .switchable, .switchable } };
        var reports = ReportSink{};
        var fake = dispatch.FakeTimeControl{};

        const result = try dispatch.runRetryLoop(
            a,
            std_ct.testing.io,
            "g",
            "m",
            dispatch.RetryPolicy{ .max_attempts = 2, .total_budget_ms = 0 },
            null,
            null,
            selectFn(&select_script),
            attemptFn(&attempt_script),
            reportFn(&reports),
            fake.control(),
        );

        // A 被 B 覆盖暂存槽时必须释放；B 移交给调用方，由测试释放。
        try std_ct.testing.expect(result == .value);
        var finished = result.value;
        try std_ct.testing.expectEqualStrings("B", finished.attempt.candidate.unit.meta.key);
        finished.attempt.candidate.deinit(a);
    }

    test "可重试失败会清空并释放暂存的可切换候选" {
        const a = std_ct.testing.allocator;
        var select_script = SelectScript{
            .allocator = a,
            .plans = &.{ .{ .candidate = "A" }, .{ .candidate = "B" }, .all_unavailable },
        };
        var attempt_script = AttemptScript{ .plans = &.{ .switchable, .retryable } };
        var reports = ReportSink{};
        var fake = dispatch.FakeTimeControl{};

        const result = try dispatch.runRetryLoop(
            a,
            std_ct.testing.io,
            "g",
            "m",
            dispatch.RetryPolicy{ .max_attempts = 2, .total_budget_ms = 0 },
            null,
            null,
            selectFn(&select_script),
            attemptFn(&attempt_script),
            reportFn(&reports),
            fake.control(),
        );

        // A 在可重试失败清空暂存槽时释放；最终没有可透传的候选。
        try std_ct.testing.expect(result == .failure);
        try std_ct.testing.expect(result.failure == .all_unavailable);
    }

    test "select 返回 model_unknown 时释放暂存的可切换候选" {
        const a = std_ct.testing.allocator;
        var select_script = SelectScript{
            .allocator = a,
            .plans = &.{ .{ .candidate = "A" }, .model_unknown },
        };
        var attempt_script = AttemptScript{ .plans = &.{.switchable} };
        var reports = ReportSink{};
        var fake = dispatch.FakeTimeControl{};

        const result = try dispatch.runRetryLoop(
            a,
            std_ct.testing.io,
            "g",
            "m",
            dispatch.RetryPolicy{ .max_attempts = 3, .total_budget_ms = 0 },
            null,
            null,
            selectFn(&select_script),
            attemptFn(&attempt_script),
            reportFn(&reports),
            fake.control(),
        );

        // 失败返回路径同样释放暂存候选，而不是把它留在 `last_switchable` 里。
        try std_ct.testing.expect(result == .failure);
        try std_ct.testing.expect(result.failure == .model_unknown);
    }

    test "budget_exhausted 路径释放探测候选" {
        const a = std_ct.testing.allocator;
        var select_script = SelectScript{
            .allocator = a,
            .plans = &.{ .{ .candidate = "A" }, .{ .candidate = "B" }, .{ .candidate = "C" } },
        };
        var attempt_script = AttemptScript{ .plans = &.{.retryable} };
        var reports = ReportSink{};
        var fake = dispatch.FakeTimeControl{};

        const result = try dispatch.runRetryLoop(
            a,
            std_ct.testing.io,
            "g",
            "m",
            dispatch.RetryPolicy{ .max_attempts = 1, .total_budget_ms = 0 },
            null,
            null,
            selectFn(&select_script),
            attemptFn(&attempt_script),
            reportFn(&reports),
            fake.control(),
        );

        // `budgetExhausted` 的探测性 select 仍可能返回候选（C）：必须释放。
        try std_ct.testing.expect(result == .failure);
        try std_ct.testing.expect(result.failure == .budget_exhausted);
    }
};
test {
    std.testing.refAllDecls(test_dispatch_tests_retry_ownership);
}
