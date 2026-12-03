//! 校准日志 —— 估算 vs 上游上报 prompt token 的样本。
//!
//! 在结算提交点把 prompt 估算（连同完整的 [`PromptEstimate`] 分解）与上游上报的
//! prompt 用量记录下来，并暴露校准统计（平均 / p95 / 最大绝对百分比误差）以及在环上
//! 拟合出的权重表建议。
//!
//! 这是 issue #20（权重表校准）的数据源：部署在真实流量上累积样本，随后按报告建议的
//! 权重调整权重表，而不是只知道聚合总量 —— 逐类计数让逐类偏差可分。
//!
//! 日志是 512 个样本的有界环：满了之后丢弃最旧的样本，因此无论流量多大内存都有界。
//! 每个方法都通过内部锁取 `*self`，因此日志是线程安全的（Rust 侧用
//! `parking_lot::Mutex`，Zig 侧用 `gate.SpinLock` —— `std.Io.Mutex` 需要 `Io` 参数，
//! 与无 `Io` 的 `&self` 方法不匹配）。
//!
//! ## Zig 侧替换（明示，不静默）
//!
//! - `std::sync::OnceLock<Arc<CalibrationLog>>` → [`CalibrationLogHandle`]（引用计数句柄）+
//!   [`install`] / [`global`]，进程级单例语义不变。
//! - `SystemTime::now()` → 构造时保存的 `std.Io` 上的 `Clock.real`（墙钟）。
//! - `serde::Serialize` → `toJson`（字段名逐字沿用 Rust 声明，不做 camelCase 重命名）。

const std = @import("std");
const Allocator = std.mem.Allocator;

const gateway_core = @import("gateway_core");
const SpinLock = gateway_core.gate.SpinLock;

const estimate = @import("estimate.zig");
const PromptEstimate = estimate.PromptEstimate;

/// 环形缓冲容量：满了之后每次新写入丢弃最旧的样本。
const calibration_capacity: usize = 512;

/// 权重拟合的 ridge 先验权重：小到相对真实字符数（每个样本数百到数千）可忽略，大到
/// 能把未观察到的类钉在先验（当前权重表）上，而不是让最小二乘解把它拉向 0。
const fit_prior_weight: f64 = 1.0;

/// 一个观察到的 估算 vs 上报 prompt token 样本。
pub const CalibrationSample = struct {
    /// 网关的 prompt 估算及其分解，在转发前采集
    /// （`estimate.estimatePromptTokens`）。
    estimate: PromptEstimate = .{},
    /// 上游在 usage 响应里上报的 prompt token。
    reported_prompt: u64 = 0,
    /// 记录样本时的 epoch 毫秒。
    recorded_ms: u64 = 0,
};

/// 在环内可用样本上拟合出的权重表建议（issue #20）。
///
/// 先验中心的 ridge 最小二乘：最小化 `Σ (w·n - y)² + λ Σ (w_c - prior_c)²`，先验锚在
/// 当前权重表、λ 很小。样本观察到信号的类移向它们的最小二乘值；没有观察到信号的类
/// 保持当前校准，而不是塌向 0。`y` 是上报 prompt 减去图像预算（图像 token 是固定
/// 提供方常量，在权重模型之外）；raw-fallback 样本被排除，因为 chars/4 路径不遵循
/// 类模型。
pub const SuggestedWeights = struct {
    /// Latin 字符的建议 tok/char 权重。
    latin: f64 = 0,
    /// CJK 表意文字的建议 tok/char 权重。
    cjk: f64 = 0,
    /// ASCII 数字的建议 tok/char 权重。
    digit: f64 = 0,
    /// 其他字符的建议 tok/char 权重。
    other: f64 = 0,
    /// 拟合使用的可用（非 fallback）样本数 —— 判断建议的可信度应看这个，而不是环的
    /// 完整 `n`。
    samples_used: u64 = 0,
    /// 拟合模型在这些样本上的平均绝对百分比误差 —— 与
    /// [`CalibrationReport.mean_abs_err_pct`]（同一批样本上的当前表）比较，判断重新
    /// 拟合是否值得。
    fit_mean_abs_err_pct: f64 = 0,

    pub const initial: SuggestedWeights = .{};

    /// `#[derive(PartialEq)]` 的对应物（f64 用 `==`，与 derive 一致）。
    pub fn eql(self: SuggestedWeights, other: SuggestedWeights) bool {
        return self.latin == other.latin and
            self.cjk == other.cjk and
            self.digit == other.digit and
            self.other == other.other and
            self.samples_used == other.samples_used and
            self.fit_mean_abs_err_pct == other.fit_mean_abs_err_pct;
    }

    /// `#[derive(Serialize)]` 的线上形状（字段名保持 Rust 声明原样）。
    pub fn toJson(self: SuggestedWeights, allocator: Allocator) Allocator.Error![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        var stringify: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        // Allocating writer 把 OOM 映射成 `WriteFailed`；还原成分配错误。
        stringify.write(self) catch return error.OutOfMemory;
        return allocator.dupe(u8, out.written());
    }

    /// `std.json.Stringify` 的序列化钩子（`Serialize` 在 Zig 的对应物）。
    pub fn jsonStringify(self: SuggestedWeights, jws: anytype) !void {
        try jws.beginObject();
        try jws.objectField("latin");
        try jws.write(self.latin);
        try jws.objectField("cjk");
        try jws.write(self.cjk);
        try jws.objectField("digit");
        try jws.write(self.digit);
        try jws.objectField("other");
        try jws.write(self.other);
        try jws.objectField("samples_used");
        try jws.write(self.samples_used);
        try jws.objectField("fit_mean_abs_err_pct");
        try jws.write(self.fit_mean_abs_err_pct);
        try jws.endObject();
    }
};

