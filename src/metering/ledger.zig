//! 内存账本 —— prehold / settle / release 的原子操作面。
//!
//! 参考：new-api `open_billing_session.go`（请求级计费会话）+
//! `resolve_funding_source.go`（钱包/订阅双资金来源）。V1：单一钱包余额槽；
//! V2：订阅窗口（由计费域签发）。
//!
//! ## 设计要点
//!
//! [`gateway_core.metering.Ledger`] 端口的 vtable 不带 `Io`，而 Zig 0.17 的阻塞锁
//! 移进了 `std.Io`（需要 `Io` 参数），因此与 `gateway_core.gate` 一致，用
//! [`gateway_core.gate.SpinLock`]（一把真原子互斥）保护余额表与预扣表。锁序：
//! `balances` → `holds`，`release` 与 `settle` 共用同一个临界区移除在途记录并退款。
//!
//! 所有内部分配失败都终止进程：端口签名不携带 error union
//! （[`gateway_core.metering.PreholdOutcome`] 只有 hold/insufficient）。

const std = @import("std");
const Allocator = std.mem.Allocator;

const gateway_core = @import("gateway_core");
const gate = gateway_core.gate;
const metering = gateway_core.metering;

/// 结算投递端口 —— 端口住在注入面；在此重导出，使 `ledger.SettleSink` 路径
/// 继续可解析。
pub const SettleSink = metering.SettleSink;

/// 准入账本端口：从 `gateway_core.metering` 重导出，使管理面（api-gateway-state）
/// 不必依赖计量引擎就能命名它。
pub const Hold = metering.Hold;
pub const Insufficient = metering.Insufficient;
pub const Ledger = metering.Ledger;

/// 为 `T` 生成 `BalanceLedger` 的查询适配器：`T` 须提供 `available(user_key, token_key)`。
/// 账本实现不同，因此按类型参数生成结构体；普通函数体内仍不声明类型。
fn BalanceLedgerImpl(comptime T: type) type {
    return struct {
        fn available(context: *anyopaque, user_key: []const u8, token_key: []const u8) i64 {
            const self: *T = @ptrCast(@alignCast(context));
            return self.available(user_key, token_key);
        }
    };
}

/// 余额查询侧 —— 对账本可用额度的只读访问。
///
/// 组合端口：内嵌 [`Ledger`] 端口加一个 `available` 函数表项。实现必须同时
/// 满足两侧（通常经 [`from`] 生成）。
pub const BalanceLedger = struct {
    ledger: Ledger,
    context: *anyopaque,
    vtable: *const Vtable,

    pub const Vtable = struct {
        /// 准入读取：可用 = 额度 - 已用 - 已预扣。
        available: *const fn (context: *anyopaque, user_key: []const u8, token_key: []const u8) i64,
    };

    pub fn available(self: BalanceLedger, user_key: []const u8, token_key: []const u8) i64 {
        return self.vtable.available(self.context, user_key, token_key);
    }

    /// 由同时实现 [`Ledger`] 四个操作与 `available` 的类型构造组合端口。
    pub fn from(comptime T: type, instance: *T) BalanceLedger {
        const Impl = BalanceLedgerImpl(T);
        return .{
            .ledger = Ledger.from(T, instance),
            .context = instance,
            .vtable = &.{ .available = Impl.available },
        };
    }
};

