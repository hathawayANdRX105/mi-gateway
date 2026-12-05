//! Gate 快照词汇，管理面与准入闸门共享。
//!
//! 闸门（`gateway-gate`）拥有准入决策；它们读取的快照由管理面的目录加载器
//! （`api-gateway-state`）构建并以共享句柄交付。把快照类型放在这里，加载器才能
//! 在不依赖 `gateway-gate` 的前提下构造 token / user / quota / group / pricing
//! 快照。
//!
//! Rust 侧存成 `Arc<ArcSwap<T>>`（`SharedSnapshot*` 别名）：reload 路径把新值存进
//! **同一个**实例，所有持有者（闸门、结算 sink、reload 路由）无需重建组件就能
//! 看到新数据。Zig 侧用 [`SharedSnapshot`]（堆上装箱的代 + 自旋锁保护当前指针）
//! 表达同一语义，并额外给读者发租约：被替换的旧代在最后一个读者释放时回收，
//! 因此热重载不会随重载次数累积内存。
//!
//! 并发：Rust 侧这些结构靠 `DashMap` 提供内部可变性与线程安全。Zig 标准库在
//! 0.17 把阻塞锁移进 `std.Io`（需要 `Io` 参数），所以此处用 [`SpinLock`]
//! （`std.atomic.Mutex` + 自旋）保持 “`&self` 更新、跨线程安全” 的同一契约。

const std = @import("std");
const Allocator = std.mem.Allocator;
const records = @import("records.zig");

/// 自旋锁：`DashMap` 分片锁在本移植中的对应物。
///
/// 临界区只覆盖一次哈希表操作（微秒级），自旋是合适的；它不是给长临界区用的。
pub const SpinLock = struct {
    inner: std.atomic.Mutex = .unlocked,

    pub fn lock(self: *SpinLock) void {
        while (!self.inner.tryLock()) std.atomic.spinLoopHint();
    }

    pub fn unlock(self: *SpinLock) void {
        self.inner.unlock();
    }
};

/// 快照用的读写自旋锁：读者并行持有共享锁，发布者独占等待。
/// 临界区只覆盖指针读取/替换，不覆盖请求处理。
pub const RwSpinLock = struct {
    writer: std.atomic.Value(bool) = .init(false),
    readers: std.atomic.Value(usize) = .init(0),

    pub fn lockShared(self: *RwSpinLock) void {
        while (true) {
            while (self.writer.load(.acquire)) std.atomic.spinLoopHint();
            _ = self.readers.fetchAdd(1, .acq_rel);
            if (!self.writer.load(.acquire)) return;
            _ = self.readers.fetchSub(1, .release);
        }
    }

    pub fn unlockShared(self: *RwSpinLock) void {
        _ = self.readers.fetchSub(1, .release);
    }

    pub fn lock(self: *RwSpinLock) void {
        while (self.writer.swap(true, .acquire)) std.atomic.spinLoopHint();
        while (self.readers.load(.acquire) != 0) std.atomic.spinLoopHint();
    }

    pub fn unlock(self: *RwSpinLock) void {
        self.writer.store(false, .release);
    }
};

// ============================================================================
// TokenEntry —— token 记录的闸门视图（sha256 索引）
// ============================================================================

/// 闸门使用的 token 视图：契约记录 + 私有的 `allowed_models`。
pub const TokenEntry = struct {
    record: records.TokenRecord,
    /// 允许的模型名；null = 全部允许。闸门本地状态，不污染契约。
    allowed_models: ?[]const []const u8 = null,

    pub fn init(record: records.TokenRecord, allowed_models: ?[]const []const u8) TokenEntry {
        return .{ .record = record, .allowed_models = allowed_models };
    }

    pub fn deinit(self: *const TokenEntry, allocator: Allocator) void {
        self.record.deinit(allocator);
        if (self.allowed_models) |models| records.freeList(allocator, models);
    }

    pub fn deepDupe(self: TokenEntry, allocator: Allocator) Allocator.Error!TokenEntry {
        var out = TokenEntry{ .record = try self.record.deepDupe(allocator), .allowed_models = null };
        errdefer out.deinit(allocator);

        if (self.allowed_models) |models| out.allowed_models = try records.dupeList(allocator, models);

        return out;
    }
};

// ============================================================================
// TokenSnapshot —— sha256(raw_key) → TokenEntry（按哈希索引的令牌快照）
// ============================================================================

