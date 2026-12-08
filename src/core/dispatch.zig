//! 派发词汇，管理面与派发引擎共享。
//!
//! 引擎（`gateway-dispatch`）拥有候选选择与实时表。这里住的是管理面读取或喂入
//! 的数据：
//!
//! - [`Snapshot`] —— 引擎选择的渠道/路由单元目录，由 `api-gateway-state` 构建，
//!   `/api/gateway/health` 面板与 `/v1/models` 端点读取，每次 reload 替换；
//! - [`RetryPolicy`] —— 从 options 表读出的重试预算，热替换进转发循环；
//! - [`STATUS_ENABLED`] —— 两边都测试的路由单元启用位；
//! - [`DispatcherHandle`] —— 管理面用来读取/替换运行中快照的端口，无需点名引擎类型。

const std = @import("std");
const Allocator = std.mem.Allocator;
const gate = @import("gate.zig");
const records = @import("records.zig");

/// 路由单元启用状态（对齐 `ChannelRecord.status`：1 启用 / 2 手动禁用 /
/// 3 自动熔断）。
/// dispatch 只选择 status == 1 的单元；自动熔断由内存健康表本地决定，不干预中心
/// 聚合的熔断（status=3）。
pub const status_enabled: u8 = 1;

/// 派发器选择所依据的渠道/路由单元目录快照。
///
/// `units` 是展开后的路由单元列表（每个渠道 key 一条）；`channels` 以
/// `ChannelRecord.meta.key` 为键，携带转发细节（base URL、keys、协议族、settings）。
///
/// 释放责任：快照负责释放 `units` 与 `channels` 中的每个记录，`deinit` 全部释放。
pub const Snapshot = struct {
    allocator: Allocator,
    units: std.ArrayListUnmanaged(records.RouteUnitRecord) = .empty,
    channels: std.StringHashMap(records.ChannelRecord),

    pub fn init(allocator: Allocator) Snapshot {
        return .{
            .allocator = allocator,
            .channels = std.StringHashMap(records.ChannelRecord).init(allocator),
        };
    }

    pub fn deinit(self: *Snapshot) void {
        for (self.units.items) |*unit| unit.deinit(self.allocator);
        self.units.deinit(self.allocator);
        var iterator = self.channels.iterator();
        while (iterator.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit(self.allocator);
        }
        self.channels.deinit();
    }

    /// 追加一个路由单元（记录由快照负责释放）。
    pub fn addUnit(self: *Snapshot, unit: records.RouteUnitRecord) Allocator.Error!void {
        try self.units.append(self.allocator, unit);
    }

    /// 插入或替换一个渠道（记录由快照负责释放；键复制自 `meta.key`）。
    pub fn setChannel(self: *Snapshot, record: records.ChannelRecord) Allocator.Error!void {
        const key = try self.allocator.dupe(u8, record.meta.key);
        errdefer self.allocator.free(key);
        const gop = try self.channels.getOrPut(key);

        // 替换时释放多余的键副本和旧记录；新键只在插入时交给哈希表。
        if (gop.found_existing) {
            self.allocator.free(key);
            gop.value_ptr.deinit(self.allocator);
        } else {
            gop.key_ptr.* = key;
        }

        gop.value_ptr.* = record;
    }

    pub fn channel(self: *const Snapshot, key: []const u8) ?*const records.ChannelRecord {
        return self.channels.getPtr(key);
    }

    pub fn unitCount(self: *const Snapshot) usize {
        return self.units.items.len;
    }

    pub fn channelCount(self: *const Snapshot) usize {
        return self.channels.count();
    }

    /// 某组/某公共模型下、启用状态的路由单元（只读视图）。
    ///
    /// 过滤条件与派发选择层一致：`group` 相等、`public_model` 相等、
    /// `status == STATUS_ENABLED`，并且所属渠道存在且 `status == STATUS_ENABLED`。
    /// 结果引用快照内部存储，生命周期与快照相同。
    pub fn enabledUnitsFor(
        self: *const Snapshot,
        group: []const u8,
        public_model: []const u8,
        out: *std.ArrayListUnmanaged(*const records.RouteUnitRecord),
    ) Allocator.Error!void {
        for (self.units.items) |*unit| {
            if (unit.status != status_enabled) continue;
            if (!std.mem.eql(u8, unit.group, group)) continue;
            if (!std.mem.eql(u8, unit.public_model, public_model)) continue;

            const owner = self.channels.getPtr(unit.channel_key) orelse continue;
            if (owner.status != status_enabled) continue;

            try out.append(self.allocator, unit);
        }
    }

    /// 全部路由单元（只读视图），供 `/v1/models` 之类的路由列举使用。
    pub fn allUnits(self: *const Snapshot) []const records.RouteUnitRecord {
        return self.units.items;
    }
};