/// 环内当前样本上的聚合校准统计。
pub const CalibrationReport = struct {
    /// 环里的样本数。
    n: u64 = 0,
    /// 平均绝对百分比误差，`|est - rep| / rep * 100`。
    mean_abs_err_pct: f64 = 0,
    /// p95 绝对百分比误差（nearest-rank）。
    p95_abs_err_pct: f64 = 0,
    /// 最大绝对百分比误差。
    max_abs_err_pct: f64 = 0,
    /// 在环内可用样本上拟合的权重表建议；没有可用（非 fallback）样本时为 null。
    suggested_weights: ?SuggestedWeights = null,

    pub const initial: CalibrationReport = .{};

    /// `#[derive(PartialEq)]` 的对应物。
    pub fn eql(self: CalibrationReport, other: CalibrationReport) bool {
        if (self.n != other.n) return false;
        if (self.mean_abs_err_pct != other.mean_abs_err_pct) return false;
        if (self.p95_abs_err_pct != other.p95_abs_err_pct) return false;
        if (self.max_abs_err_pct != other.max_abs_err_pct) return false;
        const self_weights = self.suggested_weights orelse return other.suggested_weights == null;
        const other_weights = other.suggested_weights orelse return false;
        return self_weights.eql(other_weights);
    }

    /// `#[derive(Serialize)]` 的线上形状；`suggested_weights` 缺省时为 JSON null。
    pub fn toJson(self: CalibrationReport, allocator: Allocator) Allocator.Error![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        var stringify: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        // Allocating writer 把 OOM 映射成 `WriteFailed`；还原成分配错误。
        stringify.write(self) catch return error.OutOfMemory;
        return allocator.dupe(u8, out.written());
    }

    /// `std.json.Stringify` 的序列化钩子（`Serialize` 在 Zig 的对应物）。
    pub fn jsonStringify(self: CalibrationReport, jws: anytype) !void {
        try jws.beginObject();
        try jws.objectField("n");
        try jws.write(self.n);
        try jws.objectField("mean_abs_err_pct");
        try jws.write(self.mean_abs_err_pct);
        try jws.objectField("p95_abs_err_pct");
        try jws.write(self.p95_abs_err_pct);
        try jws.objectField("max_abs_err_pct");
        try jws.write(self.max_abs_err_pct);
        try jws.objectField("suggested_weights");
        try jws.write(self.suggested_weights);
        try jws.endObject();
    }
};