/// token 快照（来自快照 reload）。
pub const TokenSnapshot = struct {
    allocator: Allocator,
    lock: SpinLock = .{},
    by_hash: std.AutoHashMap([32]u8, TokenEntry),

    pub fn init(allocator: Allocator) TokenSnapshot {
        return .{ .allocator = allocator, .by_hash = std.AutoHashMap([32]u8, TokenEntry).init(allocator) };
    }

    pub fn deinit(self: *TokenSnapshot) void {
        var iterator = self.by_hash.iterator();
        while (iterator.next()) |entry| entry.value_ptr.deinit(self.allocator);
        self.by_hash.deinit();
    }

    /// 插入或替换（接管 `entry` 所有权）。
    pub fn upsert(self: *TokenSnapshot, hash: [32]u8, entry: TokenEntry) Allocator.Error!void {
        self.lock.lock();
        defer self.lock.unlock();
        const gop = try self.by_hash.getOrPut(hash);
        if (gop.found_existing) gop.value_ptr.deinit(self.allocator);

        gop.value_ptr.* = entry;
    }

    /// 删除并移交所有权（调用方 `deinit`）。
    pub fn remove(self: *TokenSnapshot, hash: *const [32]u8) ?TokenEntry {
        self.lock.lock();
        defer self.lock.unlock();
        const removed = self.by_hash.fetchRemove(hash.*) orelse return null;
        return removed.value;
    }

    /// 查询（浅拷贝；字符串借用快照存储，条目被移除/替换前有效）。
    pub fn lookup(self: *TokenSnapshot, hash: *const [32]u8) ?TokenEntry {
        self.lock.lock();
        defer self.lock.unlock();
        return self.by_hash.get(hash.*);
    }

    /// 查询指针（借用；下一次变更前有效）。
    pub fn lookupPtr(self: *TokenSnapshot, hash: *const [32]u8) ?*const TokenEntry {
        self.lock.lock();
        defer self.lock.unlock();
        return self.by_hash.getPtr(hash.*);
    }

    pub fn count(self: *TokenSnapshot) usize {
        self.lock.lock();
        defer self.lock.unlock();
        return self.by_hash.count();
    }
};

// ============================================================================
// UserSnapshot —— 以 user_key 字符串索引 UserRecord
// ============================================================================

/// 用户快照（键 = 契约 `UserRecord.meta.key` 的字符串形式）。
pub const UserSnapshot = struct {
    allocator: Allocator,
    lock: SpinLock = .{},
    by_key: std.StringHashMap(records.UserRecord),

    pub fn init(allocator: Allocator) UserSnapshot {
        return .{ .allocator = allocator, .by_key = std.StringHashMap(records.UserRecord).init(allocator) };
    }

    pub fn deinit(self: *UserSnapshot) void {
        var iterator = self.by_key.iterator();
        while (iterator.next()) |entry| {
            entry.value_ptr.deinit(self.allocator);
            self.allocator.free(entry.key_ptr.*);
        }
        self.by_key.deinit();
    }

    /// 插入或替换（接管 `rec` 所有权；键复制自 `rec.meta.key`）。
    pub fn upsert(self: *UserSnapshot, rec: records.UserRecord) Allocator.Error!void {
        const key = try self.allocator.dupe(u8, rec.meta.key);
        errdefer self.allocator.free(key);

        self.lock.lock();
        defer self.lock.unlock();
        const gop = try self.by_key.getOrPut(key);

        if (gop.found_existing) {
            self.allocator.free(key);
            gop.value_ptr.deinit(self.allocator);
        } else {
            gop.key_ptr.* = key;
        }

        gop.value_ptr.* = rec;
    }

    /// 删除并移交所有权（调用方 `deinit`）。
    pub fn remove(self: *UserSnapshot, user_key: []const u8) ?records.UserRecord {
        self.lock.lock();
        defer self.lock.unlock();
        const removed = self.by_key.fetchRemove(user_key) orelse return null;
        self.allocator.free(removed.key);

        return removed.value;
    }

    /// 查询（浅拷贝；字符串借用快照存储）。
    pub fn lookup(self: *UserSnapshot, user_key: []const u8) ?records.UserRecord {
        self.lock.lock();
        defer self.lock.unlock();
        return self.by_key.get(user_key);
    }

    pub fn count(self: *UserSnapshot) usize {
        self.lock.lock();
        defer self.lock.unlock();
        return self.by_key.count();
    }
};

// ============================================================================
// PricingSnapshot —— (model, group) → PriceRow，带回退链
// ============================================================================

/// 计价回退桶：请求组没有专属价格行时使用的桶。
///
/// 查询顺序是 精确组 → 本桶 → [`pricing_wildcard_group`]；目录加载器与闸门都引用
/// 本常量，不要另写字面量。
pub const pricing_baseline_group = "default";

/// 计价通配桶：目录按模型统一计价时写入该桶，语义是“适用于所有组”。
pub const pricing_wildcard_group = "";

/// 内部计费单位与美元的换算率：`500_000` 内部单位 = $1（new-api 语义）。
///
/// 这是计价两侧唯一的换算来源：目录把 `model_prices` 的 **$/M** 值经
/// [`PriceRow.fromDollars`] 乘上它写进快照，计量层的结算算术（`metering.pricing`
/// 的 `priceOf`）乘上它得到内部单位。任一侧漏掉这次换算或另写一个数，配额估算与
/// 实际计费就落在不同维度。
pub const internal_units_per_dollar: f64 = 500_000.0;

