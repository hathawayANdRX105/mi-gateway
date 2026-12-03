//! 每渠道在飞 token 记账 + 分钟级 token 滑动窗口 —— P2C 负载因子的 token 侧信号源。
//!
//! ## 软预算语义
//!
//! 本结构是**软预算**：`preclaim` 只记账、从不拒绝（允许瞬时超卖）。真正的“拒绝”来自
//! [`TokenBudgetState.admitWindow`] 的分钟滑动窗口检查（只有窗口满时才拒）；计数器
//! 自身从不拒绝。拒绝活在**窗口检查**里，不在计数器里。
//!
//! ## 三个信号
//!
//! - `inflight`：每渠道估计的在飞 token（`preclaim` 加，`TokenHandle.deinit` /
//!   `settleActual` 还），RAII 保证没有路径泄漏；
//! - `ema`：每渠道实测 completion 的指数移动平均（`settleActual` 以 α=0.3 校准），
//!   初值 [`COMPLETION_EMA_INIT`]；
//! - `caps`：每渠道 token 上限（TPM），`0` = 无限（与渠道并发上限同一装配约定）；
//!   没有覆盖的渠道回落到 `global_default`。
//!
//! 形态对齐 `gateway_gate::concurrency::ConcurrencyState`（哈希表 + 原子），无后台
//! 线程；时钟与 `ratelimit` 一致（默认墙钟，测试用 `initWithClock` 注入确定性毫秒）。
//!
//! 热路径避免克隆共享状态：`preclaim` / `inflight` / `load` 走表项 + 原子读；
//! RAII 句柄只持有指向共享计数器的指针（对应 `OwnedSemaphorePermit`）。

const std = @import("std");
const Allocator = std.mem.Allocator;

const gateway_core = @import("gateway_core");

const Clock = @import("root.zig").Clock;
const ratelimit = @import("ratelimit.zig");
const RateLimitSpec = ratelimit.RateLimitSpec;
const SlidingWindow = ratelimit.SlidingWindow;

/// 初始 completion EMA（无实测时用于估算输出 token 量）。
pub const completion_ema_init: u64 = 512;

/// token 窗口固定 60s（TPM = tokens/minute）。
const window_ms: u64 = 60_000;

