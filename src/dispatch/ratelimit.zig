//! 纯内存滑动窗口限流 —— 按单元（`RouteUnit`）的请求速率保护。
//!
//! 参考实现：wildtoken `internal/ratelimit/{limiter.go,parser.go}`：按 key 的每秒分桶
//! 计数；窗口起点向下取整到整秒，分桶计数 ≥ 限额即拒绝；兜底永远偏严格（宁可多拒
//! 一个，也不放过本应拒绝的请求）。
//!
//! 设计取舍：
//! - 没有后台清理线程；admits 路径顺带清理早于 `now - 2h` 的分桶（避免长尾 key
//!   的残留内存，也把定时器故障挡在热路径之外）。
//! - 时钟处理与 health 一致：默认墙钟；`initWithClock` 在测试里注入确定性毫秒。
//! - 空 spec / 无 spec = 不限制；配置里省略它零成本（select 路径在跑限流检查前先看
//!   限额表是否为空）。

const std = @import("std");
const Allocator = std.mem.Allocator;

const gateway_core = @import("gateway_core");

const Clock = @import("root.zig").Clock;

/// 解析后的限流规格 —— `window_ms` 毫秒内 `requests` 个请求。
pub const RateLimitSpec = struct {
    requests: u64,
    window_ms: u64,

    /// 语法 `^(\d+)([kM])?/(\d+)?([smhd])$`：
    ///   - `100/s`  → 100 请求 / 1s
    ///   - `200/5m` → 200 请求 / 5min
    ///   - `10000/d`→ 10000 请求 / 24h
    ///   - `200k/1m`→ 200000 token / 60s（k = 1e3，M = 1e6）
    ///
    /// 空串与非法串都返回 null：调用方无法区分“不限流”与“配置写错”。写时校验由配置
    /// 层负责（与 wildtoken 的写时 `NormalizeRateLimit` 一致）；热路径只关心限额是否
    /// 存在。`requests == 0` 或 `mult == 0` 也被拒绝；量级后缀只缩放请求数，所以
    /// `0k` / `0M` 仍得 null。
    pub fn parse(text: []const u8) ?RateLimitSpec {
        if (text.len == 0) return null;
        const bytes = text;
        // 请求数：\d+
        const req_end = digitsEnd(bytes, 0);
        if (req_end == 0) return null;
        var requests = std.fmt.parseInt(u64, bytes[0..req_end], 10) catch return null;
        var i = req_end;
        // 可选量级后缀 k/M：200k = 200000，1M = 1000000（k = 1e3，M = 1e6）。
        const suffix_factor: u64 = if (i < bytes.len and bytes[i] == 'k')
            1_000
        else if (i < bytes.len and bytes[i] == 'M')
            1_000_000
        else
            1;
        if (suffix_factor != 1) i += 1;
        requests = std.math.mul(u64, requests, suffix_factor) catch return null;
        if (requests == 0) return null;
        // '/'
        if (i >= bytes.len or bytes[i] != '/') return null;
        i += 1;
        // 可选倍数：\d*
        const mult_end = digitsEnd(bytes, i);
        const mult: u64 = if (mult_end > i)
            std.fmt.parseInt(u64, bytes[i..mult_end], 10) catch return null
        else
            1;
        if (mult == 0) return null;
        i = mult_end;
        // 单位：单个 [smhd] 字符
        if (i >= bytes.len) return null;
        const unit = bytes[i];
        if (i + 1 != bytes.len) return null; // 必须正好在单位处结束
        const base_ms: u64 = switch (unit) {
            's' => 1_000,
            'm' => 60_000,
            'h' => 3_600_000,
            'd' => 86_400_000,
            else => return null,
        };
        return .{ .requests = requests, .window_ms = std.math.mul(u64, base_ms, mult) catch return null };
    }
};

/// 从 `start` 起扫描连续 ASCII 数字，返回数字串的结束下标（没有数字时 == start）。
fn digitsEnd(bytes: []const u8, start: usize) usize {
    var end = start;
    while (end < bytes.len and bytes[end] >= '0' and bytes[end] <= '9') end += 1;
    return end;
}

/// 单个 key 的分桶：unix 秒 → 该秒内累计计数，按秒升序保存。
const Bucket = struct { sec: i64, count: u64 };