/// 计价快照。查询：(model, group) → (model, default) → (model, wildcard) → null。
///
/// 键结构是 model → group → row，而不是 `(String, String)` 元组键：元组键无法被
/// 借用，每次计价查询（每个计费请求一次）都得为探查 map 分配两个 `String`。
/// 嵌套 map 用 `&str` 探查。
///
/// 所有操作都是哈希表单次探查；`n` = 价格行数。
pub const PricingSnapshot = struct {
    allocator: Allocator,
    lock: SpinLock = .{},
    rows: std.StringHashMap(std.StringHashMap(PriceRow)),

    /// 通配桶名的类型内可见别名：目录加载器只拿得到快照类型
    /// （`assembly.PricingSnapshot`），在此转发文件作用域常量
    /// [`pricing_wildcard_group`]，避免在加载器里复制字面量。
    pub const wildcard_group = pricing_wildcard_group;

    pub fn init(allocator: Allocator) PricingSnapshot {
        return .{ .allocator = allocator, .rows = std.StringHashMap(std.StringHashMap(PriceRow)).init(allocator) };
    }

    pub fn deinit(self: *PricingSnapshot) void {
        var iterator = self.rows.iterator();
        while (iterator.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            var groups = entry.value_ptr.iterator();
            while (groups.next()) |group_entry| self.allocator.free(group_entry.key_ptr.*);
            entry.value_ptr.deinit();
        }
        self.rows.deinit();
    }

    /// 插入或替换一行（接管 `model` / `group` 字符串所有权）。开销：O(1)。
    pub fn upsert(
        self: *PricingSnapshot,
        model: []const u8,
        group: []const u8,
        price: PriceRow,
    ) Allocator.Error!void {
        self.lock.lock();
        defer self.lock.unlock();

        const gop = try self.rows.getOrPut(model);
        if (!gop.found_existing) {
            gop.value_ptr.* = std.StringHashMap(PriceRow).init(self.allocator);
        } else {
            self.allocator.free(model);
        }

        const group_gop = try gop.value_ptr.getOrPut(group);
        if (group_gop.found_existing) {
            self.allocator.free(group);
        } else {
            group_gop.key_ptr.* = group;
        }

        group_gop.value_ptr.* = price;
    }

    /// 删除一行并返回它。开销：O(1)。被清空的模型桶保留在原处（数量受模型数
    /// 约束，由下一次快照重建修剪），避免每次删除多付一轮锁。
    pub fn remove(self: *PricingSnapshot, model: []const u8, group: []const u8) ?PriceRow {
        self.lock.lock();
        defer self.lock.unlock();
        const bucket = self.rows.getPtr(model) orelse return null;
        const removed = bucket.fetchRemove(group) orelse return null;
        self.allocator.free(removed.key);

        return removed.value;
    }

    /// 精确 `(model, group)` 行，依次回退到该模型的 [`pricing_baseline_group`] 桶与
    /// [`pricing_wildcard_group`] 桶。
    /// 开销：O(1)，零分配（查询借用两个键）。
    pub fn lookup(self: *PricingSnapshot, model: []const u8, group: []const u8) ?PriceRow {
        self.lock.lock();
        defer self.lock.unlock();
        const bucket = self.rows.getPtr(model) orelse return null;
        if (bucket.getPtr(group)) |row| return row.*;

        if (bucket.getPtr(pricing_baseline_group)) |row| return row.*;
        if (bucket.getPtr(pricing_wildcard_group)) |row| return row.*;

        return null;
    }

    pub fn count(self: *PricingSnapshot) usize {
        self.lock.lock();
        defer self.lock.unlock();
        var total: usize = 0;
        var iterator = self.rows.iterator();
        while (iterator.next()) |entry| total += entry.value_ptr.count();

        return total;
    }
};

/// 一行计费。单位：“内部单位” 每 1M token（[`internal_units_per_dollar`] 内部单位
/// = $1）。
///
/// 生产在目录加载器里用 [`fromDollars`] 把 `model_prices` 表的原始 **$/M** 值换算
/// 后填充；**绝不直接把美元值放在这里** —— 曾漏掉这次换算，配额闸门的成本估算
/// 返回 0，导致生产里 “balance < estimate → 402” 空转。
pub const PriceRow = struct {
    input_per_m: f64,
    output_per_m: f64,
    /// prompt 缓存读取折扣（前缀缓存命中的读）。
    cache_per_m: f64,

    /// 把目录里的 **$/M** 三元组换算成内部单位/M 的一行。
    ///
    /// 目录加载器必须走这里：字段直接塞美元值会让
    /// [`estimateMaxOutputCost`] 与 `metering.pricing.priceOf` 差 `500_000` 倍。
    pub fn fromDollars(input_per_m: f64, output_per_m: f64, cache_per_m: f64) PriceRow {
        return .{
            .input_per_m = input_per_m * internal_units_per_dollar,
            .output_per_m = output_per_m * internal_units_per_dollar,
            .cache_per_m = cache_per_m * internal_units_per_dollar,
        };
    }

    pub fn fromJsonValue(allocator: Allocator, value: std.json.Value) Allocator.Error!records.ParseOutcome(PriceRow) {
        const object = switch (value) {
            .object => |inner| inner,
            else => return records.failOutcome(PriceRow, allocator, "price row: expected a JSON object", .{}),
        };

        return .{ .value = .{
            .input_per_m = records.jsonGetFloat(object, "input_per_m") orelse 0.0,
            .output_per_m = records.jsonGetFloat(object, "output_per_m") orelse 0.0,
            .cache_per_m = records.jsonGetFloat(object, "cache_per_m") orelse 0.0,
        } };
    }

    pub fn toJson(self: *const PriceRow, allocator: Allocator) Allocator.Error![]u8 {
        return std.json.Stringify.valueAlloc(allocator, self.*, .{});
    }
};

