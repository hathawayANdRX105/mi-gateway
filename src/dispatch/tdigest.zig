//! t-digest：流式分位数估计（Dunning & Ertl，
//! 《使用 t-Digest 计算极高精度分位数》）。
//!
//! 用途：数据持续到达，只需要 p50/p95/p99 而不保留全量样本 —— 例如按延迟分位数给
//! 代理节点打分，每个节点常驻一个 digest。
//!
//! ## 为什么不保留整个数组
//!
//! 对 n 个 f64 的流式分位数，全量保留是 O(n) 内存（永不回收）+ 每次查询 O(n log n)
//! 排序；t-digest 只保留少量 centroid（均值 + 权重），O(δ·log n) 内存、`add` 摊还
//! O(δ)，与样本数无关 —— “每节点一个 digest、常驻数月”唯一可行的选择。
//!
//! ## 尺度变体与 delta
//!
//! 论文的压缩不变量：centroid 按均值升序，用 k-size 函数度量，每个 centroid 的跨度
//! `k_i − k_{i−1} ≤ f(1, n)`；k1 变体取 `k(q) = δ·asin(2q−1)/(2π)`，收紧的是
//! **分位数**上的界而不是值域。本实现用等价的简化形式 —— **q(1−q) 二次缩放**：
//! 均值中点落在分位 q 的 centroid 权重上限 `w ≤ 4·n·q·(1−q)/δ`，与 k1 一样
//! “两端紧、中间松”（q=0.5 处上限最大 n/δ），去掉了 asin，单调界更易检查。
//! δ 是压缩参数：越小 centroid 越多、精度越高，典型 20~300。
//!
//! ## 精度特征
//!
//! - 中间分位数非常准，**尾部（p99.9+）比均匀直方图更准** —— 这是 t-digest 相对
//!   HDR 直方图的核心优势；极端尾部仍有边界误差，受首/末 centroid 宽度限制。
//! - centroid 只存均值/权重，**没有内部分布信息**。`quantile` 插值：q 落在
//!   centroid i 内时，按累计权重在相邻 centroid 均值间线性插值。这是 t-digest 的
//!   精度边界：误差量级是相邻 centroid 的权重间隙，无法克服 —— 所以 q=0/q=1 返回
//!   首/末 centroid 均值，是 min/max 的近似而非精确极值。
//! - [`Tdigest.merge`] 会损失精度：两侧都已压缩，内部信息已丢失；合并结果比在同样
//!   数据上流式构建的单个 digest 差。
//!
//! ## 与固定直方图 / HDR 的取舍
//!
//! t-digest 不需要已知值域、零调参；代价是不支持 rank 查询（“小于 x 的比例”），
//! 且合并（合并后重压缩）比 HDR 的直接相加更贵。
//!
//! 优化：
//! - 增量压缩：每累计 δ 次 `add` 才做一次线性全扫描贪心合并，而不是每次 add 都
//!   压缩（多数 add 不改变结构，O(δ) 扫描是浪费），也不是攒一大批再压缩（摊还最优，
//!   但 centroid 数随批量无界增长，内存峰值与压缩延迟尖峰不可控）。该方案硬上界约为
//!   压缩后大小 + δ 个 centroid。
//! - `add` 先二分查找完全相等的均值：命中只 O(log δ) 加权重，均值逐位不变 ——
//!   全等数据的中位数精确；否则插入有序数组，memmove O(δ)。
//!
//! ---
//!
//! ## 第三方来源说明
//!
//! 移植自 `algorchemy` 仓库 `src/sketch/tdigest.rs`（上游提交
//! `2caccf43ab30f683b6985f991f99c59898e11367`，2026-10-11 同步）。
//! 除本条第三方组件来源说明外，逻辑与上游一致 —— 任何改动都必须先通过
//! `tests/tdigest.zig` 的交叉校验（同步上游升级时跑同一测试）。

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Centroid：一组点的近似表示。`mean` 是加权均值，`weight` 是总权重。
pub const Centroid = struct {
    mean: f64,
    weight: f64,
};