/// 派发器选择层运行哪种调度策略。
///
/// 配置数据（线上形状 `{"kind":"p2c"}` / `{"kind":"weighted_random"}`），
/// 由装配层解析成 `Selector` 实现。两种策略共享硬门（启用位、请求内排除、冷却）
/// 与 sticky 先验加成契约；区别只在合格池中的选择方式：
///
/// - [`SelectorKind.P2c`] —— 按有效先验做 power-of-two-choices
///   （weight × slow-start 斜坡 × sticky 加成），比较后验似然
///   （延迟 × 健康 × 并发 × token × 吞吐）；默认。
/// - [`SelectorKind.weighted_random`] —— 只按静态权重做加权随机（new-api 同层语义）：
///   不做后验调整，衰减与恢复完全交给冷却/健康层。
pub const SelectorKind = enum {
    /// Power-of-two-choices（历史默认）。
    p2c,
    /// 在合格池中按静态权重加权随机。
    weighted_random,

    /// 线上字符串（snake_case）。
    pub fn wireName(self: SelectorKind) []const u8 {
        return switch (self) {
            .p2c => "p2c",
            .weighted_random => "weighted_random",
        };
    }

    pub fn fromWire(text: []const u8) ?SelectorKind {
        if (std.mem.eql(u8, text, "p2c")) return .p2c;
        if (std.mem.eql(u8, text, "weighted_random")) return .weighted_random;

        return null;
    }
};

/// 重试策略参数。
///
/// 只控制尝试预算；“哪些状态码可重试” 由转发层（`NormalizedError.retryable`）
/// 决定，所以这里不重复。每次尝试的超时语义由 egress 的 `Timeouts` 覆盖
/// （options 键 `gateway.timeout.*`），因此策略里没有 per-attempt 超时字段。
pub const RetryPolicy = struct {
    /// 最大尝试次数（含首次；new-api retry-count 语义；wildtoken 默认 1）。
    max_attempts: u32 = 5,
    /// 请求级 failover 时间预算（ms）—— S2：只累计**失败尝试耗时** +
    /// **冷却恢复等待**；成功连接耗时**不计**（且不钳制 egress 超时；P1：成功不花
    /// 预算）。不是墙钟：繁忙服务器在调度请求时留下的空档不计（公平性 —— 健康
    /// 请求不会被误判成 503）。`0` = 关闭（遗留行为）。无成功而耗尽 → 预算耗尽
    /// 错误（上层：无冷却 503 / 有冷却 504 + Retry-After）。
    total_budget_ms: u64 = 45_000,

    pub const initial: RetryPolicy = .{ .max_attempts = 5, .total_budget_ms = 45_000 };
};

/// 为 `T` 生成 `DispatcherHandle` 的函数表适配器：`T` 须提供 acquireSnapshot / setSnapshot。
/// 管理面端口保留可替换契约，因此按类型参数生成结构体。
fn DispatcherHandleImpl(comptime T: type) type {
    return struct {
        fn acquireSnapshot(context: *anyopaque) ?DispatcherHandle.SnapshotLease {
            const self: *T = @ptrCast(@alignCast(context));
            return self.acquireSnapshot();
        }
        fn setSnapshot(context: *anyopaque, value: *Snapshot) Allocator.Error!void {
            const self: *T = @ptrCast(@alignCast(context));
            return self.setSnapshot(value);
        }
    };
}