/// 从输出 token 上限估算成本。目前排除输入与缓存命中 token，避免重复计费。
///
/// 只估算 `output_per_m × max_tokens`；真实的输入/缓存消耗由计量层在结算时写回
/// 余额。
///
/// 单位约定：`output_per_m` 是每百万内部单位（`$1/500_000 = 500_000` 内部
/// 单位/M），`max_tokens` 是 token 数，除以 1e6 得到内部单位。`ceil` 向上取整
/// （`output_per_m` 为 0 或 `max_tokens` 为 0 仍得 0），与计量层的向上取整一致。
pub fn estimateMaxOutputCost(price: *const PriceRow, max_tokens: u32) i64 {
    const value = price.output_per_m * @as(f64, @floatFromInt(max_tokens)) / 1_000_000.0;
    const rounded = @ceil(value);

    if (std.math.isNan(rounded)) return 0;

    const max_value: f64 = @floatFromInt(std.math.maxInt(i64));
    const min_value: f64 = @floatFromInt(std.math.minInt(i64));

    if (rounded >= max_value) return std.math.maxInt(i64);
    if (rounded <= min_value) return std.math.minInt(i64);

    return @trunc(rounded);
}

// ============================================================================
// QuotaSnapshot —— token_key → 剩余额度（i64，内部单位）
// ============================================================================

/// 余额表的一行（`entries` 的返回元素；`token_key` 归调用方所有）。
pub const QuotaEntry = struct {
    token_key: []const u8,
    remaining: i64,
};

/// 额度快照（键 = `TokenRecord.meta.key` 字符串）。
///
/// 单一余额表、按 token 索引；需要时再按用户维度拆分。
pub const QuotaSnapshot = struct {
    allocator: Allocator,
    lock: SpinLock = .{},
    by_token: std.StringHashMap(i64),

    pub fn init(allocator: Allocator) QuotaSnapshot {
        return .{ .allocator = allocator, .by_token = std.StringHashMap(i64).init(allocator) };
    }

    pub fn deinit(self: *QuotaSnapshot) void {
        var iterator = self.by_token.iterator();
        while (iterator.next()) |entry| self.allocator.free(entry.key_ptr.*);
        self.by_token.deinit();
    }

    /// 插入或替换（接管 `token_key` 所有权）。
    pub fn upsert(self: *QuotaSnapshot, token_key: []const u8, amount: i64) Allocator.Error!void {
        self.lock.lock();
        defer self.lock.unlock();
        const gop = try self.by_token.getOrPut(token_key);
        if (gop.found_existing) {
            self.allocator.free(token_key);
        } else {
            gop.key_ptr.* = token_key;
        }

        gop.value_ptr.* = amount;
    }

    /// 余额增减（饱和运算，与 Rust `saturating_add` 一致）。
    pub fn add(self: *QuotaSnapshot, token_key: []const u8, delta: i64) Allocator.Error!void {
        const owned = try self.allocator.dupe(u8, token_key);
        errdefer self.allocator.free(owned);

        self.lock.lock();
        defer self.lock.unlock();

        const gop = try self.by_token.getOrPut(owned);
        if (gop.found_existing) {
            self.allocator.free(owned);
            gop.value_ptr.* = gop.value_ptr.* +| delta;
        } else {
            gop.key_ptr.* = owned;
            gop.value_ptr.* = delta;
        }
    }

    /// 删除并返回剩余额度（键随之释放）。
    pub fn remove(self: *QuotaSnapshot, token_key: []const u8) ?i64 {
        self.lock.lock();
        defer self.lock.unlock();
        const removed = self.by_token.fetchRemove(token_key) orelse return null;
        self.allocator.free(removed.key);

        return removed.value;
    }

    /// token 剩余额度；缺失 → 0（保守拒绝 = 视为额度不足）。
    pub fn remaining(self: *QuotaSnapshot, token_key: []const u8) i64 {
        self.lock.lock();
        defer self.lock.unlock();
        return self.by_token.get(token_key) orelse 0;
    }

    /// 全部 `(token_key, remaining)` 对（键复制到 `allocator`，调用方负责释放）。
    /// 供 `MemoryLedger::reseed` 从新快照覆盖余额、同时保留在途 hold。
    pub fn entries(self: *QuotaSnapshot, allocator: Allocator) Allocator.Error![]QuotaEntry {
        self.lock.lock();
        defer self.lock.unlock();
        const out = try allocator.alloc(QuotaEntry, self.by_token.count());
        var filled: usize = 0;
        errdefer {
            for (out[0..filled]) |entry| allocator.free(entry.token_key);
            allocator.free(out);
        }

        var iterator = self.by_token.iterator();
        while (iterator.next()) |entry| {
            out[filled] = .{
                .token_key = try allocator.dupe(u8, entry.key_ptr.*),
                .remaining = entry.value_ptr.*,
            };
            filled += 1;
        }

        return out;
    }

    /// 释放 [`entries`] 的返回切片。
    pub fn freeEntries(allocator: Allocator, entries_slice: []QuotaEntry) void {
        for (entries_slice) |entry| allocator.free(entry.token_key);
        allocator.free(entries_slice);
    }
};

// ============================================================================
// GroupSnapshot —— 组名 → GroupEntry（组级模型白名单 + 倍率）
// ============================================================================

/// 一个组的配置：组级模型白名单与组倍率（`api_groups` 的组语义）。
pub const GroupEntry = struct {
    /// 该组允许的模型名，支持与闸门模型匹配器相同的尾部 `*` 通配；空 = 该组
    /// 不限制模型。
    allowed_models: []const []const u8 = &.{},
    /// 组倍率，默认 1.0（中性值，不放大计费）。
    multiplier: f64 = 1.0,
    /// 管理台启用位（对应 `api_groups.status = 1`）；false = 管理台禁用，
    /// 闸门拒绝该组的所有请求（见 [`GroupSnapshot.isDisabled`]）。
    enabled: bool = true,

    pub const initial: GroupEntry = .{};

    pub fn deinit(self: *const GroupEntry, allocator: Allocator) void {
        records.freeList(allocator, self.allowed_models);
    }

    pub fn deepDupe(self: GroupEntry, allocator: Allocator) Allocator.Error!GroupEntry {
        return .{
            .allowed_models = try records.dupeList(allocator, self.allowed_models),
            .multiplier = self.multiplier,
            .enabled = self.enabled,
        };
    }
};