/// 有界环：写入追加直到 `CAPACITY`，之后覆盖最旧的槽，因此满时最旧的存活样本总在
/// `head`。
const Ring = struct {
    buf: [calibration_capacity]CalibrationSample = undefined,
    /// 下一个写入槽（填充阶段）或最旧的槽（满阶段）。
    head: usize = 0,
    /// 环内有效样本数。
    len: usize = 0,

    fn push(self: *Ring, sample: CalibrationSample) void {
        if (self.len < calibration_capacity) {
            self.buf[self.len] = sample;
            self.len += 1;
        } else {
            self.buf[self.head] = sample;
            self.head = (self.head + 1) % calibration_capacity;
        }
    }

    /// 取第 `index` 个有效样本，最旧优先（填充顺序；满时 `head` 是最旧的槽）。
    fn at(self: *const Ring, index: usize) CalibrationSample {
        const slot = if (self.len < calibration_capacity)
            index
        else
            (self.head + index) % calibration_capacity;
        return self.buf[slot];
    }
};

/// 估算 vs 上报 prompt token 样本的有界环日志。
pub const CalibrationLog = struct {
    io: std.Io,
    lock: SpinLock = .{},
    ring: Ring = .{},

    /// 创建空校准日志（Rust `CalibrationLog::new`）。
    ///
    /// `io` 只用于 `record` 的时间戳（墙钟 epoch 毫秒）。
    pub fn init(io: std.Io) CalibrationLog {
        return .{ .io = io };
    }

    /// 记录一个估算 vs 上报 prompt 样本。
    ///
    /// 上报 prompt 为 `0` 表示上游没有报告 usage（缺失，而非真实的零计数），因此这类
    /// 样本被忽略：它们无法用于校准（百分比误差要除以 `reported_prompt`），也不携带
    /// 信息。样本被记录时返回 true。
    pub fn record(self: *CalibrationLog, prompt_estimate: PromptEstimate, reported_prompt: u64) bool {
        if (reported_prompt == 0) return false;

        const millis = std.Io.Clock.real.now(self.io).toMilliseconds();
        const sample = CalibrationSample{
            .estimate = prompt_estimate,
            .reported_prompt = reported_prompt,
            .recorded_ms = if (millis < 0) 0 else @intCast(millis),
        };

        self.lock.lock();
        defer self.lock.unlock();

        self.ring.push(sample);
        return true;
    }

    /// 在环内当前样本上返回聚合校准统计，外加拟合出的权重建议。什么都没记录时
    /// `n == 0`（所有统计为零、无建议）。
    pub fn report(self: *CalibrationLog) CalibrationReport {
        self.lock.lock();
        defer self.lock.unlock();
        return reportLocked(&self.ring);
    }
};

fn reportLocked(ring: *const Ring) CalibrationReport {
    const n = ring.len;
    if (n == 0) return .{};

    var errors: [calibration_capacity]f64 = undefined;
    var sum: f64 = 0;
    var index: usize = 0;
    while (index < n) : (index += 1) {
        const sample = ring.at(index);
        const error_percent = @abs(@as(f64, @floatFromInt(sample.estimate.tokens)) -
            @as(f64, @floatFromInt(sample.reported_prompt))) /
            @as(f64, @floatFromInt(sample.reported_prompt)) * 100.0;
        errors[index] = error_percent;
        sum += error_percent;
    }

    std.mem.sort(f64, errors[0..n], {}, lessThanFloat);

    const mean = sum / @as(f64, @floatFromInt(n));
    const max = errors[n - 1];
    // nearest-rank p95：rank = ceil(0.95 * n)（1 起）=> index = rank - 1。
    const rank = (n * 95 + 99) / 100;
    const p95_index = @min(if (rank > 0) rank - 1 else 0, n - 1);
    const p95 = errors[p95_index];

    return .{
        .n = n,
        .mean_abs_err_pct = mean,
        .p95_abs_err_pct = p95,
        .max_abs_err_pct = max,
        .suggested_weights = suggestWeights(ring),
    };
}

/// `partial_cmp(...).unwrap_or(Equal)` 的对应物：NaN 与任何值比较都为假，等价于
/// 相等，不破坏严格弱序。
fn lessThanFloat(_: void, a: f64, b: f64) bool {
    return a < b;
}