/// 每渠道在飞 token 计数器 + 分钟 token 滑动窗口。跨请求共享。
///
/// 每个方法都取 `*self`（内部哈希表分片 + 原子计数）；热路径不取全局锁，
/// 只为表项/句柄分配键串。
pub const TokenBudgetState = struct {
    allocator: Allocator,
    lock: gateway_core.gate.SpinLock = .{},
    /// `channel_key` → token 上限（TPM）。`0` 不注册；未注册 = 无限。
    caps: std.StringHashMapUnmanaged(u64) = .empty,
    /// `channel_key` → 估计在飞 token（指针共享，RAII 句柄可从别处归还）。
    inflight_map: std.StringHashMapUnmanaged(*std.atomic.Value(u64)) = .empty,
    /// `channel_key` → 实测 completion EMA（初值 [`COMPLETION_EMA_INIT`]）。
    ema: std.StringHashMapUnmanaged(*std.atomic.Value(u64)) = .empty,
    /// 分钟级 token 滑动窗口（`admitWindow` 用；weight = 估算 token 数）。
    window: SlidingWindow,
    /// 全局默认 token 上限（`setGlobalDefault` 安装，`0` = 无限）。
    global_default: std.atomic.Value(u64) = .init(0),
    /// 时钟（默认墙钟 / `initWithClock` 注入）。
    clock: Clock,

    /// 默认时钟。默认上限为 `0`。
    pub fn init(allocator: Allocator, io: std.Io) *TokenBudgetState {
        return initWithClock(allocator, io, .{ .real = io });
    }

    /// 注入确定性时钟（测试）。同一个时钟也喂给内部 token 滑动窗口。
    pub fn initWithClock(allocator: Allocator, io: std.Io, clock: Clock) *TokenBudgetState {
        const self = allocator.create(TokenBudgetState) catch @panic("out of memory");
        self.* = .{
            .allocator = allocator,
            .window = SlidingWindow.initWithClock(allocator, clock),
            .clock = clock,
        };
        _ = io;
        return self;
    }

    pub fn deinit(self: *TokenBudgetState) void {
        var cap_iterator = self.caps.iterator();
        while (cap_iterator.next()) |entry| self.allocator.free(entry.key_ptr.*);
        self.caps.deinit(self.allocator);
        self.caps = .empty;
        self.freeCounterMap(&self.inflight_map);
        self.freeCounterMap(&self.ema);
        self.window.deinit();
    }

    fn freeCounterMap(self: *TokenBudgetState, map: *std.StringHashMapUnmanaged(*std.atomic.Value(u64))) void {
        var iterator = map.iterator();
        while (iterator.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.destroy(entry.value_ptr.*);
        }
        map.deinit(self.allocator);
        map.* = .empty;
    }

    /// 设置全局默认 token 上限（TPM）。`0` = 无限。装配时在逐渠道 `registerChannel`
    /// 之前调用（没有覆盖的渠道回落到这个值）。
    pub fn setGlobalDefault(self: *TokenBudgetState, tpm: u64) void {
        self.global_default.store(tpm, .monotonic);
    }

    /// 当前全局默认 token 上限（`0` = 无限）。
    pub fn globalDefault(self: *TokenBudgetState) u64 {
        return self.global_default.load(.monotonic);
    }

    /// 注册渠道 token 上限（TPM）。`cap == 0` ⇒ 不注册（`0 = 无限` 约定）。重复注册
    /// 幂等（同一键以新值覆盖，支持热重载快照）。
    pub fn registerChannel(self: *TokenBudgetState, channel_key: []const u8, capacity: u64) Allocator.Error!void {
        if (capacity == 0) {
            // 显式 0 = 无限，且要清掉热重载前的旧覆盖值，让它重新跟随全局默认。
            self.unregisterChannel(channel_key);
            return;
        }
        self.lock.lock();
        defer self.lock.unlock();
        if (self.caps.getPtr(channel_key)) |slot| {
            slot.* = capacity;
            return;
        }
        // 先 dupe 出表拥有的键，再插入：若先 getOrPut 后 dupe，dupe 失败会在表里
        // 留下指向调用方内存的借用键。
        const owned = try self.allocator.dupe(u8, channel_key);
        errdefer self.allocator.free(owned);
        try self.caps.put(self.allocator, owned, capacity);
    }

    /// 注销渠道上限。热重载删除渠道时调用，避免陈旧表项长期累积。
    pub fn unregisterChannel(self: *TokenBudgetState, channel_key: []const u8) void {
        self.lock.lock();
        if (self.caps.fetchRemove(channel_key)) |removed| self.allocator.free(removed.key);
        self.lock.unlock();
    }

    /// 渠道 token 上限：先看每渠道覆盖，否则 [`globalDefault`]；`0` = 无限。显式的
    /// `tpm_limit = 0` 不注册，所以它同样跟随全局默认（目录无法表达“覆盖为无限”）。
    pub fn cap(self: *TokenBudgetState, channel_key: []const u8) u64 {
        self.lock.lock();
        defer self.lock.unlock();
        return self.caps.get(channel_key) orelse self.global_default.load(.monotonic);
    }

    /// 渠道当前估计在飞 token（未注册/无在飞 = `0`）。
    pub fn inflight(self: *TokenBudgetState, channel_key: []const u8) u64 {
        self.lock.lock();
        defer self.lock.unlock();
        const counter = self.inflight_map.get(channel_key) orelse return 0;
        return counter.load(.monotonic);
    }

    /// 渠道当前在飞 token 占用：`Some(min(1.0, inflight / cap))`；`cap == 0`（无覆盖
    /// 且无全局默认）⇒ null。P2C 据此折扣即将打满 TPM 的渠道。
    pub fn load(self: *TokenBudgetState, channel_key: []const u8) ?f64 {
        const channel_cap = self.cap(channel_key);
        if (channel_cap == 0) return null;
        const ratio = @as(f64, @floatFromInt(self.inflight(channel_key))) / @as(f64, @floatFromInt(channel_cap));
        return @min(1.0, ratio);
    }

    /// 渠道实测 completion EMA；无观测 = [`COMPLETION_EMA_INIT`]。
    pub fn completionEma(self: *TokenBudgetState, channel_key: []const u8) u64 {
        self.lock.lock();
        defer self.lock.unlock();
        const counter = self.ema.get(channel_key) orelse return completion_ema_init;
        return counter.load(.monotonic);
    }

    /// 分钟级 token 窗口检查：该渠道在 60s 内累计的估算 token 是否还有空间。
    /// `cap == 0`（没有生效上限）⇒ 直接通过（true）；否则委托
    /// [`SlidingWindow.admitsWeighted`]（weight = 估算 token 数，严格侧拒绝超限）。
    pub fn admitWindow(self: *TokenBudgetState, channel_key: []const u8, est_tokens: u64) Allocator.Error!bool {
        const channel_cap = self.cap(channel_key);
        if (channel_cap == 0) return true;
        const spec = RateLimitSpec{ .requests = channel_cap, .window_ms = window_ms };
        return self.window.admitsWeighted(channel_key, spec, est_tokens, self.clock.nowMs());
    }

    /// 结算时补记预占之后新增的 token；不执行准入判断。
    pub fn recordUsage(self: *TokenBudgetState, channel_key: []const u8, tokens: u64) Allocator.Error!void {
        if (tokens == 0) return;
        const channel_cap = self.cap(channel_key);
        if (channel_cap == 0) return;
        const spec = RateLimitSpec{ .requests = channel_cap, .window_ms = window_ms };
        return self.window.recordWeighted(channel_key, spec, tokens, self.clock.nowMs());
    }

    /// 预占该渠道的估计在飞 token 并返回 RAII 句柄。句柄释放时归还“当前持有”的量
    /// （未结算 = 估计值，结算后 = 实测总量）；没有路径泄漏。
    pub fn preclaim(self: *TokenBudgetState, channel_key: []const u8, est_tokens: u64) Allocator.Error!TokenHandle {
        self.lock.lock();
        defer self.lock.unlock();

        const inflight_counter = try self.sharedCounter(&self.inflight_map, channel_key, 0);
        const ema_counter = try self.sharedCounter(&self.ema, channel_key, completion_ema_init);

        // 先完成唯一可能失败的分配，再动原子计数：dupe 失败时没有在飞量需要回滚。
        const owned_key = try self.allocator.dupe(u8, channel_key);

        _ = inflight_counter.fetchAdd(est_tokens, .monotonic);

        return .{
            .allocator = self.allocator,
            .budget = self,
            .channel_key = owned_key,
            .inflight = inflight_counter,
            .ema = ema_counter,
            .held = std.atomic.Value(u64).init(est_tokens),
        };
    }

    /// 取（必要时惰性创建）该渠道的共享计数器；`init` 只在创建表项时生效。
    /// 调用方必须持有 `lock`。
    fn sharedCounter(
        self: *TokenBudgetState,
        counters: *std.StringHashMapUnmanaged(*std.atomic.Value(u64)),
        channel_key: []const u8,
        initial: u64,
    ) Allocator.Error!*std.atomic.Value(u64) {
        if (counters.get(channel_key)) |counter| return counter;
        const owned_key = try self.allocator.dupe(u8, channel_key);
        errdefer self.allocator.free(owned_key);
        const counter = try self.allocator.create(std.atomic.Value(u64));
        errdefer self.allocator.destroy(counter);
        counter.* = std.atomic.Value(u64).init(initial);
        try counters.put(self.allocator, owned_key, counter);
        return counter;
    }
};