/// 组快照（组名 → [`GroupEntry`]）。
///
/// 与其他快照不同（`DashMap` 内部可变 + 增量 `&self` upsert），组是低频配置、
/// 由 sync 整体推送，因此用普通 `HashMap` + `&mut self` upsert：reload 路径构建
/// 全新快照并整体替换，这样 `allowedModels` 可以零拷贝返回切片。
pub const GroupSnapshot = struct {
    allocator: Allocator,
    by_name: std.StringHashMap(GroupEntry),

    pub fn init(allocator: Allocator) GroupSnapshot {
        return .{ .allocator = allocator, .by_name = std.StringHashMap(GroupEntry).init(allocator) };
    }

    pub fn deinit(self: *GroupSnapshot) void {
        var iterator = self.by_name.iterator();
        while (iterator.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit(self.allocator);
        }
        self.by_name.deinit();
    }

    /// 插入或覆盖一个组的配置（接管 `name` 与 `entry` 所有权）。
    ///
    /// 倍率是金融乘数；非法值（≤0 / NaN / inf）在控制面写入侧校验，这里是第二道
    /// 防线，防止脏数据经 sync 进入快照污染计费 —— 非法值回退到中性 1.0。
    pub fn upsert(self: *GroupSnapshot, name: []const u8, entry_in: GroupEntry) Allocator.Error!void {
        var entry = entry_in;
        if (!std.math.isFinite(entry.multiplier) or entry.multiplier <= 0.0) {
            std.log.scoped(.gateway_core).warn(
                "GroupEntry.multiplier invalid (group={s}, multiplier={d}), falling back to 1.0",
                .{ name, entry.multiplier },
            );
            entry.multiplier = 1.0;
        }

        const gop = try self.by_name.getOrPut(name);
        if (gop.found_existing) {
            self.allocator.free(name);
            gop.value_ptr.deinit(self.allocator);
        } else {
            gop.key_ptr.* = name;
        }

        gop.value_ptr.* = entry;
    }

    /// 组的模型白名单；组缺失（未配置）→ null。
    pub fn allowedModels(self: *const GroupSnapshot, group: []const u8) ?[]const []const u8 {
        const entry = self.by_name.getPtr(group) orelse return null;
        return entry.allowed_models;
    }

    /// 组倍率；组缺失 → 1.0（中性回退）。
    pub fn multiplier(self: *const GroupSnapshot, group: []const u8) f64 {
        const entry = self.by_name.getPtr(group) orelse return 1.0;
        return entry.multiplier;
    }

    /// 组是否被管理台显式禁用（存在于快照且 `enabled = false`）。
    /// 未知组返回 false —— “未配置” 不阻断，fail-open 语义不变。
    pub fn isDisabled(self: *const GroupSnapshot, group: []const u8) bool {
        const entry = self.by_name.getPtr(group) orelse return false;
        return !entry.enabled;
    }

    pub fn count(self: *const GroupSnapshot) usize {
        return self.by_name.count();
    }
};

// ============================================================================
// 共享快照句柄（读写锁，不是引用计数）
// ============================================================================