/// 单个 key 的分桶列表（有序数组；窗口内通常只有几秒，线性扫描足够）。
const Buckets = struct {
    items: std.ArrayListUnmanaged(Bucket) = .empty,

    fn deinit(self: *Buckets, allocator: Allocator) void {
        self.items.deinit(allocator);
        self.items = .empty;
    }

    fn isEmpty(self: *const Buckets) bool {
        return self.items.items.len == 0;
    }

    fn firstSec(self: *const Buckets) ?i64 {
        if (self.items.items.len == 0) return null;
        return self.items.items[0].sec;
    }

    /// 删除 `sec < cutoff` 的分桶（保持升序）。
    fn pruneBefore(self: *Buckets, allocator: Allocator, cutoff: i64) void {
        var keep: usize = 0;
        while (keep < self.items.items.len and self.items.items[keep].sec < cutoff) keep += 1;
        if (keep == 0) return;
        std.mem.copyForwards(Bucket, self.items.items[0 .. self.items.items.len - keep], self.items.items[keep..]);
        self.items.shrinkRetainingCapacity(self.items.items.len - keep);
        _ = allocator;
    }

    /// `[start_s, now_s]` 区间内的计数和。
    fn sumInRange(self: *const Buckets, start_s: i64, now_s: i64) u64 {
        var total: u64 = 0;
        for (self.items.items) |bucket| {
            if (bucket.sec < start_s) continue;
            if (bucket.sec > now_s) break;
            total +|= bucket.count;
        }
        return total;
    }

    fn add(self: *Buckets, allocator: Allocator, sec: i64, weight: u64) Allocator.Error!void {
        // 分桶按秒升序：从尾部找 insertion point（常见情况就是最后一条）。
        var index = self.items.items.len;
        while (index > 0 and self.items.items[index - 1].sec > sec) index -= 1;
        if (index > 0 and self.items.items[index - 1].sec == sec) {
            self.items.items[index - 1].count +|= weight;
            return;
        }
        try self.items.insert(allocator, index, .{ .sec = sec, .count = weight });
    }
};