/// 流式分位数估计器（精度特征与取舍见[模块文档](self)）。
pub const Tdigest = struct {
    allocator: Allocator,
    /// 按均值升序。
    centroids: std.ArrayListUnmanaged(Centroid) = .empty,
    /// 权重之和。
    total: f64 = 0.0,
    /// 压缩参数。
    delta: f64,
    /// 上次压缩以来的 add 次数。
    dirty: usize = 0,

    /// 创建 digest。`delta ≥ 1`（典型 20~300）；越小越准、centroid 越多。
    pub fn init(allocator: Allocator, delta: f64) Tdigest {
        std.debug.assert(std.math.isFinite(delta) and delta >= 1.0);
        return .{ .allocator = allocator, .delta = delta };
    }

    pub fn deinit(self: *Tdigest) void {
        self.centroids.deinit(self.allocator);
        self.centroids = .empty;
    }

    pub fn isEmpty(self: *const Tdigest) bool {
        return self.centroids.items.len == 0;
    }

    /// 总权重（所有样本权重为 1 时等于样本数）。
    pub fn count(self: *const Tdigest) f64 {
        return self.total;
    }

    /// 加一个点（权重 1）。
    pub fn add(self: *Tdigest, value: f64) Allocator.Error!void {
        try self.addWeighted(value, 1.0);
    }

    /// 加一个带权重的点。`weight == 0` 是 no-op；负/NaN 权重或非有限 `value` 断言
    /// 失败。
    pub fn addWeighted(self: *Tdigest, value: f64, weight: f64) Allocator.Error!void {
        std.debug.assert(std.math.isFinite(value));
        std.debug.assert(std.math.isFinite(weight) and weight >= 0.0);
        if (weight == 0.0) return;

        // 二分查找完全相等的均值（命中只加权重，均值逐位不变）。
        var lo: usize = 0;
        var hi: usize = self.centroids.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const probe = self.centroids.items[mid].mean;
            if (probe == value) {
                self.centroids.items[mid].weight += weight;
                self.total += weight;
                self.dirty += 1;
                try self.compressIfDirty();
                return;
            }
            if (probe < value) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }

        try self.centroids.insert(self.allocator, lo, .{ .mean = value, .weight = weight });
        self.total += weight;
        self.dirty += 1;
        try self.compressIfDirty();
    }

    fn compressIfDirty(self: *Tdigest) Allocator.Error!void {
        // `delta` 在构造时断言为有限且 ≥ 1，字段私有，所以总能装进 usize。
        const limit: usize = @trunc(self.delta);
        if (self.dirty >= limit) {
            try self.compress();
            self.dirty = 0;
        }
    }

    /// 分位数估计，`q ∈ [0, 1]`；空 digest 返回 null，越界 q 断言失败。
    ///
    /// centroid i 的“中心分位”是 `(它之前的累计权重 + w_i/2) / n`；q 落在相邻中心
    /// 分位之间时，在两者均值间线性插值（centroid 没有内部分布信息 —— 这是
    /// t-digest 的精度边界）。q=0/q=1 落在首/末中心分位之外，返回该端点的均值。
    pub fn quantile(self: *const Tdigest, q: f64) ?f64 {
        std.debug.assert(std.math.isFinite(q) and q >= 0.0 and q <= 1.0);
        const cs = self.centroids.items;
        if (cs.len == 0) return null;
        if (cs.len == 1) return cs[0].mean;
        const g = q * self.total; // 目标累计权重
        if (g <= cs[0].weight / 2.0) return cs[0].mean;
        var cum = cs[0].weight; // cs[i] 之前的累计权重
        var i: usize = 0;
        while (i + 1 < cs.len) : (i += 1) {
            const t_hi = cum + cs[i + 1].weight / 2.0; // cs[i+1] 的中心分位位置
            if (g <= t_hi) {
                const t_lo = cum - cs[i].weight / 2.0; // cs[i] 的中心分位位置
                const frac = (g - t_lo) / (t_hi - t_lo);
                // frac=0/1 的端点必须精确等于两个均值：m_lo + 1.0*(m_hi - m_lo) 在
                // 浮点下可能比 m_hi 多一个 ulp（tests/tdigest.zig 的单调性测试钉住
                // 了该反例），所以把结果钳回区间。
                const v = cs[i].mean + frac * (cs[i + 1].mean - cs[i].mean);
                return clampF64(v, cs[i].mean, cs[i + 1].mean);
            }
            cum += cs[i + 1].weight;
        }
        return cs[cs.len - 1].mean;
    }

    /// 等价于 `quantile(0.5)`。
    pub fn median(self: *const Tdigest) ?f64 {
        return self.quantile(0.5);
    }

    /// 合并另一个 digest（合并后重压缩）。两侧都已压缩，精度会损失；见模块文档。
    pub fn merge(self: *Tdigest, other: *const Tdigest) Allocator.Error!void {
        for (other.centroids.items) |centroid| {
            try self.centroids.append(self.allocator, centroid);
        }
        self.total += other.total;
        std.mem.sort(Centroid, self.centroids.items, {}, lessThanMean);
        try self.compress();
        self.dirty = 0;
    }

    fn lessThanMean(_: void, a: Centroid, b: Centroid) bool {
        return a.mean < b.mean;
    }

    /// 线性全扫描贪心合并：从左到右，在 `4·n·q·(1−q)/δ` 权重上限内把相邻
    /// centroid 并入当前打开的组（论文 Compress 的简化形式）。合并保持均值升序；
    /// 上限是软约束 —— 在一个 add 批次窗口内（≤ δ 次 add）可能被暂时超出。
    fn compress(self: *Tdigest) Allocator.Error!void {
        const n = self.total;
        if (n <= 0.0) {
            self.centroids.clearRetainingCapacity();
            return;
        }
        const delta = self.delta;
        // 旧数组已排序；新数组容量不超过旧数组长度。
        var out: std.ArrayListUnmanaged(Centroid) = .empty;
        errdefer out.deinit(self.allocator);
        try out.ensureTotalCapacity(self.allocator, self.centroids.items.len);

        var cum: f64 = 0.0; // 已定稿组的权重和（不含当前打开的组）
        for (self.centroids.items) |c| {
            if (out.items.len > 0) {
                const last = &out.items[out.items.len - 1];
                const w = last.weight + c.weight;
                const q = (cum + w / 2.0) / n; // 合并组的中间分位
                if (w * delta <= 4.0 * n * q * (1.0 - q)) {
                    last.mean = (last.mean * last.weight + c.mean * c.weight) / w;
                    last.weight = w;
                    continue;
                }
                cum += last.weight; // 定稿上一组
            }
            out.appendAssumeCapacity(c);
        }
        self.centroids.deinit(self.allocator);
        self.centroids = out;
    }
};