/// 一个可整体替换的共享快照单元。
///
/// 读者持有共享锁读取当前值；发布者持有独占锁替换并释放旧值。
/// 因此没有 generation、退役链或读者计数：旧值被释放时一定没有读者。
///
/// 契约：
/// - `acquire` 与 `Lease.release` 成对；同一快照的 `publish` 不能在租约内调用。
/// - `reserve` 只分配，`publish` 才发布；这样多个快照可以先把可能失败的分配做完。
/// - `deinit` 要求没有未释放的租约。
pub fn SharedSnapshot(comptime T: type) type {
    return struct {
        const Self = @This();

        /// 读租约：持有期间 `value` 不会被 publish 释放。
        /// 实现不是引用计数，而是共享读锁；publish 取独占锁，因此旧值
        /// 只有在所有读者 `release` 之后才可能被替换和释放。
        pub const Lease = struct {
            cell: *Self,
            value: *T,

            pub fn release(self: Lease) void {
                self.cell.lock.unlockShared();
            }
        };

        allocator: Allocator,
        lock: RwSpinLock = .{},
        current: ?*T,

        /// 构造一个尚未发布值的单元：读者拿到 null 租约，直到第一次发布。
        pub fn initEmpty(allocator: Allocator) Allocator.Error!*Self {
            const self = try allocator.create(Self);
            self.* = .{ .allocator = allocator, .current = null };
            return self;
        }

        /// 构造并发布初始值（接管 `value` 所有权）。
        pub fn init(allocator: Allocator, value: T) Allocator.Error!*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);

            const boxed = try allocator.create(T);
            boxed.* = value;

            self.* = .{ .allocator = allocator, .current = boxed };
            return self;
        }

        pub fn deinit(self: *Self) void {
            // 调用方必须没有未释放的租约；独占锁同时保证发布/读取完成。
            self.lock.lock();
            const current = self.current;
            self.current = null;
            self.lock.unlock();

            if (current) |value| destroyValue(self.allocator, value);
            self.allocator.destroy(self);
        }

        /// 当前值的读租约；尚未发布 → null。
        pub fn tryAcquire(self: *Self) ?Lease {
            self.lock.lockShared();
            const current = self.current orelse {
                self.lock.unlockShared();
                return null;
            };
            return .{ .cell = self, .value = current };
        }

        /// 当前值的读租约。仅用于保证已发布值的单元；未发布是编程错误。
        pub fn acquire(self: *Self) Lease {
            return self.tryAcquire() orelse @panic("SharedSnapshot has no published value");
        }

        /// 先分配并填充一代新值，再发布。分配失败时旧值不变。
        pub fn reserve(self: *Self) Allocator.Error!*T {
            return try self.allocator.create(T);
        }

        /// 发布已填充的新值。独占锁等待所有读租约释放后，替换并释放旧值。
        pub fn publish(self: *Self, boxed: *T) void {
            self.lock.lock();
            const previous = self.current;
            self.current = boxed;
            self.lock.unlock();

            if (previous) |old| destroyValue(self.allocator, old);
        }

        /// 丢弃尚未发布的预留。
        pub fn discard(self: *Self, boxed: *T) void {
            self.allocator.destroy(boxed);
        }

        fn destroyValue(allocator: Allocator, value: *T) void {
            // `@hasDecl` 只接受容器类型；值类型（例如 `usize`）没有析构钩子。
            switch (@typeInfo(T)) {
                .@"struct", .@"union", .@"enum", .@"opaque" => {
                    if (comptime @hasDecl(T, "deinit")) value.deinit();
                },
                else => {},
            }
            allocator.destroy(value);
        }
    };
}
/// 一条预算快照（发放时从商品限额复制）。
pub const GrantBudget = struct {
    target: []const u8,
    unit: []const u8,
    period: []const u8,
    limit_value: i64,
    used_value: i64,

    pub fn deinit(self: *const GrantBudget, allocator: Allocator) void {
        allocator.free(self.target);
        allocator.free(self.unit);
        allocator.free(self.period);
    }
};

/// 一行商品价目（内部单位/M）与倍率。
pub const GrantPrice = struct {
    model_pattern: []const u8,
    price: PriceRow,
    multiplier: f64 = 1.0,

    pub fn deinit(self: *const GrantPrice, allocator: Allocator) void {
        allocator.free(self.model_pattern);
    }
};

/// 用户持有的一次发放实例。
pub const GrantEntry = struct {
    key: []const u8,
    user_key: []const u8,
    product_key: []const u8,
    priority: i64 = 0,
    granted_at: []const u8,
    expires_at: ?[]const u8 = null,
    access: []const []const u8 = &.{},
    prices: []GrantPrice = &.{},
    budgets: []GrantBudget = &.{},

    pub fn deinit(self: *const GrantEntry, allocator: Allocator) void {
        allocator.free(self.key);
        allocator.free(self.user_key);
        allocator.free(self.product_key);
        allocator.free(self.granted_at);
        if (self.expires_at) |text| allocator.free(text);
        for (self.access) |item| allocator.free(item);
        if (self.access.len != 0) allocator.free(self.access);
        for (self.prices) |*price| price.deinit(allocator);
        if (self.prices.len != 0) allocator.free(self.prices);
        for (self.budgets) |*budget| budget.deinit(allocator);
        if (self.budgets.len != 0) allocator.free(self.budgets);
    }
};

/// 按用户索引的权益快照；候选解析是纯内存线性扫描（单用户权益数量很小）。
pub const GrantSnapshot = struct {
    allocator: Allocator,
    lock: SpinLock = .{},
    by_user: std.StringHashMap(std.ArrayListUnmanaged(GrantEntry)),

    pub fn init(allocator: Allocator) GrantSnapshot {
        return .{ .allocator = allocator, .by_user = std.StringHashMap(std.ArrayListUnmanaged(GrantEntry)).init(allocator) };
    }

    pub fn deinit(self: *GrantSnapshot) void {
        var iterator = self.by_user.iterator();
        while (iterator.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            for (entry.value_ptr.items) |*grant| grant.deinit(self.allocator);
            entry.value_ptr.deinit(self.allocator);
        }
        self.by_user.deinit();
    }

    /// 插入一条权益（接管 `entry` 与 `user_key` 的所有权）。
    pub fn upsert(self: *GrantSnapshot, user_key: []const u8, entry: GrantEntry) Allocator.Error!void {
        self.lock.lock();
        defer self.lock.unlock();

        const gop = try self.by_user.getOrPut(user_key);
        if (!gop.found_existing) {
            gop.key_ptr.* = user_key;
            gop.value_ptr.* = .empty;
        } else {
            self.allocator.free(user_key);
        }
        try gop.value_ptr.append(self.allocator, entry);
    }

    /// 解析结果：命中 / 全部候选预算耗尽 / 无候选。
    pub const Resolution = union(enum) {
        found: Resolved,
        exhausted,
        none,
    };

    pub const Resolved = struct {
        key: []const u8,
        price: ?PriceRow = null,
        multiplier: f64 = 1.0,
    };

    /// 一对一判定：只取 Access 命中的最高优先级权益，由它单独决定本次请求。
    ///
    /// - `.found`     该权益预算足够 → 用它的价目与倍率
    /// - `.exhausted` 该权益预算耗尽 → 402，**不降级**到下一优先级
    /// - `.none`      没有任何权益命中这个模型 → 回落分组路径
    ///
    /// 不做的：跨权益的组合降级。那类"多权限谁来生效"的决策属于管理面投影
    /// 与业务层，不在请求热路径里做优先级+预算的多轮扫描。
    pub fn resolve(self: *GrantSnapshot, user_key: []const u8, model: []const u8) Resolution {
        self.lock.lock();
        defer self.lock.unlock();

        const list = self.by_user.getPtr(user_key) orelse return .none;

        var best: ?*const GrantEntry = null;
        for (list.items) |*grant| {
            if (!accessAllows(grant.access, model)) continue;
            if (best) |current| {
                if (grant.priority > current.priority or
                    (grant.priority == current.priority and std.mem.order(u8, grant.granted_at, current.granted_at) == .gt))
                {
                    best = grant;
                }
            } else {
                best = grant;
            }
        }

        const grant = best orelse return .none;
        if (!budgetsPermit(grant.budgets, model)) return .exhausted;

        return .{ .found = .{
            .key = grant.key,
            .price = matchPrice(grant.prices, model),
            .multiplier = matchMultiplier(grant.prices, model),
        } };
    }
};