/// 在飞 token 预占句柄（RAII）。
///
/// - `preclaim` 时 `held = est`；释放句柄时从渠道在飞计数中减去 `est`；
/// - 中途 `settleActual` 提交实测总量后 `held = actual_total`，且在飞增量已双向
///   调整（减法永远 ≤ 本句柄贡献的份额，不会下溢）；释放时减 `actual_total`，
///   并把实测 completion 以 α=0.3 喂给 EMA；
/// - 幂等：第二次 `settleActual` 直接返回，不重复记账。
///
/// `channel_key` 公开（转发层按它归因）；其余字段私有。
pub const TokenHandle = struct {
    allocator: Allocator,
    budget: *TokenBudgetState,
    /// 本句柄所属渠道键（拥有）。
    channel_key: []const u8,
    inflight: *std.atomic.Value(u64),
    ema: *std.atomic.Value(u64),
    /// 当前持有量：`preclaim` 时是估计值，`settleActual` 后是实测总量。
    held: std.atomic.Value(u64),
    /// 结算幂等标记：置位后 `settleActual` / 释放不再重复喂 EMA 或重复计数。
    settled: std.atomic.Value(bool) = .init(false),

    /// 提交实测值，校准在飞计数与 completion EMA。幂等（第二次调用直接返回）。
    ///
    /// - 在飞增量双向调整：`actual_total > held` 相加，`< held` 相减（减法永远 ≤
    ///   本句柄的份额，不会下溢）；归一化后本句柄对渠道在飞计数的贡献 =
    ///   `actual_total`（释放时再减一次，净零）；
    /// - completion EMA 以 α=0.3 喂入 `actual_completion`：`ema = 0.3·sample +
    ///   0.7·old`（整数形式 `(old·7 + sample·3) / 10`，全部饱和）。
    pub fn settleActual(self: *TokenHandle, actual_total: u64, actual_completion: u64) void {
        if (self.settled.swap(true, .seq_cst)) return;
        const held = self.held.load(.seq_cst);
        if (actual_total > held) {
            // 预占时已经记过 estimate；这里只补差额，避免 prompt 被重复计算。
            self.budget.recordUsage(self.channel_key, actual_total - held) catch {};
        }
        if (actual_total >= held) {
            _ = self.inflight.fetchAdd(actual_total - held, .monotonic);
        } else {
            _ = self.inflight.fetchSub(held - actual_total, .monotonic);
        }
        self.held.store(actual_total, .seq_cst);

        const old = self.ema.load(.monotonic);
        const next = (old *| 7 +| actual_completion *| 3) / 10;
        self.ema.store(next, .monotonic);
    }

    /// 释放句柄：归还“当前持有”的量（结算后是实测总量）—— 没有路径泄漏。
    pub fn deinit(self: *TokenHandle) void {
        const held = self.held.load(.seq_cst);
        if (held > 0) _ = self.inflight.fetchSub(held, .monotonic);
        self.allocator.free(self.channel_key);
    }
};

