//! 窗口化 t-digest 延迟信号表 —— 给 P2C 的决策层提供 p50/p95 之外的分布视图。
//!
//! 每个路由单元（`unit_key`）保留一个 [`WindowedDigest`]，由两个
//! [`Tdigest`](tdigest.Tdigest) 组成 —— `cur` 累计当前窗口样本，`prev` 是上一次窗口
//! 轮换后的快照。查询只读 `prev` 的 p50/p95（O(1) 数据源），避免每次查询都合并；
//! 轮换时无条件 `merge(prev, cur)` 并重置 `cur`。
//!
//! “10s 向下衰减”的 EWMA 峰值延迟语义自然落到窗口轮换上：30s 前的尖峰最多活过
//! 一个 `prev` 窗口就被丢弃 —— 尾部延迟信号因此回答的是“最近 30s 的分布”，而不是
//! “单次标量峰值”。
//!
//! ## 轮换由上报驱动（静默渠道的已知边界）
//!
//! 轮换只在 [`LatencyDigestTable.report`] 被调用时判定，所以**当渠道静默（上游超时/
//! 削峰不再产生延迟样本）时窗口从不轮换，`prev` 快照冻结在最后一次轮换的值**，
//! 而 `weight()` 仍因累计计数而报告“热”。这与既有 `latency_ewma_ms` 的静默语义
//! 一致（“没有样本就没有变化”），不是新的回归；渠道存活由健康分通道判定
//! （`apply_outcome` 降低 `HealthState.ewma_score`），延迟信号不承担该责任。上报
//! 恢复后，下一次 report 触发轮换。
//!
//! 时钟回拨（`now < last_rotate_ms`）时饱和减法得 0，那次不轮换；由于
//! `last_rotate_ms` 只在轮换时前进，时钟恢复后节奏自然恢复。
//!
//! 表的生命周期与锁策略与 [`MemoryHealthTable`](health.MemoryHealthTable) 一致
//! （自旋锁，单线程 panic 不拖垮全部请求）。`report` 从不 panic：即使内层状态异常也
//! 继续记账；`quantiles` 对从未上报的单元返回 null。
//!
//! 装配（设计 §3.3）在灰度键 `gateway.health.digest_enabled` 后面把本表注入
//! `MemoryHealthTable`（`withDigest`）；`digest_enabled = false` 时不挂载，回滚路径
//! 与现状逐字节一致。

const std = @import("std");
const Allocator = std.mem.Allocator;

const gateway_core = @import("gateway_core");

const Clock = @import("root.zig").Clock;
const Tdigest = @import("tdigest.zig").Tdigest;

/// 压缩参数 δ（`Tdigest.init(delta)`）：100，约定的设计值。
const digest_delta: f64 = 100.0;

/// 单个路由单元的窗口化 digest 对。
const WindowedDigest = struct {
    /// 当前窗口累计的样本（权重全为 1）。
    cur: Tdigest,
    /// 上一次轮换的快照（查询的 O(1) 数据源）。首次轮换前为空。
    prev: Tdigest,
    /// 最近一次轮换的时刻（epoch ms）。
    last_rotate_ms: u64,
};

