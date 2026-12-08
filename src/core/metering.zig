//! `metering` —— 管理面与计量引擎共享的结算词汇。
//!
//! 引擎（`gateway-metering`）拥有预扣、流扫描与结算计算。这里住的是双方约定：
//!
//! - 计价词汇 —— [`ModelPrice`] 与 [`PriceTable`] 端口（计费域在 `model_prices`
//!   表上实现它）。价格*算术*（`gateway_metering.pricing.priceOf`）留在引擎：
//!   那是结算行为，不是词汇。
//! - [`SettleSink`] —— 结算事件的投递通道。库层产出 `UsageEvent`、不认识存储；
//!   应用侧实现这个端口去持久化。
//!
//! 端口在 Zig 里用 “context 指针 + vtable” 表达；实现必须可跨线程并发调用。

const std = @import("std");
const Allocator = std.mem.Allocator;
const records = @import("records.zig");
const gate = @import("gate.zig");

/// 单个模型的价格。
///
/// 可反序列化：引擎的配置表由该类型的反序列化值构建，调用方无需重复定义同字段
/// 结构体。默认值在下面给出；零价格占位不是有意义的价格 —— 真实目录总会设置
/// `input`/`output`。
pub const ModelPrice = struct {
    /// $/M 输入 token。
    input: f64 = 0.0,
    /// $/M 输出 token。
    output: f64 = 0.0,
    /// $/M 缓存读 token。
    cache: f64 = 0.0,
    /// 组倍率（`GroupRecord.rate_multiplier`）；`1.0` = 不调整。
    group_multiplier: f64 = 1.0,

    pub const initial: ModelPrice = .{};

    /// 从 JSON 对象读取（缺字段用默认值）。
    pub fn fromJsonValue(allocator: Allocator, value: std.json.Value) Allocator.Error!records.ParseOutcome(ModelPrice) {
        const object = switch (value) {
            .object => |inner| inner,
            else => return records.failOutcome(ModelPrice, allocator, "model price: expected a JSON object", .{}),
        };

        return .{ .value = .{
            .input = records.jsonGetFloat(object, "input") orelse 0.0,
            .output = records.jsonGetFloat(object, "output") orelse 0.0,
            .cache = records.jsonGetFloat(object, "cache") orelse 0.0,
            .group_multiplier = records.jsonGetFloat(object, "group_multiplier") orelse 1.0,
        } };
    }
};

/// 为 `T` 生成 `PriceTable` 的函数表适配器：`T` 须提供 `lookup(model, group)`。
/// 计费域与测试实现不同，因此按类型参数生成结构体。
fn PriceTableImpl(comptime T: type) type {
    return struct {
        fn lookup(context: *anyopaque, model: []const u8, group: []const u8) ?ModelPrice {
            const self: *T = @ptrCast(@alignCast(context));
            return self.lookup(model, group);
        }
    };
}

/// 价格表端口 —— 目录快照的一个投影。
pub const PriceTable = struct {
    context: *anyopaque,
    vtable: *const Vtable,

    pub const Vtable = struct {
        /// 查询 `(model, group)` 的价格。
        ///
        /// `group` 是请求组名（如 "default" / "vip"）；实现可以按组返回不同价格。
        /// 返回值里的 `group_multiplier` 参与结算算术；请求侧**权威**的组倍率来源
        /// （`GroupRecord.rate_multiplier`）由结算调用方传入，不经过这张表。
        lookup: *const fn (context: *anyopaque, model: []const u8, group: []const u8) ?ModelPrice,
    };

    pub fn lookup(self: PriceTable, model: []const u8, group: []const u8) ?ModelPrice {
        return self.vtable.lookup(self.context, model, group);
    }

    pub fn from(comptime T: type, instance: *T) PriceTable {
        const Impl = PriceTableImpl(T);
        return .{ .context = instance, .vtable = &.{ .lookup = Impl.lookup } };
    }
};