const __colocated_test_namespace = @This();

// ---- 就近放置的测试，来源 dispatch/tests/token_budget.zig ----
const test_dispatch_tests_token_budget = struct {
    // token 预占、实测结算、EMA、滑动窗口与并发测试。

    const std_ct = @import("std");

    const dispatch = @import("root.zig");

    fn destroy(state: *dispatch.TokenBudgetState) void {
        const allocator = state.allocator;
        state.deinit();
        allocator.destroy(state);
    }

    test "preclaim 增加 inflight，释放句柄后全部归还" {
        const state = dispatch.TokenBudgetState.init(std_ct.testing.allocator, std_ct.testing.io);
        defer destroy(state);
        var handle = try state.preclaim("ch", 100);
        try std_ct.testing.expectEqual(@as(u64, 100), state.inflight("ch"));
        handle.deinit();
        try std_ct.testing.expectEqual(@as(u64, 0), state.inflight("ch"));
    }

    test "settleActual 实测少于预占时扣回差额" {
        const state = dispatch.TokenBudgetState.init(std_ct.testing.allocator, std_ct.testing.io);
        defer destroy(state);
        var handle = try state.preclaim("ch", 100);
        handle.settleActual(40, 20);
        try std_ct.testing.expectEqual(@as(u64, 40), state.inflight("ch"));
        handle.deinit();
        try std_ct.testing.expectEqual(@as(u64, 0), state.inflight("ch"));
    }

    test "settleActual 实测多于预占时补记差额且重复结算幂等" {
        const state = dispatch.TokenBudgetState.init(std_ct.testing.allocator, std_ct.testing.io);
        defer destroy(state);
        var handle = try state.preclaim("ch", 40);
        handle.settleActual(100, 80);
        handle.settleActual(100, 80);
        try std_ct.testing.expectEqual(@as(u64, 100), state.inflight("ch"));
        handle.deinit();
        try std_ct.testing.expectEqual(@as(u64, 0), state.inflight("ch"));
    }

    test "completion EMA 使用初值并向样本值收敛" {
        const state = dispatch.TokenBudgetState.init(std_ct.testing.allocator, std_ct.testing.io);
        defer destroy(state);
        try std_ct.testing.expectEqual(dispatch.completion_ema_init, state.completionEma("ch"));
        var handle = try state.preclaim("ch", 40);
        handle.settleActual(100, 100);
        try std_ct.testing.expectEqual(@as(u64, 388), state.completionEma("ch"));
        handle.deinit();
    }

    test "未注册渠道不限流，注册渠道超限拒绝并到期恢复" {
        var now: u64 = 1_000_000;
        const state = dispatch.TokenBudgetState.initWithClock(std_ct.testing.allocator, std_ct.testing.io, dispatch.Clock.fixed(&now));
        defer destroy(state);
        try std_ct.testing.expect(try state.admitWindow("ch", 1_000_000));
        try state.registerChannel("limited", 100);
        try std_ct.testing.expect(try state.admitWindow("limited", 60));
        try std_ct.testing.expect(!try state.admitWindow("limited", 50));
        now += 60_001;
        try std_ct.testing.expect(try state.admitWindow("limited", 50));
    }

    test "未注册渠道遵循全局默认上限" {
        var now: u64 = 1_000_000;
        const state = dispatch.TokenBudgetState.initWithClock(std_ct.testing.allocator, std_ct.testing.io, dispatch.Clock.fixed(&now));
        defer destroy(state);
        state.setGlobalDefault(100);
        try std_ct.testing.expect(try state.admitWindow("ch", 60));
        try std_ct.testing.expect(!try state.admitWindow("ch", 50));
    }

    test "settleActual 补记 completion 后立即触发 TPM 上限" {
        var now: u64 = 1_000_000;
        const state = dispatch.TokenBudgetState.initWithClock(std_ct.testing.allocator, std_ct.testing.io, dispatch.Clock.fixed(&now));
        defer destroy(state);
        state.setGlobalDefault(100);
        try std_ct.testing.expect(try state.admitWindow("ch", 10));
        var handle = try state.preclaim("ch", 10);
        handle.settleActual(1_010, 1_000);
        handle.deinit();
        try std_ct.testing.expect(!try state.admitWindow("ch", 1));
    }

    /// 并发 preclaim/settle/drop 的工作线程，用于验证没有泄漏。
    const TokenBudgetWorker = struct {
        fn run(budget: *dispatch.TokenBudgetState) void {
            for (0..200) |_| {
                var handle = budget.preclaim("ch", 10) catch return;
                handle.settleActual(8, 4);
                handle.deinit();
            }
        }
    };

    test "并发 preclaim、settleActual、deinit 无泄漏" {
        const state = dispatch.TokenBudgetState.init(std_ct.testing.allocator, std_ct.testing.io);
        defer destroy(state);
        var threads: [8]std_ct.Thread = undefined;
        for (&threads) |*thread| thread.* = try std_ct.Thread.spawn(.{}, TokenBudgetWorker.run, .{state});
        for (threads) |thread| thread.join();
        try std_ct.testing.expectEqual(@as(u64, 0), state.inflight("ch"));
    }
};
test {
    std.testing.refAllDecls(test_dispatch_tests_token_budget);
}