/// 窗口化 t-digest 延迟信号表：每个 `unit_key` 保留“当前窗口 + 上一窗口快照”一对
/// t-digest；查询读上一窗口的 p50/p95。
///
/// 时钟可注入（[`initWithClock`]），轮换语义在测试里确定；生产 [`init`] 用
/// `std.Io` 墙钟。
pub const LatencyDigestTable = struct {
    allocator: Allocator,
    lock: gateway_core.gate.SpinLock = .{},
    /// `unit_key → WindowedDigest`。
    windows: std.StringHashMapUnmanaged(WindowedDigest) = .empty,
    /// 轮换窗口长度（ms）。
    window_ms: u64,
    /// 时钟。
    clock: Clock,

    /// 默认时钟（`std.Io` 墙钟），窗口 30s（与设计 §3.1 的 `W` 对齐），δ = 100。
    pub fn init(allocator: Allocator, io: std.Io) LatencyDigestTable {
        return initWithClock(allocator, .{ .real = io }, 30_000);
    }

    /// 注入确定性时钟与窗口长度（测试）。时钟同时决定何时轮换。
    pub fn initWithClock(allocator: Allocator, clock: Clock, window_ms: u64) LatencyDigestTable {
        return .{ .allocator = allocator, .clock = clock, .window_ms = window_ms };
    }

    pub fn deinit(self: *LatencyDigestTable) void {
        var iterator = self.windows.iterator();
        while (iterator.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.cur.deinit();
            entry.value_ptr.prev.deinit();
        }
        self.windows.deinit(self.allocator);
        self.windows = .empty;
    }

    /// 上报一个延迟样本。`now - last_rotate > window` 时先轮换：`prev` 无条件
    /// `merge` `cur`，`cur` 重置为空 digest，然后 `cur.add(latency)`。
    /// 每个上报过的 `unit_key` 永久保留（从不删除）。从不 panic。
    pub fn report(self: *LatencyDigestTable, unit_key: []const u8, latency_ms: u32) Allocator.Error!void {
        const now = self.clock.nowMs();
        self.lock.lock();
        defer self.lock.unlock();

        // 键必须先复制成表拥有的所有权，再插入哈希表：`getOrPut` 插入的是借用键，
        // 后续复制失败会留下“借用键 + 未初始化值”的坏表项。这里先 dupe，失败时
        // 键还未进入表，`defer` 释放即可；已存在时新键没有被表接管，同样释放。
        const owned_key = try self.allocator.dupe(u8, unit_key);
        var key_taken = false;
        defer if (!key_taken) self.allocator.free(owned_key);

        const gop = try self.windows.getOrPut(self.allocator, owned_key);
        if (!gop.found_existing) {
            key_taken = true;
            gop.value_ptr.* = .{
                .cur = Tdigest.init(self.allocator, digest_delta),
                .prev = Tdigest.init(self.allocator, digest_delta),
                .last_rotate_ms = now,
            };
        }

        const wd = gop.value_ptr;
        if (now -| wd.last_rotate_ms > self.window_ms) {
            // 轮换：prev 吸收 cur（无条件 —— 即使不足 10 个样本也带过去），cur 重置。
            // 此后查询读新的 prev。
            try wd.prev.merge(&wd.cur);
            wd.cur.deinit();
            wd.cur = Tdigest.init(self.allocator, digest_delta);
            wd.last_rotate_ms = now;
        }

        try wd.cur.add(@floatFromInt(latency_ms));
    }

    /// 查询侧 O(1)：只读 `prev` 的 p50/p95（锁内两次 `quantile`，不克隆表、不合并）。
    /// 空的 `prev`（首个窗口、尚未轮换）→ null。从未上报的 `unit_key` → null。
    pub fn quantiles(self: *LatencyDigestTable, unit_key: []const u8) ?Quantiles {
        const with_weight = self.quantilesWithWeight(unit_key) orelse return null;
        return .{ .p50 = with_weight.p50, .p95 = with_weight.p95 };
    }

    /// 冷启动阈值用的总样本权重：`prev.count + cur.count`（对齐
    /// `HealthSetting.min_requests`）。从未上报的 `unit_key` → 0。
    pub fn weight(self: *LatencyDigestTable, unit_key: []const u8) f64 {
        self.lock.lock();
        defer self.lock.unlock();
        const wd = self.windows.getPtr(unit_key) orelse return 0.0;
        return wd.prev.count() + wd.cur.count();
    }

    /// 一次加锁取出 p50/p95/样本权重（热路径；替代 `quantiles()` + `weight()` 两次
    /// 调用）。空的 prev / 从未上报 → null（语义同 `quantiles`）。
    pub fn quantilesWithWeight(self: *LatencyDigestTable, unit_key: []const u8) ?QuantilesWithWeight {
        self.lock.lock();
        defer self.lock.unlock();
        const wd = self.windows.getPtr(unit_key) orelse return null;
        if (wd.prev.isEmpty()) return null;
        return .{
            .p50 = wd.prev.quantile(0.5) orelse return null,
            .p95 = wd.prev.quantile(0.95) orelse return null,
            .weight = wd.prev.count() + wd.cur.count(),
        };
    }
};