/// Access 白名单：空 = 不限制；pattern 支持尾部 `*` 通配。
pub fn accessAllows(access: []const []const u8, model: []const u8) bool {
    if (access.len == 0) return true;
    for (access) |pattern| {
        // 资源串可以带 `model:` 命名空间前缀，匹配时剥掉。
        const prefix = "model:";
        const bare = if (std.mem.startsWith(u8, pattern, prefix)) pattern[prefix.len..] else pattern;
        if (matchModelPublic(bare, model)) return true;
    }
    return false;
}

/// 精确或尾部 `*` 前缀匹配。
pub fn matchModelPublic(pattern: []const u8, name: []const u8) bool {
    if (std.mem.eql(u8, pattern, name)) return true;
    if (pattern.len > 0 and pattern[pattern.len - 1] == '*') {
        return std.mem.startsWith(u8, name, pattern[0 .. pattern.len - 1]);
    }
    return false;
}

/// 预算判定：命中的每条预算都必须仍有余额（AND 语义）。
pub fn budgetsPermit(budgets: []const GrantBudget, model: []const u8) bool {
    for (budgets) |budget| {
        if (!budgetTargetMatches(budget.target, model)) continue;
        if (budget.used_value >= budget.limit_value) return false;
    }
    return true;
}

fn budgetTargetMatches(target: []const u8, model: []const u8) bool {
    if (target.len == 0) return true;
    const prefix = "model:";
    if (std.mem.startsWith(u8, target, prefix)) return matchModelPublic(target[prefix.len..], model);
    if (std.mem.eql(u8, target, "*")) return true;
    return std.mem.eql(u8, target, model);
}

fn matchPrice(prices: []const GrantPrice, model: []const u8) ?PriceRow {
    for (prices) |price| {
        if (matchModelPublic(price.model_pattern, model)) return price.price;
    }
    return null;
}

fn matchMultiplier(prices: []const GrantPrice, model: []const u8) f64 {
    for (prices) |price| {
        if (matchModelPublic(price.model_pattern, model)) return price.multiplier;
    }
    return 1.0;
}

pub const GrantSnapshotHandle = *SharedSnapshot(GrantSnapshot);

pub const TokenSnapshotHandle = *SharedSnapshot(TokenSnapshot);
pub const UserSnapshotHandle = *SharedSnapshot(UserSnapshot);
pub const PricingSnapshotHandle = *SharedSnapshot(PricingSnapshot);
pub const QuotaSnapshotHandle = *SharedSnapshot(QuotaSnapshot);
pub const GroupSnapshotHandle = *SharedSnapshot(GroupSnapshot);

test "定价快照回退到 default 组" {
    const allocator = std.testing.allocator;
    var snapshot = PricingSnapshot.init(allocator);
    defer snapshot.deinit();
    try snapshot.upsert(try allocator.dupe(u8, "gpt-4o"), try allocator.dupe(u8, pricing_baseline_group), .{
        .input_per_m = 1.0,
        .output_per_m = 2.0,
        .cache_per_m = 0.5,
    });
    const row = snapshot.lookup("gpt-4o", "vip").?;
    try std.testing.expectEqual(@as(f64, 2.0), row.output_per_m);
    try std.testing.expectEqual(@as(usize, 1), snapshot.count());
    try std.testing.expect(estimateMaxOutputCost(&row, 500_000) == 1);
}

test "定价快照回退到通配组" {
    // 目录按模型统一计价时只写通配桶（`pricing_wildcard_group`）；任何请求组都必须
    // 命中它，否则配额闸门的估算恒为 0，402 永不触发。
    const allocator = std.testing.allocator;
    var snapshot = PricingSnapshot.init(allocator);
    defer snapshot.deinit();
    try snapshot.upsert(
        try allocator.dupe(u8, "gpt-4o"),
        try allocator.dupe(u8, pricing_wildcard_group),
        .{ .input_per_m = 3.0, .output_per_m = 4.0, .cache_per_m = 0.0 },
    );
    try std.testing.expectEqual(@as(f64, 4.0), snapshot.lookup("gpt-4o", "vip").?.output_per_m);
    try std.testing.expectEqual(@as(f64, 4.0), snapshot.lookup("gpt-4o", pricing_baseline_group).?.output_per_m);
    try std.testing.expectEqual(@as(f64, 4.0), snapshot.lookup("gpt-4o", pricing_wildcard_group).?.output_per_m);
}