/// 纯内存滑动窗口限流器 —— 每 Pod 一份，不跨节点同步。
///
/// `admits` 接受显式 `now_ms`，测试可以注入；生产可用 [`init`]（默认系统时钟）或
/// [`initWithClock`]（确定性时钟）。
pub const SlidingWindow = struct {
    allocator: Allocator,
    lock: gateway_core.gate.SpinLock = .{},
    limits: std.StringHashMapUnmanaged(Buckets) = .empty,
    clock: Clock,

    pub fn init(allocator: Allocator, io: std.Io) SlidingWindow {
        return initWithClock(allocator, .{ .real = io });
    }

    /// 时钟注入（确定性测试）。
    pub fn initWithClock(allocator: Allocator, clock: Clock) SlidingWindow {
        return .{ .allocator = allocator, .clock = clock };
    }

    pub fn deinit(self: *SlidingWindow) void {
        var iterator = self.limits.iterator();
        while (iterator.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit(self.allocator);
        }
        self.limits.deinit(self.allocator);
        self.limits = .empty;
    }

    /// 判断 + 记账（带权重）：限额内放行并加 `weight`；超限返回 false 且不记账。
    ///
    /// `spec == null` 永远放行（配置层短路，零成本）。`weight == 0` 是无成本请求 ——
    /// 放行且从不记账。严格侧兜底：`current + weight > requests` 即拒绝（宁可多拒
    /// 一个，也不放过本应拒绝的请求）；`weight == 1` 时与 [`admits`] 逐字节一致。
    pub fn admitsWeighted(
        self: *SlidingWindow,
        key: []const u8,
        spec: ?RateLimitSpec,
        weight: u64,
        now_ms: u64,
    ) Allocator.Error!bool {
        const s = spec orelse return true;
        if (!(s.requests > 0 and s.window_ms > 0)) return true;
        if (weight == 0) return true;

        // now_ms / 1000 ≤ u64::MAX / 1000 < i64::MAX，转换不会回绕。
        const now_secs: i64 = @intCast(now_ms / 1000);
        // window_ms / 1000 ≥ 1 且 ≤ u64::MAX / 1000 < i64::MAX，转换不会回绕。
        const window_s: i64 = @intCast(@max(s.window_ms / 1000, 1));
        // 窗口起点：包含当前秒，向前覆盖 window_s 个整秒分桶。
        // start = now_s - window_s + 1；严格侧规则：区间内分桶加 weight ≤ requests 才放行。
        const start_s = now_secs - window_s + 1;

        self.lock.lock();
        defer self.lock.unlock();

        const buckets = try self.bucketsFor(key, now_secs, window_s);

        const current_count = buckets.sumInRange(start_s, now_secs);
        if (current_count +| weight > s.requests) return false;

        try buckets.add(self.allocator, now_secs, weight);

        return true;
    }

    /// 只记账、不执行准入判断。用于结算时补记预占之后新增的 token。
    pub fn recordWeighted(
        self: *SlidingWindow,
        key: []const u8,
        spec: ?RateLimitSpec,
        weight: u64,
        now_ms: u64,
    ) Allocator.Error!void {
        const s = spec orelse return;
        if (!(s.requests > 0 and s.window_ms > 0) or weight == 0) return;
        const now_secs: i64 = @intCast(now_ms / 1000);
        const window_s: i64 = @intCast(@max(s.window_ms / 1000, 1));
        self.lock.lock();
        defer self.lock.unlock();
        const buckets = try self.bucketsFor(key, now_secs, window_s);
        try buckets.add(self.allocator, now_secs, weight);
    }

    /// 调用方必须持有 `self.lock`。
    fn bucketsFor(self: *SlidingWindow, key: []const u8, now_secs: i64, window_s: i64) Allocator.Error!*Buckets {
        if (self.limits.getPtr(key) == null) {
            const owned = try self.allocator.dupe(u8, key);
            errdefer self.allocator.free(owned);
            try self.limits.put(self.allocator, owned, .{});
        }
        const buckets = self.limits.getPtr(key).?;
        const cutoff = now_secs - @max(window_s, 7200);
        if (buckets.firstSec()) |first| {
            if (first < cutoff) buckets.pruneBefore(self.allocator, cutoff);
        }
        return buckets;
    }

    /// 判断 + 记账：限额内放行并 +1；超限返回 false 且不递增。
    pub fn admits(
        self: *SlidingWindow,
        key: []const u8,
        spec: ?RateLimitSpec,
        now_ms: u64,
    ) Allocator.Error!bool {
        return self.admitsWeighted(key, spec, 1, now_ms);
    }

    /// 测试辅助：从内部时钟读 `now_ms` 再调用 admits。
    pub fn admitsNow(self: *SlidingWindow, key: []const u8, spec: ?RateLimitSpec) Allocator.Error!bool {
        return self.admits(key, spec, self.clock.nowMs());
    }

    /// 当前为某 key 保留的秒分桶数（观测/测试；生产不需要）。
    pub fn bucketCount(self: *SlidingWindow, key: []const u8) usize {
        self.lock.lock();
        defer self.lock.unlock();
        const buckets = self.limits.getPtr(key) orelse return 0;
        return buckets.items.items.len;
    }
};

const __colocated_test_namespace = @This();