pub const Quantiles = struct { p50: f64, p95: f64 };
pub const QuantilesWithWeight = struct { p50: f64, p95: f64, weight: f64 };

const __colocated_test_namespace = @This();

// ---- 就近放置的测试，来源 dispatch/tests/health_digest_window.zig ----
const test_dispatch_tests_health_digest_window = struct {
    // 窗口化 digest 轮换、双写，以及合并/拆分接口的一致性。

    const std_ct = @import("std");

    const dispatch = @import("root.zig");

    const window_ms: u64 = 30_000;

    fn digest(now: *const u64) dispatch.LatencyDigestTable {
        return dispatch.LatencyDigestTable.initWithClock(std_ct.testing.allocator, dispatch.Clock.fixed(now), window_ms);
    }

    test "首个窗口无分位数但权重计入当前样本" {
        var now: u64 = 1_000_000;
        var d = digest(&now);
        defer d.deinit();
        for ([_]u32{ 10, 20, 30 }) |value| try d.report("u", value);
        try std_ct.testing.expect(d.quantiles("u") == null);
        try std_ct.testing.expectEqual(@as(f64, 3), d.weight("u"));
    }

    test "轮换后分位数来自 prev 窗口" {
        var now: u64 = 0;
        var d = digest(&now);
        defer d.deinit();
        for (0..10) |_| try d.report("u", 100);
        try std_ct.testing.expect(d.quantiles("u") == null);
        now = window_ms + 1;
        try d.report("u", 1);
        const q = d.quantiles("u").?;
        try std_ct.testing.expectEqual(@as(f64, 100), q.p50);
        try std_ct.testing.expectEqual(@as(f64, 100), q.p95);
    }

    test "cur 窗口的尖峰在下一窗口可见" {
        var now: u64 = 0;
        var d = digest(&now);
        defer d.deinit();
        for (0..10) |_| try d.report("u", 10);
        now = window_ms + 1;
        try d.report("u", 10);
        try d.report("u", 5_000);
        try std_ct.testing.expectEqual(@as(f64, 10), d.quantiles("u").?.p95);
        now = 2 * window_ms + 2;
        try d.report("u", 10);
        try std_ct.testing.expect(d.quantiles("u").?.p95 > 10);
    }

    test "未上报单元的分位数为 null、权重为零" {
        var now: u64 = 0;
        var d = digest(&now);
        defer d.deinit();
        try std_ct.testing.expect(d.quantiles("ghost") == null);
        try std_ct.testing.expectEqual(@as(f64, 0), d.weight("ghost"));
    }

    test "旧窗口尖峰在下次轮换后被稀释" {
        var now: u64 = 0;
        var d = digest(&now);
        defer d.deinit();
        for (0..25) |index| try d.report("u", @intCast(10 + index % 20));
        for (0..25) |_| try d.report("u", 5_000);
        now = window_ms + 1;
        try d.report("u", 10);
        const spike = d.quantiles("u").?.p95;
        try std_ct.testing.expect(spike > 4_000);
        for (0..2_000) |index| try d.report("u", @intCast(10 + index % 20));
        now = 2 * window_ms + 2;
        try d.report("u", 10);
        const washed = d.quantiles("u").?.p95;
        try std_ct.testing.expect(washed < 100 and washed < spike);
    }

    test "合并与拆分接口逐项结果一致" {
        var now: u64 = 0;
        var d = digest(&now);
        defer d.deinit();
        try std_ct.testing.expect(d.quantilesWithWeight("ghost") == null);
        for ([_]u32{ 10, 20, 30 }) |value| try d.report("u", value);
        try std_ct.testing.expect(d.quantilesWithWeight("u") == null);
        now = window_ms + 1;
        try d.report("u", 40);
        const q = d.quantilesWithWeight("u").?;
        const split = d.quantiles("u").?;
        try std_ct.testing.expectEqual(split.p50, q.p50);
        try std_ct.testing.expectEqual(split.p95, q.p95);
        try std_ct.testing.expectEqual(d.weight("u"), q.weight);
    }
};
test {
    std.testing.refAllDecls(test_dispatch_tests_health_digest_window);
}