fn clampF64(value: f64, low: f64, high: f64) f64 {
    if (value < low) return low;
    if (value > high) return high;
    return value;
}

const __colocated_test_namespace = @This();

// ---- 就近放置的测试，来源 dispatch/tests/tdigest.zig ----
const test_dispatch_tests_tdigest = struct {
    // 第三方 t-digest 实现的差分测试与边界测试。

    const std_ct = @import("std");

    const dispatch = @import("root.zig");

    const RngSeed = struct {
        state: u64,

        fn next(self: *RngSeed) u64 {
            self.state = self.state *% 6_364_136_223_846_793_005 +% 1_442_695_040_888_963_407;
            return self.state >> 33;
        }

        fn unit(self: *RngSeed) f64 {
            return @as(f64, @floatFromInt(self.next())) / @as(f64, 1 << 31);
        }
    };

    fn normalStream(a: std_ct.mem.Allocator, rng: *RngSeed, count: usize) ![]f64 {
        const out = try a.alloc(f64, count);
        for (out) |*value| {
            const u_first = (@as(f64, @floatFromInt(rng.next())) + 1) / @as(f64, 1 << 31);
            const u_second = rng.unit();
            value.* = @sqrt(-2.0 * @log(u_first)) * @cos(std_ct.math.tau * u_second);
        }
        return out;
    }

    fn digestOf(a: std_ct.mem.Allocator, values: []const f64, delta: f64) !dispatch.tdigest.Tdigest {
        var digest = dispatch.tdigest.Tdigest.init(a, delta);
        for (values) |value| try digest.add(value);
        return digest;
    }

    test "均匀分布和正态分布大样本的分位数校验" {
        const N = 100_000;
        var rng = RngSeed{ .state = 0x2545_F491_4F6C_DD1D };
        const uniform = try std_ct.testing.allocator.alloc(f64, N);
        defer std_ct.testing.allocator.free(uniform);
        for (uniform) |*value| value.* = rng.unit();
        var uniform_digest = try digestOf(std_ct.testing.allocator, uniform, 100);
        defer uniform_digest.deinit();
        try std_ct.testing.expectEqual(@as(f64, N), uniform_digest.count());
        try std_ct.testing.expect(@abs(uniform_digest.median().? - 0.5) < 0.01);
        try std_ct.testing.expect(@abs(uniform_digest.quantile(0.95).? - 0.95) < 0.02);

        const normal = try normalStream(std_ct.testing.allocator, &rng, N);
        defer std_ct.testing.allocator.free(normal);
        var normal_digest = try digestOf(std_ct.testing.allocator, normal, 100);
        defer normal_digest.deinit();
        try std_ct.testing.expect(@abs(normal_digest.median().?) < 0.01);
        try std_ct.testing.expect(@abs(normal_digest.quantile(0.95).? - 1.6449) < 0.02);
    }

    test "空 digest、单值、同值及零权重边界" {
        var empty = dispatch.tdigest.Tdigest.init(std_ct.testing.allocator, 100);
        defer empty.deinit();
        try std_ct.testing.expect(empty.isEmpty());
        try std_ct.testing.expectEqual(@as(f64, 0), empty.count());
        try std_ct.testing.expect(empty.quantile(0.5) == null);

        var one = dispatch.tdigest.Tdigest.init(std_ct.testing.allocator, 100);
        defer one.deinit();
        try one.add(42.5);
        try std_ct.testing.expectEqual(@as(?f64, 42.5), one.quantile(0.0));
        try std_ct.testing.expectEqual(@as(?f64, 42.5), one.median());
        try std_ct.testing.expectEqual(@as(?f64, 42.5), one.quantile(1.0));

        var flat = dispatch.tdigest.Tdigest.init(std_ct.testing.allocator, 100);
        defer flat.deinit();
        for (0..10_000) |_| try flat.add(7.0);
        try std_ct.testing.expectEqual(@as(f64, 10_000), flat.count());
        try std_ct.testing.expectEqual(@as(?f64, 7.0), flat.median());

        var weighted = dispatch.tdigest.Tdigest.init(std_ct.testing.allocator, 100);
        defer weighted.deinit();
        try weighted.addWeighted(1.0, 0.0);
        try std_ct.testing.expect(weighted.isEmpty());
        try weighted.addWeighted(2.0, 5.0);
        try weighted.addWeighted(2.0, 0.0);
        try std_ct.testing.expectEqual(@as(f64, 5.0), weighted.count());
        try std_ct.testing.expectEqual(@as(?f64, 2.0), weighted.median());
    }

    test "合并两半 digest 与完整 digest 的分位数对比" {
        const N = 100_000;
        var rng = RngSeed{ .state = 0x853C_49E6_748F_EA9B };
        const all = try std_ct.testing.allocator.alloc(f64, N);
        defer std_ct.testing.allocator.free(all);
        for (all) |*value| value.* = rng.unit();
        var full = try digestOf(std_ct.testing.allocator, all, 100);
        defer full.deinit();
        var halves = try digestOf(std_ct.testing.allocator, all[0..50_000], 100);
        defer halves.deinit();
        var empty = dispatch.tdigest.Tdigest.init(std_ct.testing.allocator, 100);
        defer empty.deinit();
        try halves.merge(&empty);
        var second = try digestOf(std_ct.testing.allocator, all[50_000..], 100);
        defer second.deinit();
        try halves.merge(&second);
        try std_ct.testing.expectApproxEqAbs(@as(f64, N), halves.count(), 1e-9);
        for ([_]f64{ 0.5, 0.95 }) |q| {
            try std_ct.testing.expect(@abs(halves.quantile(q).? - full.quantile(q).?) < 0.02);
        }
        try std_ct.testing.expect(@abs(halves.quantile(0.99).? - full.quantile(0.99).?) < 0.03);
    }

    test "插值结果不超过末尾 centroid 均值" {
        const values = [_]f64{
            411_265.603_693_516_75,
            -451_454.645_496_239_2,
            -290_106.914_453_947_33,
            -499_286.731_691_501_74,
            -613_564.874_053_542_9,
        };
        var digest = try digestOf(std_ct.testing.allocator, &values, 50);
        defer digest.deinit();
        const q90 = digest.quantile(0.9).?;
        const q100 = digest.quantile(1.0).?;
        try std_ct.testing.expect(q90 <= q100);
        try std_ct.testing.expectEqual(q100, q90);
    }

    test "分位数估计随 q 单调不减" {
        for (1..5) |seed| {
            var prng = std_ct.Random.DefaultPrng.init(seed);
            const random = prng.random();
            for (0..300) |_| {
                const len = random.uintLessThan(usize, 300);
                const values = try std_ct.testing.allocator.alloc(f64, len);
                defer std_ct.testing.allocator.free(values);
                for (values) |*value| value.* = random.float(f64) * 2_000_000 - 1_000_000;
                var digest = try digestOf(std_ct.testing.allocator, values, 50);
                defer digest.deinit();
                if (digest.quantile(0.1)) |q10| {
                    const q50 = digest.quantile(0.5).?;
                    const q90 = digest.quantile(0.9).?;
                    try std_ct.testing.expect(digest.quantile(0.0).? <= q10);
                    try std_ct.testing.expect(q10 <= q50);
                    try std_ct.testing.expect(q50 <= q90);
                    try std_ct.testing.expect(q90 <= digest.quantile(1.0).?);
                } else {
                    try std_ct.testing.expectEqual(@as(usize, 0), len);
                    try std_ct.testing.expect(digest.isEmpty());
                }
            }
        }
    }
};
test {
    std.testing.refAllDecls(test_dispatch_tests_tdigest);
}