// ---- 就近放置的测试，来源 dispatch/tests/concurrency.zig ----
const test_dispatch_tests_concurrency = struct {
    // 调度行为测试共用的真实目录测试夹具。

    const std_ct = @import("std");

    const dispatch = @import("root.zig");

    const gateway_core_ct = @import("gateway_core");

    pub fn emptySnapshot(a: std_ct.mem.Allocator) !*dispatch.Snapshot {
        const snapshot = try a.create(dispatch.Snapshot);
        snapshot.* = .init(a);
        return snapshot;
    }

    /// 为 `group/model` 创建一个启用的 OpenAI 渠道和一条启用的路由。
    pub fn snapshotOne(a: std_ct.mem.Allocator, group: []const u8, model: []const u8) !*dispatch.Snapshot {
        const snapshot = try emptySnapshot(a);
        const channel = try a.create(gateway_core_ct.ChannelRecord);
        const groups = try a.alloc([]const u8, 1);
        groups[0] = try a.dupe(u8, group);
        channel.* = .{
            .meta = .{
                .key = try a.dupe(u8, "channel-1"),
                .schema_version = 1,
                .logical_version = 1,
                .origin = try a.dupe(u8, "test"),
                .updated_at = .epoch,
            },
            .name = try a.dupe(u8, "Channel One"),
            .provider_type = try a.dupe(u8, "openai"),
            .base_url = try a.dupe(u8, "https://upstream.example"),
            .keys = try a.alloc(gateway_core_ct.ChannelKey, 1),
            .max_concurrency = 0,
            .status = 1,
            .groups = groups,
            .settings = .{},
        };
        channel.keys[0] = .{ .index = 0, .secret = try a.dupe(u8, "sk-upstream"), .rpm_limit = 0 };
        try snapshot.channels.put(channel.meta.key, channel.*);

        const unit = gateway_core_ct.RouteUnitRecord{
            .meta = .{
                .key = try a.dupe(u8, "unit-1"),
                .schema_version = 1,
                .logical_version = 1,
                .origin = try a.dupe(u8, "test"),
                .updated_at = .epoch,
            },
            .group = try a.dupe(u8, group),
            .public_model = try a.dupe(u8, model),
            .channel_key = try a.dupe(u8, channel.meta.key),
            .key_index = 0,
            .upstream_model = try a.dupe(u8, model),
            .weight = 1,
            .status = 1,
        };
        try snapshot.units.append(a, unit);
        return snapshot;
    }

    const gate = @import("gateway_gate");

    /// 并发抢占同一滑动窗口配额的工作线程。
    const SlidingWindowWorker = struct {
        fn run(rl: *dispatch.SlidingWindow, total: *std_ct.atomic.Value(usize)) void {
            for (0..200) |_| {
                if (rl.admits("shared", .{ .requests = 100, .window_ms = 1_000 }, 1_000_000) catch false) {
                    _ = total.fetchAdd(1, .monotonic);
                }
            }
        }
    };

    test "滑动窗口并发放行数不超过限额" {
        var window = dispatch.SlidingWindow.init(std_ct.testing.allocator, std_ct.testing.io);
        defer window.deinit();
        var admitted = std_ct.atomic.Value(usize).init(0);
        var threads: [8]std_ct.Thread = undefined;
        for (&threads) |*thread| thread.* = try std_ct.Thread.spawn(.{}, SlidingWindowWorker.run, .{ &window, &admitted });
        for (threads) |thread| thread.join();
        try std_ct.testing.expectEqual(@as(usize, 100), admitted.load(.monotonic));
    }
};
test {
    std.testing.refAllDecls(test_dispatch_tests_concurrency);
}