/// 在环内可用（非 fallback）样本上拟合 [`SuggestedWeights`]。
///
/// 一趟构建正规方程 `(AᵀA + λI) w = Aᵀy + λ·prior`，解 4×4 系统，然后在同一批样本
/// 上第二趟评估拟合模型的平均百分比误差。
fn suggestWeights(ring: *const Ring) ?SuggestedWeights {
    const prior = [4]f64{
        estimate.weight_latin,
        estimate.weight_cjk,
        estimate.weight_digit,
        estimate.weight_other,
    };
    var ata = std.mem.zeroes([4][4]f64);
    var aty = std.mem.zeroes([4]f64);
    var used: u64 = 0;

    // 只用遵循类模型的样本构建正规方程；fallback 的 chars/4 路径没有可拟合分解。
    var index: usize = 0;
    while (index < ring.len) : (index += 1) {
        const sample = ring.at(index);
        if (sample.estimate.raw_fallback) continue;
        used += 1;
        const counts = [4]f64{
            @floatFromInt(sample.estimate.classes.latin),
            @floatFromInt(sample.estimate.classes.cjk),
            @floatFromInt(sample.estimate.classes.digit),
            @floatFromInt(sample.estimate.classes.other),
        };
        // 图像预算是固定提供方常量，在权重模型之外：拟合目标是上报 prompt 减去图像
        // 贡献。
        const y: f64 = @floatFromInt(sample.reported_prompt -| sample.estimate.image_tokens);
        for (0..4) |row| {
            aty[row] += counts[row] * y;
            for (0..4) |column| {
                ata[row][column] += counts[row] * counts[column];
            }
        }
    }
    if (used == 0) return null;

    // 先验中心 ridge：向当前表收缩，而不是向零收缩。
    for (0..4) |diagonal| {
        ata[diagonal][diagonal] += fit_prior_weight;
        aty[diagonal] += fit_prior_weight * prior[diagonal];
    }

    const weights = solve4(ata, aty) orelse return null;

    // 同一批可用样本上的拟合模型误差，预测里包含图像预算（它们是被计费估算的一部分）。
    var error_sum: f64 = 0;
    index = 0;
    while (index < ring.len) : (index += 1) {
        const sample = ring.at(index);
        if (sample.estimate.raw_fallback) continue;
        const fitted = weights[0] * @as(f64, @floatFromInt(sample.estimate.classes.latin)) +
            weights[1] * @as(f64, @floatFromInt(sample.estimate.classes.cjk)) +
            weights[2] * @as(f64, @floatFromInt(sample.estimate.classes.digit)) +
            weights[3] * @as(f64, @floatFromInt(sample.estimate.classes.other)) +
            @as(f64, @floatFromInt(sample.estimate.image_tokens));
        error_sum += @abs(fitted - @as(f64, @floatFromInt(sample.reported_prompt))) /
            @as(f64, @floatFromInt(sample.reported_prompt)) * 100.0;
    }

    return .{
        .latin = weights[0],
        .cjk = weights[1],
        .digit = weights[2],
        .other = weights[3],
        .samples_used = used,
        .fit_mean_abs_err_pct = error_sum / @as(f64, @floatFromInt(used)),
    };
}

/// 用部分主元高斯消元解 4×4 线性系统。
///
/// 数值奇异时返回 null —— 对 ridge 正规方程不可能发生（`AᵀA` 半正定，`+λI` 使其
/// 正定），因此这纯粹是对 NaN 输入的防御。
fn solve4(initial_a: [4][4]f64, initial_b: [4]f64) ?[4]f64 {
    var a = initial_a;
    var b = initial_b;

    for (0..4) |column| {
        // 部分主元：本列对角及以下的最大绝对值（`f64::total_cmp` 序，并列取最后）。
        var pivot = column;
        var pivot_magnitude = @abs(a[column][column]);
        var row = column + 1;
        while (row < 4) : (row += 1) {
            const magnitude = @abs(a[row][column]);
            if (!totalGreater(pivot_magnitude, magnitude)) {
                pivot = row;
                pivot_magnitude = magnitude;
            }
        }
        if (@abs(a[pivot][column]) < std.math.floatEps(f64)) return null;

        if (pivot != column) {
            std.mem.swap([4]f64, &a[column], &a[pivot]);
            std.mem.swap(f64, &b[column], &b[pivot]);
        }

        // 拷贝主元行，供下方对后续行的可变迭代对照（通过 `a` 的两个重叠借用无法
        // 拆分）。
        const pivot_values = a[column];
        for ((column + 1)..4) |lower_row| {
            const factor = a[lower_row][column] / a[column][column];
            for (column..4) |cell| {
                a[lower_row][cell] -= factor * pivot_values[cell];
            }
            b[lower_row] -= factor * b[column];
        }
    }

    // 消元后按逆序回代，得到原线性系统的解。
    var solution = [4]f64{ 0, 0, 0, 0 };
    var reverse_row: usize = 4;
    while (reverse_row > 0) {
        reverse_row -= 1;
        var accumulator = b[reverse_row];
        for ((reverse_row + 1)..4) |column| {
            accumulator -= a[reverse_row][column] * solution[column];
        }
        solution[reverse_row] = accumulator / a[reverse_row][reverse_row];
    }
    return solution;
}