/// 预扣凭据 —— `id` 由计量引擎在准入时签发，随响应旅行直到结算或释放。
pub const Hold = struct {
    id: u64,
    /// 预扣金额（内部计费单位）。
    amount: i64,
    user_key: []const u8,
    token_key: []const u8,

    /// 复制键字符串（构造出的 `Hold` 自持 `user_key` / `token_key`）。
    pub fn init(
        allocator: Allocator,
        id: u64,
        amount: i64,
        user_key: []const u8,
        token_key: []const u8,
    ) Allocator.Error!Hold {
        const owned_user = try allocator.dupe(u8, user_key);
        errdefer allocator.free(owned_user);

        return .{
            .id = id,
            .amount = amount,
            .user_key = owned_user,
            .token_key = try allocator.dupe(u8, token_key),
        };
    }

    pub fn deinit(self: *const Hold, allocator: Allocator) void {
        allocator.free(self.user_key);
        allocator.free(self.token_key);
    }

    pub fn dupe(self: Hold, allocator: Allocator) Allocator.Error!Hold {
        return init(allocator, self.id, self.amount, self.user_key, self.token_key);
    }
};

/// 预扣余额不足。
pub const Insufficient = struct {
    need: i64,
    have: i64,

    /// 余额不足的显示文本。
    pub fn message(self: Insufficient, allocator: Allocator) Allocator.Error![]u8 {
        return std.fmt.allocPrint(allocator, "insufficient balance: need {d}, have {d}", .{ self.need, self.have });
    }
};

/// 预扣结果：成功持有凭据，或余额不足（携带 need/have）。
pub const PreholdOutcome = union(enum) {
    hold: Hold,
    insufficient: Insufficient,

    pub fn deinit(self: *const PreholdOutcome, allocator: Allocator) void {
        switch (self.*) {
            .hold => |hold| hold.deinit(allocator),
            .insufficient => {},
        }
    }
};

/// 为 `T` 生成 `Ledger` 的函数表适配器：`T` 须提供 prehold / settle / release / reseed。
/// 内存账本与测试替身不同，因此按类型参数生成结构体。
fn LedgerImpl(comptime T: type) type {
    return struct {
        fn prehold(context: *anyopaque, user_key: []const u8, token_key: []const u8, estimated: i64) PreholdOutcome {
            const self: *T = @ptrCast(@alignCast(context));
            return self.prehold(user_key, token_key, estimated);
        }
        fn settle(context: *anyopaque, hold: *const Hold, actual: i64) i64 {
            const self: *T = @ptrCast(@alignCast(context));
            return self.settle(hold, actual);
        }
        fn release(context: *anyopaque, hold: *const Hold) void {
            const self: *T = @ptrCast(@alignCast(context));
            self.release(hold);
        }
        fn reseed(context: *anyopaque, quotas: *const gate.QuotaSnapshot) void {
            const self: *T = @ptrCast(@alignCast(context));
            self.reseed(quotas);
        }
    };
}

/// 准入账本端口：prehold / settle / release 必须原子（内存实现用一把互斥锁保护
/// 余额表）。
///
/// - `prehold` 在准入时预留估算成本；余额不足 → [`Insufficient`]。
/// - `settle` 用计量实际成本对账预留：退还差额（正差）或补扣（负差）；返回净差额
///   （负数 = 用户被额外扣费）。
/// - `release` 在请求准入后、结算前失败时全额退还预扣；一个 hold 恰好结算或释放
///   一次。
/// - `reseed` 在 reload 时用新额度快照覆盖余额，同时保留在途 hold，这样 reload
///   之前拿到的预留不会丢。
pub const Ledger = struct {
    context: *anyopaque,
    vtable: *const Vtable,

    pub const Vtable = struct {
        /// 预扣：为 `(user_key, token_key)` 预留 `estimated`；余额不足 →
        /// [`Insufficient`]（此时不产生预留）。
        prehold: *const fn (
            context: *anyopaque,
            user_key: []const u8,
            token_key: []const u8,
            estimated: i64,
        ) PreholdOutcome,
        /// 结算：退还差额（estimated - actual）；actual > estimated 时补扣。
        /// 返回净差额。
        settle: *const fn (context: *anyopaque, hold: *const Hold, actual: i64) i64,
        /// 全额释放预扣。
        release: *const fn (context: *anyopaque, hold: *const Hold) void,
        /// 用新额度快照覆盖余额，保留在途 hold。
        reseed: *const fn (context: *anyopaque, quotas: *const gate.QuotaSnapshot) void,
    };

    pub fn prehold(self: Ledger, user_key: []const u8, token_key: []const u8, estimated: i64) PreholdOutcome {
        return self.vtable.prehold(self.context, user_key, token_key, estimated);
    }

    pub fn settle(self: Ledger, hold: *const Hold, actual: i64) i64 {
        return self.vtable.settle(self.context, hold, actual);
    }

    pub fn release(self: Ledger, hold: *const Hold) void {
        self.vtable.release(self.context, hold);
    }

    pub fn reseed(self: Ledger, quotas: *const gate.QuotaSnapshot) void {
        self.vtable.reseed(self.context, quotas);
    }

    pub fn from(comptime T: type, instance: *T) Ledger {
        const Impl = LedgerImpl(T);
        return .{
            .context = instance,
            .vtable = &.{
                .prehold = Impl.prehold,
                .settle = Impl.settle,
                .release = Impl.release,
                .reseed = Impl.reseed,
            },
        };
    }
};