pub const MemoryLedger = struct {
    allocator: Allocator,
    /// `token_key` → 余额（内部单位）。一个 token 恰好属于一个用户，所以余额表按 token
    /// 索引；`user_key` 随 [`Hold`] 记录旅行，仅用于归属。
    balances: std.StringHashMapUnmanaged(i64) = .empty,
    /// 预扣记录：`hold_id` →（`user_key`, `token_key`, amount）。
    holds: std.AutoHashMapUnmanaged(u64, HoldRecord) = .empty,
    /// 全局 `hold_id` 计数器。
    next_id: std.atomic.Value(u64) = .init(1),
    balances_lock: gate.SpinLock = .{},
    holds_lock: gate.SpinLock = .{},

    /// 预扣记录的值形状。
    pub const HoldRecord = struct {
        user_key: []u8,
        token_key: []u8,
        amount: i64,
    };

    pub fn init(allocator: Allocator) MemoryLedger {
        return .{ .allocator = allocator };
    }

    /// 释放两张表。调用时必须没有其它线程在用。
    pub fn deinit(self: *MemoryLedger) void {
        self.balances_lock.lock();
        var balance_iterator = self.balances.iterator();
        while (balance_iterator.next()) |entry| self.allocator.free(entry.key_ptr.*);
        self.balances.deinit(self.allocator);
        self.balances = .empty;
        self.balances_lock.unlock();

        self.holds_lock.lock();
        var hold_iterator = self.holds.iterator();
        while (hold_iterator.next()) |entry| {
            self.allocator.free(entry.value_ptr.user_key);
            self.allocator.free(entry.value_ptr.token_key);
        }

        self.holds.deinit(self.allocator);
        self.holds = .empty;
        self.holds_lock.unlock();
    }

    /// 设置余额（测试/初始化用）。
    ///
    /// `user_key` 是调用点契约的一部分（归属随 hold 旅行），但余额按 token 索引：
    /// 一个 token 恰好属于一个用户。
    pub fn setBalance(self: *MemoryLedger, user_key: []const u8, token_key: []const u8, amount: i64) void {
        _ = user_key;
        self.balances_lock.lock();
        defer self.balances_lock.unlock();
        self.setBalanceLocked(token_key, amount);
    }

    /// 准入读取：已有余额（缺失 → 0）。
    pub fn available(self: *MemoryLedger, user_key: []const u8, token_key: []const u8) i64 {
        _ = user_key;
        self.balances_lock.lock();
        defer self.balances_lock.unlock();
        return self.balances.get(token_key) orelse 0;
    }

    /// 预扣：为 `(user_key, token_key)` 预留 `estimated`。
    ///
    /// 余额不足 → `.insufficient`（此时不产生预留）；成功 → `.hold`（调用方负责
    /// `deinit` 该凭据）。
    pub fn prehold(self: *MemoryLedger, user_key: []const u8, token_key: []const u8, estimated: i64) metering.PreholdOutcome {
        self.balances_lock.lock();
        defer self.balances_lock.unlock();

        const balance = self.balanceEntryLocked(token_key);
        if (balance.* < estimated) {
            return .{ .insufficient = .{ .need = estimated, .have = balance.* } };
        }

        balance.* -= estimated;
        const id = self.next_id.fetchAdd(1, .seq_cst);

        self.holds_lock.lock();
        defer self.holds_lock.unlock();

        // 账本记录与返回凭据各自持有键副本；任一步 OOM 都按端口契约终止进程。
        const record = HoldRecord{
            .user_key = self.allocator.dupe(u8, user_key) catch allocationFailed(),
            .token_key = self.allocator.dupe(u8, token_key) catch allocationFailed(),
            .amount = estimated,
        };
        self.holds.put(self.allocator, id, record) catch allocationFailed();

        const hold = Hold.init(self.allocator, id, estimated, user_key, token_key) catch allocationFailed();
        return .{ .hold = hold };
    }

    /// 结算：用实际成本对账预留，退还差额（estimated - actual）；actual > estimated 时
    /// 补扣。返回净差额。
    ///
    /// 一个 hold 恰好结算或释放一次：只有预扣记录仍在途时才调整余额；重复 settle
    /// 返回 0 且不改余额（否则同一笔差额会被重复退款/补扣）。
    pub fn settle(self: *MemoryLedger, hold: *const Hold, actual: i64) i64 {
        const diff = hold.amount - actual;
        // 退还差额（或补扣）。
        if (!self.applyHold(hold, diff)) return 0;
        return diff;
    }

    /// 全额释放预扣。
    ///
    /// 一个 hold 恰好结算或释放一次：只有在预扣记录仍在途时才退款，因此重复 release
    /// 不会重复退款。
    ///
    /// 退款与移除在途记录必须在同一临界区内完成：`reseed` 会按当前在途 hold 折扣
    /// 新余额，若移除先于退款发生，重叠的 `reseed` 会装上未折扣的新余额，随后退款
    /// 再把同一笔钱加回去。锁序与 `prehold` / `applyHold` 一致（balances → holds）。
    pub fn release(self: *MemoryLedger, hold: *const Hold) void {
        _ = self.applyHold(hold, hold.amount);
    }

    /// 用新额度快照覆盖余额，保留在途 hold。
    pub fn reseed(self: *MemoryLedger, quotas: *const gate.QuotaSnapshot) void {
        const entries = @constCast(quotas).entries(self.allocator) catch allocationFailed();
        defer gate.QuotaSnapshot.freeEntries(self.allocator, entries);

        // 余额与在途 hold 必须在同一临界区内观察，否则并发 prehold 会被扣两次。
        self.balances_lock.lock();
        defer self.balances_lock.unlock();
        self.holds_lock.lock();
        defer self.holds_lock.unlock();

        for (entries) |entry| self.setBalanceLocked(entry.token_key, entry.remaining);

        // 快照只携带持久额度：在途 hold 是从旧的内存余额里扣掉的，快照里没有反映，
        // 所以单纯覆盖会把仍在预留中的钱变回来。减去每个 token 的在途 hold 总额，
        // 让 reseed 之前拿到的预扣仍被尊重，`available` 也不能把同一笔钱卖两次。

        // 折叠每个 token 的在途 hold 总额；键归本表所有。
        var held_per_token: std.StringHashMapUnmanaged(i64) = .empty;
        defer {
            var iterator = held_per_token.iterator();
            while (iterator.next()) |entry| self.allocator.free(entry.key_ptr.*);
            held_per_token.deinit(self.allocator);
        }

        var hold_iterator = self.holds.iterator();
        while (hold_iterator.next()) |entry| {
            const token_key = entry.value_ptr.token_key;
            const gop = held_per_token.getOrPut(self.allocator, token_key) catch allocationFailed();
            if (!gop.found_existing) {
                gop.key_ptr.* = self.allocator.dupe(u8, token_key) catch allocationFailed();
                gop.value_ptr.* = 0;
            }
            gop.value_ptr.* += entry.value_ptr.amount;
        }

        var iterator = held_per_token.iterator();
        while (iterator.next()) |entry| {
            const balance = self.balanceEntryLocked(entry.key_ptr.*);
            balance.* -= entry.value_ptr.*;
        }
    }

    // ---------- 内部：调用方持锁 ----------

    /// 调整余额并移除预扣记录（settle / release 共用）。
    ///
    /// 先取余额锁、再取预扣记录锁，与 `prehold` 的锁序一致（balances → holds）；
    /// 正的 `delta` 退差额，负的补扣。
    ///
    /// **只有预扣记录仍在途时才改余额**：记录已被另一次 settle / release 移除时返回
    /// `false` 且不碰余额，这是 settle 幂等性的唯一依据。移除必须先于余额调整。
    fn applyHold(self: *MemoryLedger, hold: *const Hold, delta: i64) bool {
        self.balances_lock.lock();
        defer self.balances_lock.unlock();

        self.holds_lock.lock();
        defer self.holds_lock.unlock();

        if (!self.removeHoldLocked(hold.id)) return false;

        const balance = self.balanceEntryLocked(hold.token_key);
        balance.* += delta;
        return true;
    }

    /// 移除预扣记录（并释放它的键）；返回记录是否存在。调用方必须持 `holds_lock`。
    fn removeHoldLocked(self: *MemoryLedger, id: u64) bool {
        const removed = self.holds.fetchRemove(id) orelse return false;
        self.allocator.free(removed.value.user_key);
        self.allocator.free(removed.value.token_key);
        return true;
    }

    /// 设置余额表条目（键被复制）。调用方必须持 `balances_lock`。
    fn setBalanceLocked(self: *MemoryLedger, token_key: []const u8, amount: i64) void {
        const balance = self.balanceEntryLocked(token_key);
        balance.* = amount;
    }

    /// 余额条目的可变指针，缺失则插入 0（表键由本表复制并拥有）。调用方必须持
    /// `balances_lock`。
    fn balanceEntryLocked(self: *MemoryLedger, token_key: []const u8) *i64 {
        const owned = self.allocator.dupe(u8, token_key) catch allocationFailed();
        const gop = self.balances.getOrPut(self.allocator, owned) catch {
            self.allocator.free(owned);
            allocationFailed();
        };

        // 命中已有条目时只释放本次探测键；新条目则把 owned 交给表负责释放。
        if (gop.found_existing) {
            self.allocator.free(owned);
        } else {
            gop.key_ptr.* = owned;
        }
        return gop.value_ptr;
    }
};