/// `f64::total_cmp` 的排序键：位模式按符号-数值序映射到 u64。
fn totalKey(value: f64) u64 {
    const bits: u64 = @bitCast(value);
    return if (bits & 0x8000_0000_0000_0000 != 0) ~bits else bits | 0x8000_0000_0000_0000;
}

/// `a.total_cmp(&b) == .gt`，即 IEEE 754 totalOrder（NaN 最大、-0 < +0）。
fn totalGreater(a: f64, b: f64) bool {
    return totalKey(a) > totalKey(b);
}

// ============================================================================
// 进程级单例 —— `static CALIBRATION: OnceLock<Arc<CalibrationLog>>` 的对应物
// ============================================================================

/// `Arc<CalibrationLog>` 的 Zig 对应物：引用计数句柄，`retain`/`release` 配对。
///
/// Rust 侧 `Arc` 的克隆语义在此显式化为 [`retain`]；最后一个引用释放时句柄连同其
/// 内嵌日志一起销毁。
pub const CalibrationLogHandle = struct {
    allocator: Allocator,
    refs: std.atomic.Value(usize) = .init(1),
    log: CalibrationLog,

    /// 创建一个引用计数为 1 的句柄。
    pub fn create(allocator: Allocator, io: std.Io) Allocator.Error!*CalibrationLogHandle {
        const self = try allocator.create(CalibrationLogHandle);
        self.* = .{ .allocator = allocator, .log = CalibrationLog.init(io) };
        return self;
    }

    pub fn retain(self: *CalibrationLogHandle) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    /// 释放一个引用；最后一个引用释放时销毁句柄与日志。
    pub fn release(self: *CalibrationLogHandle) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        const allocator = self.allocator;
        allocator.destroy(self);
    }

    /// 日志本体（`Arc` 的 `Deref` 目标）。
    pub fn get(self: *CalibrationLogHandle) *CalibrationLog {
        return &self.log;
    }
};

var global_lock: SpinLock = .{};
var global_log: ?*CalibrationLogHandle = null;

/// 安装进程级校准日志。首次安装返回 true，已安装则返回 false。
///
/// 与 Rust `OnceLock::set` 一致：传入的引用总会被消费 —— 安装成功时进程持有它，
/// 失败时立即释放（调用方不得再 `release`）。
pub fn install(log: *CalibrationLogHandle) bool {
    global_lock.lock();

    // 首次安装转移传入引用；失败路径必须先解锁，再消费并释放该引用。
    if (global_log == null) {
        global_log = log;
        global_lock.unlock();
        return true;
    }

    global_lock.unlock();
    log.release();
    return false;
}

/// 读取进程级校准日志；已安装时返回一个持有的新引用（调用方负责 `release`），
/// 未安装则 null。
pub fn global() ?*CalibrationLogHandle {
    global_lock.lock();
    defer global_lock.unlock();
    const log = global_log orelse return null;
    log.retain();
    return log;
}

const __colocated_test_namespace = @This();