// ---- 就近放置的测试，来源 dispatch/tests/ratelimit.zig ----
const test_dispatch_tests_ratelimit = struct {
    // 调度行为测试共用的真实目录测试夹具。

    const std_ct = @import("std");

    const dispatch = @import("root.zig");

    const gateway_core_ct = @import("gateway_core");

    pub fn emptySnapshot(a: std_ct.mem.Allocator) !*dispatch.Snapshot {
        const snapshot = try a.create(dispatch.Snapshot);
        snapshot.* = .init(a);
        return snapshot;
    }

    /// 为 `group/model` 创建一个启用的 OpenAI 渠道和一条启用的路由。
    pub fn snapshotOne(a: std_ct.mem.Allocator, group: []const u8, model: []const u8) !*dispatch.Snapshot {
        const snapshot = try emptySnapshot(a);
        const channel = try a.create(gateway_core_ct.ChannelRecord);
        const groups = try a.alloc([]const u8, 1);
        groups[0] = try a.dupe(u8, group);
        channel.* = .{
            .meta = .{
                .key = try a.dupe(u8, "channel-1"),
                .schema_version = 1,
                .logical_version = 1,
                .origin = try a.dupe(u8, "test"),
                .updated_at = .epoch,
            },
            .name = try a.dupe(u8, "Channel One"),
            .provider_type = try a.dupe(u8, "openai"),
            .base_url = try a.dupe(u8, "https://upstream.example"),
            .keys = try a.alloc(gateway_core_ct.ChannelKey, 1),
            .max_concurrency = 0,
            .status = 1,
            .groups = groups,
            .settings = .{},
        };
        channel.keys[0] = .{ .index = 0, .secret = try a.dupe(u8, "sk-upstream"), .rpm_limit = 0 };
        try snapshot.channels.put(channel.meta.key, channel.*);

        const unit = gateway_core_ct.RouteUnitRecord{
            .meta = .{
                .key = try a.dupe(u8, "unit-1"),
                .schema_version = 1,
                .logical_version = 1,
                .origin = try a.dupe(u8, "test"),
                .updated_at = .epoch,
            },
            .group = try a.dupe(u8, group),
            .public_model = try a.dupe(u8, model),
            .channel_key = try a.dupe(u8, channel.meta.key),
            .key_index = 0,
            .upstream_model = try a.dupe(u8, model),
            .weight = 1,
            .status = 1,
        };
        try snapshot.units.append(a, unit);
        return snapshot;
    }

    const gate = @import("gateway_gate");

    test "解析基本限流单位及 k、M 后缀" {
        const cases = [_]struct { text: []const u8, requests: u64, window_ms: u64 }{
            .{ .text = "100/s", .requests = 100, .window_ms = 1_000 },
            .{ .text = "200/5m", .requests = 200, .window_ms = 300_000 },
            .{ .text = "10000/d", .requests = 10_000, .window_ms = 86_400_000 },
            .{ .text = "200k/1m", .requests = 200_000, .window_ms = 60_000 },
            .{ .text = "2M/1s", .requests = 2_000_000, .window_ms = 1_000 },
        };
        for (cases) |case| {
            const spec = dispatch.RateLimitSpec.parse(case.text).?;
            try std_ct.testing.expectEqual(case.requests, spec.requests);
            try std_ct.testing.expectEqual(case.window_ms, spec.window_ms);
        }
    }

    test "非法格式及零数量后缀返回 null" {
        for ([_][]const u8{ "", "x", "1", "/s", "1x/s", "0/s", "0k/s", "0M/s", "1k0/s", "18446744073709551615M/s" }) |text| {
            try std_ct.testing.expect(dispatch.RateLimitSpec.parse(text) == null);
        }
    }

    test "超过两小时的分桶被清理" {
        var window = dispatch.SlidingWindow.init(std_ct.testing.allocator, std_ct.testing.io);
        defer window.deinit();
        try std_ct.testing.expect(try window.admits("k", .{ .requests = 10, .window_ms = 1_000 }, 1_000_000));
        try std_ct.testing.expect(try window.admits("k", .{ .requests = 10, .window_ms = 1_000 }, 1_000_000 + 7_201_000));
        try std_ct.testing.expectEqual(@as(usize, 1), window.bucketCount("k"));
    }

    test "admits 遵循窗口滑动并隔离不同 key" {
        var window = dispatch.SlidingWindow.init(std_ct.testing.allocator, std_ct.testing.io);
        defer window.deinit();
        const spec = dispatch.RateLimitSpec{ .requests = 2, .window_ms = 1_000 };
        try std_ct.testing.expect(try window.admits("a", spec, 1_000_000));
        try std_ct.testing.expect(try window.admits("a", spec, 1_000_001));
        try std_ct.testing.expect(!try window.admits("a", spec, 1_000_002));
        try std_ct.testing.expect(try window.admits("b", spec, 1_000_002));
        try std_ct.testing.expect(try window.admits("a", spec, 1_001_003));
    }

    test "spec 为 null 时始终放行" {
        var window = dispatch.SlidingWindow.init(std_ct.testing.allocator, std_ct.testing.io);
        defer window.deinit();
        for (0..100) |_| try std_ct.testing.expect(try window.admits("k", null, 1_000_000));
    }

    test "加权累计超限时拒绝后续请求和超大权重" {
        var window = dispatch.SlidingWindow.init(std_ct.testing.allocator, std_ct.testing.io);
        defer window.deinit();
        const spec = dispatch.RateLimitSpec{ .requests = 100, .window_ms = 1_000 };
        try std_ct.testing.expect(try window.admitsWeighted("k", spec, 60, 1_000_000));
        try std_ct.testing.expect(!try window.admitsWeighted("k", spec, 50, 1_000_000));
        try std_ct.testing.expect(!try window.admitsWeighted("other", spec, 101, 1_000_000));
    }

    test "weight 为零不计数，admits 等价于权重为一的 admitsWeighted" {
        var window = dispatch.SlidingWindow.init(std_ct.testing.allocator, std_ct.testing.io);
        defer window.deinit();
        const spec = dispatch.RateLimitSpec{ .requests = 1, .window_ms = 1_000 };
        try std_ct.testing.expect(try window.admitsWeighted("k", spec, 0, 1_000_000));
        try std_ct.testing.expect(try window.admits("k", spec, 1_000_000));
        try std_ct.testing.expect(!try window.admitsWeighted("k", spec, 1, 1_000_000));
    }
};
test {
    std.testing.refAllDecls(test_dispatch_tests_ratelimit);
}