/// 端口不携带 error union，内部分配失败终止进程。
fn allocationFailed() noreturn {
    @panic("memory ledger: allocation failed");
}

const __colocated_test_namespace = @This();

// ---- 来自 metering/tests/ledger.zig 的就地测试 ----
pub const test_metering_tests_ledger = struct {
    // 账本测试 —— 验证 prehold、settle 与 release（逐项平移自原测试套件）。

    const std_ct = @import("std");

    const gateway_core_ct = @import("gateway_core");

    const metering_ct = @import("root.zig");

    /// 成功取凭据，余额不足则让测试失败。
    fn expectHold(outcome: metering.PreholdOutcome) !Hold {
        return switch (outcome) {
            .hold => |hold| hold,
            .insufficient => error.UnexpectedInsufficient,
        };
    }

    // 并发语义：预扣/结算必须原子。四个线程各自反复「预扣 100 → 按实际 100 结算」
    // （每次净扣 100），最终余额必须精确等于 初值 - 4×250×100；锁缺失时余额会漂移、
    // 映射表也会被并发写坏。
    const StressContext = struct {
        ledger: *MemoryLedger,
        gpa: std_ct.mem.Allocator,
        iterations: usize,
        failed: std_ct.atomic.Value(bool) = .init(false),

        fn run(self: *StressContext) void {
            var index: usize = 0;
            while (index < self.iterations) : (index += 1) {
                switch (self.ledger.prehold("user1", "tok1", 100)) {
                    .hold => |hold| {
                        defer hold.deinit(self.gpa);
                        _ = self.ledger.settle(&hold, 100);
                    },
                    .insufficient => {
                        self.failed.store(true, .monotonic);
                        return;
                    },
                }
            }
        }
    };

    test "余额充足时账本预扣成功" {
        const gpa = std_ct.testing.allocator;
        var ledger = MemoryLedger.init(gpa);
        defer ledger.deinit();
        ledger.setBalance("user1", "tok1", 1000);

        const hold = try expectHold(ledger.prehold("user1", "tok1", 500));
        defer hold.deinit(gpa);
        try std_ct.testing.expectEqual(@as(i64, 500), hold.amount);
        try std_ct.testing.expectEqualStrings("user1", hold.user_key);
        try std_ct.testing.expectEqualStrings("tok1", hold.token_key);

        // 余额被扣减
        try std_ct.testing.expectEqual(@as(i64, 500), ledger.available("user1", "tok1"));
    }

    test "余额不足时账本预扣失败" {
        const gpa = std_ct.testing.allocator;
        var ledger = MemoryLedger.init(gpa);
        defer ledger.deinit();
        ledger.setBalance("user1", "tok1", 100);

        switch (ledger.prehold("user1", "tok1", 500)) {
            .hold => |hold| {
                hold.deinit(gpa);
                return error.ExpectedInsufficient;
            },
            .insufficient => |insufficient| {
                try std_ct.testing.expectEqual(@as(i64, 500), insufficient.need);
                try std_ct.testing.expectEqual(@as(i64, 100), insufficient.have);
            },
        }
    }

    test "账本结算退还差额" {
        const gpa = std_ct.testing.allocator;
        var ledger = MemoryLedger.init(gpa);
        defer ledger.deinit();
        ledger.setBalance("user1", "tok1", 1000);

        const hold = try expectHold(ledger.prehold("user1", "tok1", 500));
        defer hold.deinit(gpa);
        // 实际只用了 300，因此退 200
        const diff = ledger.settle(&hold, 300);
        try std_ct.testing.expectEqual(@as(i64, 200), diff);
        try std_ct.testing.expectEqual(@as(i64, 700), ledger.available("user1", "tok1"));
    }

    test "实际用量超过估算时账本补扣" {
        const gpa = std_ct.testing.allocator;
        var ledger = MemoryLedger.init(gpa);
        defer ledger.deinit();
        ledger.setBalance("user1", "tok1", 1000);

        const hold = try expectHold(ledger.prehold("user1", "tok1", 500));
        defer hold.deinit(gpa);
        // 实际用了 700，因此额外补扣 200
        const diff = ledger.settle(&hold, 700);
        try std_ct.testing.expectEqual(@as(i64, -200), diff);
        try std_ct.testing.expectEqual(@as(i64, 300), ledger.available("user1", "tok1"));
    }

    test "账本释放恢复全部预扣金额" {
        const gpa = std_ct.testing.allocator;
        var ledger = MemoryLedger.init(gpa);
        defer ledger.deinit();
        ledger.setBalance("user1", "tok1", 1000);

        const hold = try expectHold(ledger.prehold("user1", "tok1", 500));
        defer hold.deinit(gpa);
        ledger.release(&hold);
        try std_ct.testing.expectEqual(@as(i64, 1000), ledger.available("user1", "tok1"));
    }

    test "账本可用余额默认为零" {
        const gpa = std_ct.testing.allocator;
        var ledger = MemoryLedger.init(gpa);
        defer ledger.deinit();
        try std_ct.testing.expectEqual(@as(i64, 0), ledger.available("user1", "tok1"));
    }

    test "不同用户的账本余额相互隔离" {
        const gpa = std_ct.testing.allocator;
        var ledger = MemoryLedger.init(gpa);
        defer ledger.deinit();
        ledger.setBalance("user1", "tok1", 1000);
        ledger.setBalance("user2", "tok2", 500);

        const hold = try expectHold(ledger.prehold("user1", "tok1", 300));
        defer hold.deinit(gpa);
        try std_ct.testing.expectEqual(@as(i64, 700), ledger.available("user1", "tok1"));
        try std_ct.testing.expectEqual(@as(i64, 500), ledger.available("user2", "tok2"));

        _ = ledger.settle(&hold, 200);
        try std_ct.testing.expectEqual(@as(i64, 800), ledger.available("user1", "tok1"));
        try std_ct.testing.expectEqual(@as(i64, 500), ledger.available("user2", "tok2"));
    }

    test "账本释放具有幂等性" {
        // Release 退还全额预扣。重复释放一个已释放的 hold 不得重复退款：`apply_hold` 会
        // 移除预扣记录，所以第二次 release 找不到在途记录，余额停在单次释放的结果。
        const gpa = std_ct.testing.allocator;
        var ledger = MemoryLedger.init(gpa);
        defer ledger.deinit();
        ledger.setBalance("user1", "tok1", 1000);

        const hold = try expectHold(ledger.prehold("user1", "tok1", 500));
        defer hold.deinit(gpa);
        try std_ct.testing.expectEqual(
            @as(i64, 500),
            ledger.available("user1", "tok1"),
        );

        ledger.release(&hold);
        try std_ct.testing.expectEqual(
            @as(i64, 1000),
            ledger.available("user1", "tok1"),
        );

        ledger.release(&hold);
        try std_ct.testing.expectEqual(
            @as(i64, 1000),
            ledger.available("user1", "tok1"),
        );
    }

    test "账本结算幂等且释放后不再生效" {
        // 重复 settle 同一个 hold 不得重复退款/补扣：第一次对账移除预扣记录，之后的
        // settle 返回 0 且余额不动。已被 release 的 hold 再 settle 同样是无操作。
        const gpa = std_ct.testing.allocator;
        var ledger = MemoryLedger.init(gpa);
        defer ledger.deinit();
        ledger.setBalance("user1", "tok1", 1000);

        const hold = try expectHold(ledger.prehold("user1", "tok1", 500));
        defer hold.deinit(gpa);

        // 实际只用了 300：退 200，重复结算不再退。
        try std_ct.testing.expectEqual(@as(i64, 200), ledger.settle(&hold, 300));
        try std_ct.testing.expectEqual(@as(i64, 700), ledger.available("user1", "tok1"));
        try std_ct.testing.expectEqual(@as(i64, 0), ledger.settle(&hold, 300));
        try std_ct.testing.expectEqual(@as(i64, 700), ledger.available("user1", "tok1"));

        // release 之后 settle：hold 已不在途，必须保持 release 的结果。
        const released = try expectHold(ledger.prehold("user1", "tok1", 100));
        defer released.deinit(gpa);
        ledger.release(&released);
        try std_ct.testing.expectEqual(@as(i64, 700), ledger.available("user1", "tok1"));
        try std_ct.testing.expectEqual(@as(i64, 0), ledger.settle(&released, 0));
        try std_ct.testing.expectEqual(@as(i64, 700), ledger.available("user1", "tok1"));

        // 补扣方向（actual > estimated）同样只生效一次。
        const over = try expectHold(ledger.prehold("user1", "tok1", 100));
        defer over.deinit(gpa);
        try std_ct.testing.expectEqual(@as(i64, -50), ledger.settle(&over, 150));
        try std_ct.testing.expectEqual(@as(i64, 550), ledger.available("user1", "tok1"));
        try std_ct.testing.expectEqual(@as(i64, 0), ledger.settle(&over, 150));
        try std_ct.testing.expectEqual(@as(i64, 550), ledger.available("user1", "tok1"));
    }

    test "账本 `reseed` 保留在途预扣" {
        // reseed 用新的额度快照覆盖余额，但快照不携带着内存侧的在途 hold：reseed 之前
        // 拿到的预扣是从旧余额里扣的，数据库行对此一无所知。reseed 必须减去每个 token
        // 的在途 hold 总额，否则 `available` 会显示仍被预留的钱，并发请求可以把同一笔
        // 钱预扣两次。
        const gpa = std_ct.testing.allocator;
        var ledger = MemoryLedger.init(gpa);
        defer ledger.deinit();
        ledger.setBalance("user1", "tok1", 1000);

        const hold = try expectHold(ledger.prehold("user1", "tok1", 500));
        defer hold.deinit(gpa);
        try std_ct.testing.expectEqual(
            @as(i64, 500),
            ledger.available("user1", "tok1"),
        );

        var quotas = gateway_core_ct.gate.QuotaSnapshot.init(gpa);
        defer quotas.deinit();
        try quotas.upsert(try gpa.dupe(u8, "tok1"), 3000);
        ledger.reseed(&quotas);
        try std_ct.testing.expectEqual(
            @as(i64, 2500),
            ledger.available("user1", "tok1"),
        );

        // 500 的预扣里实际用了 300：在 reseed 后的余额上退 200（差额按 reseed 之前拿到
        // 的预扣计算）。
        const diff = ledger.settle(&hold, 300);
        try std_ct.testing.expectEqual(@as(i64, 200), diff);
        try std_ct.testing.expectEqual(
            @as(i64, 2700),
            ledger.available("user1", "tok1"),
        );
    }

    // 经生产使用的 Ledger 接口执行四个操作，再直接核对内存账本余额。
    test "账本端口覆盖完整生命周期" {
        const gpa = std_ct.testing.allocator;
        var ledger = MemoryLedger.init(gpa);
        defer ledger.deinit();
        ledger.setBalance("user1", "tok1", 1000);

        const port = Ledger.from(MemoryLedger, &ledger);
        try std_ct.testing.expectEqual(@as(i64, 1000), ledger.available("user1", "tok1"));

        const outcome = port.prehold("user1", "tok1", 400);
        const hold = try expectHold(outcome);
        defer hold.deinit(gpa);
        try std_ct.testing.expectEqual(@as(i64, 400), hold.amount);
        try std_ct.testing.expectEqualStrings("user1", hold.user_key);
        try std_ct.testing.expectEqualStrings("tok1", hold.token_key);
        try std_ct.testing.expectEqual(@as(i64, 600), ledger.available("user1", "tok1"));

        try std_ct.testing.expectEqual(@as(i64, 100), port.settle(&hold, 300));
        try std_ct.testing.expectEqual(@as(i64, 700), ledger.available("user1", "tok1"));

        const second = try expectHold(port.prehold("user1", "tok1", 200));
        defer second.deinit(gpa);
        port.release(&second);
        try std_ct.testing.expectEqual(@as(i64, 700), ledger.available("user1", "tok1"));

        var quotas = gateway_core_ct.gate.QuotaSnapshot.init(gpa);
        defer quotas.deinit();
        try quotas.upsert(try gpa.dupe(u8, "tok1"), 5000);
        port.reseed(&quotas);
        try std_ct.testing.expectEqual(@as(i64, 5000), ledger.available("user1", "tok1"));

        // 余额不足经端口原样返回。
        switch (port.prehold("user1", "tok1", 6000)) {
            .hold => |overdraft| {
                overdraft.deinit(gpa);
                return error.ExpectedInsufficient;
            },
            .insufficient => |insufficient| {
                try std_ct.testing.expectEqual(@as(i64, 6000), insufficient.need);
                try std_ct.testing.expectEqual(@as(i64, 5000), insufficient.have);
            },
        }
    }

    // 组合端口层：这里经 `BalanceLedger`（`Ledger` + `available`）走一遍完整生命周期，
    // 证明 vtable 适配器真的把四个操作与只读查询接到 `MemoryLedger` 上。
    test "账本组合端口覆盖完整生命周期" {
        const gpa = std_ct.testing.allocator;
        var ledger = MemoryLedger.init(gpa);
        defer ledger.deinit();
        ledger.setBalance("user1", "tok1", 1000);

        const port = metering_ct.ledger.BalanceLedger.from(MemoryLedger, &ledger);
        try std_ct.testing.expectEqual(@as(i64, 1000), port.available("user1", "tok1"));

        const outcome = port.ledger.prehold("user1", "tok1", 400);
        const hold = try expectHold(outcome);
        defer hold.deinit(gpa);
        try std_ct.testing.expectEqual(@as(i64, 400), hold.amount);
        try std_ct.testing.expectEqualStrings("user1", hold.user_key);
        try std_ct.testing.expectEqualStrings("tok1", hold.token_key);
        try std_ct.testing.expectEqual(@as(i64, 600), port.available("user1", "tok1"));

        try std_ct.testing.expectEqual(@as(i64, 100), port.ledger.settle(&hold, 300));
        try std_ct.testing.expectEqual(@as(i64, 700), port.available("user1", "tok1"));

        const second = try expectHold(port.ledger.prehold("user1", "tok1", 200));
        defer second.deinit(gpa);
        port.ledger.release(&second);
        try std_ct.testing.expectEqual(@as(i64, 700), port.available("user1", "tok1"));

        var quotas = gateway_core_ct.gate.QuotaSnapshot.init(gpa);
        defer quotas.deinit();
        try quotas.upsert(try gpa.dupe(u8, "tok1"), 5000);
        port.ledger.reseed(&quotas);
        try std_ct.testing.expectEqual(@as(i64, 5000), port.available("user1", "tok1"));

        // 余额不足经端口原样返回。
        switch (port.ledger.prehold("user1", "tok1", 6000)) {
            .hold => |overdraft| {
                overdraft.deinit(gpa);
                return error.ExpectedInsufficient;
            },
            .insufficient => |insufficient| {
                try std_ct.testing.expectEqual(@as(i64, 6000), insufficient.need);
                try std_ct.testing.expectEqual(@as(i64, 5000), insufficient.have);
            },
        }
    }

    /// 释放退款与目录重载交错：一个线程反复「预扣 → 释放」，另一个线程反复重载。
    /// 两者共享同一把账本，用来验证退款不会在重载之后把钱加回来两次。
    const ReleaseReseedContext = struct {
        ledger: *MemoryLedger,
        gpa: std_ct.mem.Allocator,
        quotas: *const gateway_core_ct.gate.QuotaSnapshot,
        rounds: usize,

        fn preholdRelease(self: *ReleaseReseedContext) void {
            for (0..self.rounds) |_| {
                switch (self.ledger.prehold("user1", "tok1", 400)) {
                    .hold => |hold| {
                        defer hold.deinit(self.gpa);
                        self.ledger.release(&hold);
                    },
                    .insufficient => {},
                }
            }
        }

        fn reseedLoop(self: *ReleaseReseedContext) void {
            for (0..self.rounds) |_| self.ledger.reseed(self.quotas);
        }
    };

    // 退款与重载交错：release 必须与移除在途记录处于同一临界区。若重载先装上未折扣的
    // 新余额、退款随后再把钱加回去，最终余额会大于重载后的额度。
    test "账本释放与重载交错后余额等于重载额度" {
        const gpa = std_ct.testing.allocator;
        var ledger = MemoryLedger.init(gpa);
        defer ledger.deinit();

        var quotas = gateway_core_ct.gate.QuotaSnapshot.init(gpa);
        defer quotas.deinit();
        try quotas.upsert(try gpa.dupe(u8, "tok1"), 5_000);

        ledger.setBalance("user1", "tok1", 5_000);

        var context = ReleaseReseedContext{
            .ledger = &ledger,
            .gpa = gpa,
            .quotas = &quotas,
            .rounds = 200,
        };
        const releaser = try std_ct.Thread.spawn(.{}, ReleaseReseedContext.preholdRelease, .{&context});
        const reseeder = try std_ct.Thread.spawn(.{}, ReleaseReseedContext.reseedLoop, .{&context});
        // 必须等两个线程都退出再断言：defer 的 join 到测试块结束才执行，断言会读到中间值。
        releaser.join();
        reseeder.join();

        // 全部预扣都已释放：余额正好是重载额度，而不是额度加任何一笔退款。
        try std_ct.testing.expectEqual(@as(i64, 5_000), ledger.available("user1", "tok1"));
    }

    test "账本操作跨线程保持原子性" {
        const gpa = std_ct.testing.allocator;
        var ledger = MemoryLedger.init(gpa);
        defer ledger.deinit();
        ledger.setBalance("user1", "tok1", 1_000_000);

        const thread_count = 4;
        const iterations = 250;
        var contexts: [thread_count]StressContext = undefined;
        for (&contexts) |*context| {
            context.* = .{ .ledger = &ledger, .gpa = gpa, .iterations = iterations };
        }

        var threads: [thread_count]std_ct.Thread = undefined;
        for (&threads, 0..) |*thread, index| {
            thread.* = try std_ct.Thread.spawn(.{}, StressContext.run, .{&contexts[index]});
        }
        for (threads) |thread| thread.join();

        for (contexts) |context| {
            try std_ct.testing.expect(!context.failed.load(.monotonic));
        }
        const expected = 1_000_000 - 100 * thread_count * iterations;
        try std_ct.testing.expectEqual(@as(i64, expected), ledger.available("user1", "tok1"));
    }
};