// ---- 来自 metering/tests/calibration.zig 的就地测试 ----
const test_metering_tests_calibration = struct {
    // 校准日志 —— 估算 vs 上报 prompt 样本（`tests/calibration.rs` 的逐项平移）。
    //
    // 目的：喂给 issue #20（权重表校准）的环有界校准日志 —— 部署在真实流量上累积样本，
    // 随后按报告里拟合的建议调整权重表。
    //
    // 覆盖：
    // 1. `report()` 精确计算平均 / p95 / 最大绝对百分比误差。
    // 2. 环在 512 个样本处有界：记录 600 条保留 512 条，最旧的被丢弃。
    // 3. 上报 prompt 为 0 被忽略（没有上报 usage；避免除零，也不携带校准信号）。
    // 4. 权重拟合：已观察类精确恢复、ridge 先验把未观察类留在当前表、raw-fallback 样本
    //    被排除、图像预算从拟合目标里减去、没有可用样本时不产出建议。

    const std_ct = @import("std");

    const metering = @import("root.zig");

    const TokenClassCounts = metering.estimate.TokenClassCounts;

    /// 由计费总量与逐类计数构造非 fallback 估算。
    fn est(tokens: u64, classes: TokenClassCounts) PromptEstimate {
        return .{ .tokens = tokens, .classes = classes };
    }

    /// 构造 raw-fallback 估算（由 chars/4 路径定价，无分解）。
    fn fallback(tokens: u64) PromptEstimate {
        return .{ .tokens = tokens, .raw_fallback = true };
    }

    // 目的：`report()` 在小样本集上精确计算平均 / p95 / 最大。
    // 场景：两对绝对百分比误差 100% 与 0%。
    // 验收：`n == 2`，`mean == 50`，`p95 == 100`，`max == 100`。
    test "报告计算平均值、p95 和最大值" {
        var log = CalibrationLog.init(std_ct.testing.io);
        try std_ct.testing.expect(log.record(est(200, .{}), 100)); // |200 - 100| / 100 * 100 = 100
        try std_ct.testing.expect(log.record(est(100, .{}), 100)); // |100 - 100| / 100 * 100 = 0
        const report = log.report();
        try std_ct.testing.expectEqual(@as(u64, 2), report.n);
        try std_ct.testing.expectEqual(@as(f64, 50.0), report.mean_abs_err_pct);
        try std_ct.testing.expectEqual(@as(f64, 100.0), report.p95_abs_err_pct);
        try std_ct.testing.expectEqual(@as(f64, 100.0), report.max_abs_err_pct);
    }

    // 目的：环在 512 个样本处有界。
    // 场景：记录 `(i, 100)`，`i` 取 1..=600；误差为 `|i - 100|`。
    // 验收：`n == 512` 且 `max == 500`（来自 `i == 600`），证明保留最新样本、丢弃最旧
    // 样本 —— 保留前 512 条的环会把 max 限制在 412（来自 `i == 512`）。
    test "环形缓冲区最多保留 512 个样本" {
        var log = CalibrationLog.init(std_ct.testing.io);
        var i: u64 = 1;
        while (i <= 600) : (i += 1) {
            _ = log.record(est(i, .{}), 100);
        }
        const report = log.report();
        try std_ct.testing.expectEqual(@as(u64, 512), report.n);
        try std_ct.testing.expectEqual(@as(f64, 500.0), report.max_abs_err_pct);
    }

    // 目的：`reported == 0` 表示上游没有上报 usage，被忽略。
    // 场景：记录 `reported == 0` 的对，加一对有效对。
    // 验收：`record(_, 0)` 返回 false；只有有效对进入报告。
    test "上报值为 0 的样本被忽略" {
        var log = CalibrationLog.init(std_ct.testing.io);
        try std_ct.testing.expect(!log.record(est(100, .{}), 0));
        try std_ct.testing.expect(!log.record(est(0, .{}), 0));
        try std_ct.testing.expect(log.record(est(200, .{}), 100));
        const report = log.report();
        try std_ct.testing.expectEqual(@as(u64, 1), report.n);
        try std_ct.testing.expectEqual(@as(f64, 100.0), report.mean_abs_err_pct);
        try std_ct.testing.expectEqual(@as(f64, 100.0), report.max_abs_err_pct);
    }

    // 目的：空日志报告全零，且序列化为空报告。
    test "空报告统计值全为零" {
        var log = CalibrationLog{ .io = std_ct.testing.io };
        try std_ct.testing.expect(log.report().eql(CalibrationReport.initial));
    }

    // 目的：观察类独立变化时，拟合恢复生成权重 —— 携带逐类计数的核心承诺。
    // 场景：两个类（latin、cjk）上的 10 个可用样本，刻意非共线，`reported = 0.3·latin +
    // 0.7·cjk` 精确成立（两侧都是整数：计数是 10 的倍数）。digit/other 从未被观察。
    // 验收：latin ≈ 0.3、cjk ≈ 0.7（紧容差 —— 系统精确一致，λ=1 相对计数尺度的正规
    // 方程可忽略）；digit/other 保持当前表（0.3 / 1.0，ridge 先验）；`samples_used ==
    // 10`；拟合误差 ~0。
    test "拟合恢复已观察类别的真实权重" {
        var log = CalibrationLog.init(std_ct.testing.io);
        const pairs = [_][2]u64{
            .{ 400, 100 },
            .{ 600, 200 },
            .{ 800, 150 },
            .{ 1000, 300 },
            .{ 1200, 250 },
            .{ 1400, 400 },
            .{ 1600, 350 },
            .{ 1800, 500 },
            .{ 2000, 450 },
            .{ 2200, 600 },
        };
        for (pairs) |pair| {
            const latin = pair[0];
            const cjk = pair[1];
            // 10 的倍数使 0.3·latin 与 0.7·cjk 是精确整数。
            const reported = 3 * latin / 10 + 7 * cjk / 10;
            try std_ct.testing.expect(log.record(
                est(reported, .{ .latin = latin, .cjk = cjk }),
                reported,
            ));
        }
        const report = log.report();
        const fit = report.suggested_weights.?;
        try std_ct.testing.expectEqual(@as(u64, 10), fit.samples_used);
        try std_ct.testing.expect(@abs(fit.latin - 0.3) < 1e-4);
        try std_ct.testing.expect(@abs(fit.cjk - 0.7) < 1e-4);
        try std_ct.testing.expect(@abs(fit.digit - 0.3) < 1e-9);
        try std_ct.testing.expect(@abs(fit.other - 1.0) < 1e-9);
        // 系统精确一致，因此残差纯粹是 λ=1 ridge 相对计数尺度正规方程的扰动（此处约
        // 1e-5 百分比）—— 低于 1e-3 百分比即为 ±10% 目标下的完美拟合。
        try std_ct.testing.expect(fit.fit_mean_abs_err_pct < 1e-3);
    }

    // 目的：没有观察信号的类保持当前校准（ridge 先验锚在当前表），而不是 0 —— 否则
    // 单类流量混合会把未观察权重拉向零。
    // 场景：5 个只携带 latin 计数的可用样本（4 的倍数，使 `reported = 0.25·latin`
    // 为整数）。
    // 验收：latin 恢复 0.25；cjk / digit / other 精确等于当前表值 0.6 / 0.3 / 1.0。
    test "拟合将未观察类别保持在当前权重表" {
        var log = CalibrationLog.init(std_ct.testing.io);
        for ([_]u64{ 400, 800, 1200, 1600, 2000 }) |latin| {
            const reported = latin / 4; // 0.25 tok/char，精确
            try std_ct.testing.expect(log.record(
                est(reported, .{ .latin = latin }),
                reported,
            ));
        }
        const report = log.report();
        const fit = report.suggested_weights.?;
        try std_ct.testing.expectEqual(@as(u64, 5), fit.samples_used);
        try std_ct.testing.expect(@abs(fit.latin - 0.25) < 1e-4);
        try std_ct.testing.expect(@abs(fit.cjk - 0.6) < 1e-9);
        try std_ct.testing.expect(@abs(fit.digit - 0.3) < 1e-9);
        try std_ct.testing.expect(@abs(fit.other - 1.0) < 1e-9);
    }

    // 目的：raw-fallback 样本不进入拟合（chars/4 路径不遵循类模型），图像预算从拟合
    // 目标里减去（固定提供方常量，不由权重驱动），因此多模态样本不会把文本权重向上
    // 偏置。
    // 场景：三个可用的仅拉丁字母样本，其上报 prompt 恰好包含 85 图像预算，另加一个
    // raw-fallback 样本。
    // 验收：`samples_used == 3`；尽管有图像预算，latin 仍恢复 0.25；拟合误差 ~0。
    test "拟合排除 `raw_fallback` 样本并扣除图像预算" {
        var log = CalibrationLog.init(std_ct.testing.io);
        for ([_]u64{ 400, 800, 1200 }) |latin| {
            const text_tokens = latin / 4; // 0.25 tok/char，精确
            const sample = PromptEstimate{
                .tokens = text_tokens + 85,
                .classes = .{ .latin = latin },
                .image_tokens = 85,
                .raw_fallback = false,
            };
            try std_ct.testing.expect(log.record(sample, text_tokens + 85));
        }
        try std_ct.testing.expect(log.record(fallback(3), 100)); // chars/4 路径：不进入拟合
        const report = log.report();
        const fit = report.suggested_weights.?;
        try std_ct.testing.expectEqual(@as(u64, 3), fit.samples_used);
        try std_ct.testing.expect(@abs(fit.latin - 0.25) < 1e-4);
        // 与精确一致性恢复测试同量级的 λ 扰动。
        try std_ct.testing.expect(fit.fit_mean_abs_err_pct < 1e-3);
    }

    // 目的：只含 raw-fallback 样本的环不产出建议（没有任何东西遵循类模型）——
    // /readyz 面不得展示没有依据的拟合。
    // 场景：只记录一个 raw-fallback 样本。
    // 验收：`suggested_weights` 为 null，而误差统计仍然报告。
    test "无可用样本时报告不生成权重建议" {
        var log = CalibrationLog.init(std_ct.testing.io);
        try std_ct.testing.expect(log.record(fallback(3), 100));
        const report = log.report();
        try std_ct.testing.expectEqual(@as(u64, 1), report.n);
        try std_ct.testing.expect(report.suggested_weights == null);
    }

    // ---------- Zig 侧替换：Arc 句柄与进程级单例 ----------

    // 目的：`CalibrationLogHandle` 是 `Arc<CalibrationLog>` 的引用计数句柄，最后一个引用释放时销毁，
    // 日志是可用的。
    test "共享句柄按引用计数保留并释放" {
        const gpa = std_ct.testing.allocator;
        const shared = try metering.calibration.CalibrationLogHandle.create(gpa, std_ct.testing.io);
        shared.retain();
        try std_ct.testing.expect(shared.get().record(est(100, .{}), 100));
        try std_ct.testing.expectEqual(@as(u64, 1), shared.get().report().n);
        shared.release();
        try std_ct.testing.expectEqual(@as(u64, 1), shared.get().report().n);
        shared.release(); // 最后一个引用：销毁句柄（testing allocator 检查泄漏）
    }

    // 目的：`install` 只在首次安装成功；重复安装消耗并释放传入的引用（与 Rust
    // `OnceLock::set` 丢弃失败的 `Arc` 一致）。`global()` 返回持有的新引用。
    //
    // 用 page_allocator：进程级单例按设计活到进程结束，testing allocator 的泄漏检查
    // 不应把它当作测试泄漏。
    test "`install` 仅安装一次且 `global` 保留引用" {
        const gpa = std_ct.heap.page_allocator;
        const first = try metering.calibration.CalibrationLogHandle.create(gpa, std_ct.testing.io);
        try std_ct.testing.expect(metering.calibration.install(first));
        try std_ct.testing.expect(!metering.calibration.install(try metering.calibration.CalibrationLogHandle.create(gpa, std_ct.testing.io)));

        const shared = metering.calibration.global().?;
        try std_ct.testing.expect(shared == first);
        try std_ct.testing.expect(shared.get().record(est(50, .{}), 50));
        shared.release();
    }

    // `#[derive(Serialize)]` 的线上形状：字段名逐字沿用 Rust 声明（snake_case），
    // 没有建议时 `suggested_weights` 为 JSON null。
    test "报告按 Rust 字段名序列化" {
        const gpa = std_ct.testing.allocator;
        var log = CalibrationLog.init(std_ct.testing.io);
        _ = log.record(est(200, .{}), 100);

        const empty_json = try CalibrationReport.initial.toJson(gpa);
        defer gpa.free(empty_json);
        try std_ct.testing.expectEqualStrings(
            "{\"n\":0,\"mean_abs_err_pct\":0,\"p95_abs_err_pct\":0,\"max_abs_err_pct\":0,\"suggested_weights\":null}",
            empty_json,
        );

        const json = try log.report().toJson(gpa);
        defer gpa.free(json);
        try std_ct.testing.expect(std_ct.mem.indexOf(u8, json, "\"n\":1") != null);
        try std_ct.testing.expect(std_ct.mem.indexOf(u8, json, "\"mean_abs_err_pct\":100") != null);
        try std_ct.testing.expect(std_ct.mem.indexOf(u8, json, "\"samples_used\":1") != null);
        try std_ct.testing.expect(std_ct.mem.indexOf(u8, json, "\"fit_mean_abs_err_pct\"") != null);
    }
};
test {
    std.testing.refAllDecls(test_metering_tests_calibration);
}