/// 管理面对运行中派发器的端口。
///
/// 只有管理面会做的操作：读取当前目录快照（健康面板 join、`/v1/models` 路由
/// 列举），reload 时安装刚加载的快照。选择本身留在引擎自己的 `Dispatch` 接口后。
///
/// 线程安全：实现必须可跨线程并发调用。
pub const DispatcherHandle = struct {
    pub const SnapshotLease = gate.SharedSnapshot(Snapshot).Lease;

    context: *anyopaque,
    vtable: *const Vtable,

    pub const Vtable = struct {
        /// 当前快照的读租约 —— 零拷贝共享，读者在使用期间必须持有租约；
        /// null = 目录尚未加载。
        acquire_snapshot: *const fn (context: *anyopaque) ?SnapshotLease,
        /// 安装刚加载的快照。引擎在发布前重新注册一切由它派生的东西
        /// （每渠道并发上限、token 预算），因此 reload 看到的注册与启动时一致。
        set_snapshot: *const fn (context: *anyopaque, snapshot: *Snapshot) Allocator.Error!void,
    };

    pub fn acquireSnapshot(self: DispatcherHandle) ?SnapshotLease {
        return self.vtable.acquire_snapshot(self.context);
    }

    pub fn setSnapshot(self: DispatcherHandle, value: *Snapshot) Allocator.Error!void {
        return self.vtable.set_snapshot(self.context, value);
    }

    /// 由具体实现类型构造端口（`T` 的方法签名须与 [`VTable`] 一致）。
    pub fn from(comptime T: type, instance: *T) DispatcherHandle {
        const Impl = DispatcherHandleImpl(T);
        return .{
            .context = instance,
            .vtable = &.{ .acquire_snapshot = Impl.acquireSnapshot, .set_snapshot = Impl.setSnapshot },
        };
    }
};

test "快照保存渠道并过滤启用路由单元" {
    const allocator = std.testing.allocator;
    var snapshot = Snapshot.init(allocator);
    defer snapshot.deinit();

    const channel = records.ChannelRecord{
        .meta = .{
            .key = try allocator.dupe(u8, "ch-1"),
            .schema_version = 1,
            .logical_version = 1,
            .origin = try allocator.dupe(u8, "center"),
            .updated_at = records.DateTime.epoch,
        },
        .name = try allocator.dupe(u8, "main"),
        .provider_type = try allocator.dupe(u8, "openai"),
        .base_url = try allocator.dupe(u8, "https://api.example.com"),
        .keys = &.{},
        .max_concurrency = 4,
        .status = status_enabled,
        .groups = &.{},
    };
    try snapshot.setChannel(channel);

    const unit = records.RouteUnitRecord{
        .meta = .{
            .key = try allocator.dupe(u8, "ru-1"),
            .schema_version = 1,
            .logical_version = 1,
            .origin = try allocator.dupe(u8, "center"),
            .updated_at = records.DateTime.epoch,
        },
        .group = try allocator.dupe(u8, "default"),
        .public_model = try allocator.dupe(u8, "gpt-4o"),
        .channel_key = try allocator.dupe(u8, "ch-1"),
        .key_index = 0,
        .upstream_model = try allocator.dupe(u8, "gpt-4o"),
        .weight = 1,
        .status = status_enabled,
    };
    try snapshot.addUnit(unit);

    try std.testing.expectEqual(@as(usize, 1), snapshot.channelCount());
    try std.testing.expectEqual(@as(usize, 1), snapshot.unitCount());
    try std.testing.expect(snapshot.channel("ch-1") != null);

    var found: std.ArrayListUnmanaged(*const records.RouteUnitRecord) = .empty;
    defer found.deinit(allocator);
    try snapshot.enabledUnitsFor("default", "gpt-4o", &found);
    try std.testing.expectEqual(@as(usize, 1), found.items.len);
    try std.testing.expectEqualStrings("gpt-4o", found.items[0].upstream_model);
}