/// 为 `T` 生成 `SettleSink` 的函数表适配器：`T` 须提供 `submit(event)`。
/// 投递实现不同，因此按类型参数生成结构体。
fn SettleSinkImpl(comptime T: type) type {
    return struct {
        fn submit(context: *anyopaque, event: *const records.UsageEvent) void {
            const self: *T = @ptrCast(@alignCast(context));
            self.submit(event);
        }
    };
}

/// 结算产物投递通道：应用侧实现（写 `usage_logs` / 扣内存额度）。
///
/// 库层只产出事件、不认识存储。实现必须**非阻塞或快速返回**：`submit` 在热路径
/// （流结束 / 响应提交点）同步调用，慢实现会卡住转发流水线 —— 重活（持久化、
/// 推送）自己丢到后台。
pub const SettleSink = struct {
    context: *anyopaque,
    vtable: *const Vtable,

    pub const Vtable = struct {
        /// 提交一个结算事件。记录身份（sync key / 版本 / origin / 时间）由实现
        /// 在包装并持久化事件时赋值；幂等属于该消费方（按赋值的键去重，绝不重复
        /// 记账）。
        ///
        /// `event` 按引用传入，不负责释放：调用方在 `submit` 返回后立即用请求分配器
        /// `deinit` 它。异步实现必须用自己的长寿命分配器深拷贝（`UsageEvent.dupe`）
        /// 后才能跨调用保留；绝不能只保存这个切片指针。
        submit: *const fn (context: *anyopaque, event: *const records.UsageEvent) void,
    };

    pub fn submit(self: SettleSink, event: *const records.UsageEvent) void {
        self.vtable.submit(self.context, event);
    }

    pub fn from(comptime T: type, instance: *T) SettleSink {
        const Impl = SettleSinkImpl(T);
        return .{ .context = instance, .vtable = &.{ .submit = Impl.submit } };
    }
};

test "模型价格默认使用中性倍率" {
    const allocator = std.testing.allocator;
    var document = try std.json.parseFromSlice(std.json.Value, allocator, "{\"input\":1.5}", .{});
    defer document.deinit();
    const outcome = try ModelPrice.fromJsonValue(allocator, document.value);
    switch (outcome) {
        .value => |price| {
            try std.testing.expectEqual(@as(f64, 1.5), price.input);
            try std.testing.expectEqual(@as(f64, 0.0), price.output);
            try std.testing.expectEqual(@as(f64, 1.0), price.group_multiplier);
        },
        .failure => return error.UnexpectedParseFailure,
    }
}

test "Hold 持有身份键，Insufficient 格式化消息" {
    const allocator = std.testing.allocator;
    const hold = try Hold.init(allocator, 7, 100, "user-1", "token-1");
    defer hold.deinit(allocator);
    try std.testing.expectEqualStrings("user-1", hold.user_key);
    const text = try (Insufficient{ .need = 100, .have = 40 }).message(allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("insufficient balance: need 100, have 40", text);
}