test "定价快照优先匹配精确组而非 default 组和通配组" {
    const allocator = std.testing.allocator;
    var snapshot = PricingSnapshot.init(allocator);
    defer snapshot.deinit();
    try snapshot.upsert(
        try allocator.dupe(u8, "gpt-4o"),
        try allocator.dupe(u8, pricing_wildcard_group),
        .{ .input_per_m = 1.0, .output_per_m = 1.0, .cache_per_m = 0.0 },
    );
    try snapshot.upsert(
        try allocator.dupe(u8, "gpt-4o"),
        try allocator.dupe(u8, pricing_baseline_group),
        .{ .input_per_m = 2.0, .output_per_m = 2.0, .cache_per_m = 0.0 },
    );
    try snapshot.upsert(
        try allocator.dupe(u8, "gpt-4o"),
        try allocator.dupe(u8, "vip"),
        .{ .input_per_m = 3.0, .output_per_m = 3.0, .cache_per_m = 0.0 },
    );
    try std.testing.expectEqual(@as(f64, 3.0), snapshot.lookup("gpt-4o", "vip").?.output_per_m);
    try std.testing.expectEqual(@as(f64, 2.0), snapshot.lookup("gpt-4o", "other").?.output_per_m);
    try std.testing.expectEqual(@as(f64, 2.0), snapshot.lookup("gpt-4o", pricing_baseline_group).?.output_per_m);
}

test "PriceRow 将美元价格换算为每百万内部单位" {
    // 目录加载器读到的 $/M 值必须换算成内部单位/M：漏掉换算会让配额估算比实际计费
    // 小 500_000 倍（估算恒为 0）。
    const row = PriceRow.fromDollars(2.5, 15.0, 0.3);
    try std.testing.expectEqual(@as(f64, 2.5 * internal_units_per_dollar), row.input_per_m);
    try std.testing.expectEqual(@as(f64, 15.0 * internal_units_per_dollar), row.output_per_m);
    try std.testing.expectEqual(@as(f64, 0.3 * internal_units_per_dollar), row.cache_per_m);
    // gpt-4o 输出 $15/M、max_tokens=4096 → 7_500_000 * 4096 / 1e6 = 30_720 内部单位，
    // 与 `metering.pricing.priceOf` 的输出同维度。
    try std.testing.expectEqual(@as(i64, 30_720), estimateMaxOutputCost(&row, 4096));
}

test "配额快照饱和累加，缺失 token 返回 0" {
    const allocator = std.testing.allocator;
    var snapshot = QuotaSnapshot.init(allocator);
    defer snapshot.deinit();
    try std.testing.expectEqual(@as(i64, 0), snapshot.remaining("t-1"));
    try snapshot.add("t-1", std.math.maxInt(i64));
    try snapshot.add("t-1", 10);
    try std.testing.expectEqual(std.math.maxInt(i64), snapshot.remaining("t-1"));
    const all = try snapshot.entries(allocator);
    defer QuotaSnapshot.freeEntries(allocator, all);
    try std.testing.expectEqual(@as(usize, 1), all.len);
    try std.testing.expectEqualStrings("t-1", all[0].token_key);
}

test "分组快照校验倍率并记录禁用分组" {
    const allocator = std.testing.allocator;
    var snapshot = GroupSnapshot.init(allocator);
    defer snapshot.deinit();
    try snapshot.upsert(try allocator.dupe(u8, "vip"), .{ .multiplier = -1.0, .enabled = false, .allowed_models = &.{} });
    try std.testing.expectEqual(@as(f64, 1.0), snapshot.multiplier("vip"));
    try std.testing.expect(snapshot.isDisabled("vip"));
    try std.testing.expect(!snapshot.isDisabled("default"));
    try std.testing.expectEqual(null, snapshot.allowedModels("default"));
}

/// 记录自身销毁次数的测试值：`deinit` 同时释放堆负载，testing allocator
/// 能据此证明被替换的代确实被回收，而不是只从索引里消失。
const TrackingSnapshotValue = struct {
    allocator: Allocator,
    destroyed: *usize,
    payload: []u8 = &.{},

    pub fn deinit(self: *TrackingSnapshotValue) void {
        self.allocator.free(self.payload);
        self.destroyed.* += 1;
    }
};
test "共享快照发布后回收旧值并看到新值" {
    const allocator = std.testing.allocator;
    var destroyed: usize = 0;

    const cell = try SharedSnapshot(TrackingSnapshotValue).init(allocator, .{
        .allocator = allocator,
        .destroyed = &destroyed,
        .payload = try allocator.dupe(u8, "old"),
    });
    defer cell.deinit();

    const boxed = try cell.reserve();
    boxed.* = .{
        .allocator = allocator,
        .destroyed = &destroyed,
        .payload = try allocator.dupe(u8, "new"),
    };
    cell.publish(boxed);

    try std.testing.expectEqual(@as(usize, 1), destroyed);
    const lease = cell.acquire();
    try std.testing.expectEqualStrings("new", lease.value.payload);
    lease.release();
}
