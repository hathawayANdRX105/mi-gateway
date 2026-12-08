//! `pool` —— 已安装的节点集合，以及管理面对运行中池的端口。
//!
//! [`ProxySnapshot`] 是管理写入安装的东西；[`NodeStats`] 是面板渲染的运行时报告
//! 行。两者都是纯数据，所以住在这里而不是产出它们的引擎里。
//!
//! [`ProxyPoolHandle`] 是端口：只携带管理面对活池做的三个操作。选择、租约、冷却、
//! 探测留在 `gateway-proxy` —— 请求路径刻意无法从这里到达。

const std = @import("std");
const Allocator = std.mem.Allocator;
const node_mod = @import("node.zig");

/// 完整代理节点快照（来自 `service::sync`）。
pub const ProxySnapshot = struct {
    nodes: std.ArrayListUnmanaged(node_mod.ProxyNode) = .empty,

    pub fn deinit(self: *ProxySnapshot, allocator: Allocator) void {
        for (self.nodes.items) |*node| node.deinit(allocator);
        self.nodes.deinit(allocator);
    }

    /// 追加一个节点（记录由池负责释放）。
    pub fn append(self: *ProxySnapshot, allocator: Allocator, node: node_mod.ProxyNode) Allocator.Error!void {
        try self.nodes.append(allocator, node);
    }

    pub fn count(self: *const ProxySnapshot) usize {
        return self.nodes.items.len;
    }
};

/// 节点运行状态视图：把引擎的进程内状态导出到管理面。
///
/// 引擎的 inflight / 健康 map 是私有的，没有这行数据管理台就完全没有运行时信息。
/// 数据源是 `GET /api/proxy_nodes/report`。
pub const NodeStats = struct {
    node_id: i64,
    inflight: u32,
    failure_count: u32,
    /// 剩余冷却秒数；未冷却为 0。
    cooldown_remaining_secs: u64,
    /// 最新探测延迟（来自适配器的 `ProxyHealth`）；未记录为 null。
    last_delay_ms: ?u16,
};

/// 为 `T` 生成 `ProxyPoolHandle` 的函数表适配器：`T` 须提供 install / nodeStats /
/// adapterType。管理面端口保留可替换契约，因此按类型参数生成结构体。
fn ProxyPoolHandleImpl(comptime T: type) type {
    return struct {
        fn install(context: *anyopaque, snapshot: ProxySnapshot) void {
            const self: *T = @ptrCast(@alignCast(context));
            self.install(snapshot);
        }
        fn nodeStats(context: *anyopaque, allocator: Allocator) Allocator.Error![]NodeStats {
            const self: *T = @ptrCast(@alignCast(context));
            return self.nodeStats(allocator);
        }
        fn adapterType(context: *anyopaque, node: *const node_mod.ProxyNode) ?[]const u8 {
            const self: *T = @ptrCast(@alignCast(context));
            return self.adapterType(node);
        }
    };
}

/// 管理面对运行中出站池的端口。
///
/// 只有管理面会做的操作：CRUD 写入后安装重建的快照、读取运行时报告行、询问某个
/// 节点由哪种出站实现服务（探测端点的答案）。引擎保留更丰富的面 —— `acquire`、
/// `probe_channel`、租约释放 —— 管理面绝不能碰：那是请求路径。
///
/// 线程安全：实现必须可跨线程并发调用。
pub const ProxyPoolHandle = struct {
    context: *anyopaque,
    vtable: *const Vtable,

    pub const Vtable = struct {
        /// 整体替换节点快照（旧快照由池负责释放）。运行时健康 / inflight 状态不随之重置：
        /// 节点 id 跨 reload 保留它的冷却历史。
        install: *const fn (context: *anyopaque, snapshot: ProxySnapshot) void,
        /// 运行时报告行，已安装快照中每个节点一行（按 id 去重）。返回切片归调用方
        /// 所有（由调用方传入 allocator 并负责释放）。
        node_stats: *const fn (context: *anyopaque, allocator: Allocator) Allocator.Error![]NodeStats,
        /// `node` 由哪种出站实现服务，以适配器类型名返回；节点不需要适配器
        /// （http / socks5 由出站客户端拨号；direct 直连）**或**配置根本无法装配时为 null。
        ///
        /// 合并这两种情况是有意的：探测端点已经通过 scheme 区分它们，而它是唯一
        /// 调用方。返回的名字是静态文本，调用方不释放。
        adapter_type: *const fn (context: *anyopaque, node: *const node_mod.ProxyNode) ?[]const u8,
    };

    pub fn install(self: ProxyPoolHandle, snapshot: ProxySnapshot) void {
        self.vtable.install(self.context, snapshot);
    }

    pub fn nodeStats(self: ProxyPoolHandle, allocator: Allocator) Allocator.Error![]NodeStats {
        return self.vtable.node_stats(self.context, allocator);
    }

    pub fn adapterType(self: ProxyPoolHandle, node: *const node_mod.ProxyNode) ?[]const u8 {
        return self.vtable.adapter_type(self.context, node);
    }

    pub fn from(comptime T: type, instance: *T) ProxyPoolHandle {
        const Impl = ProxyPoolHandleImpl(T);
        return .{
            .context = instance,
            .vtable = &.{
                .install = Impl.install,
                .node_stats = Impl.nodeStats,
                .adapter_type = Impl.adapterType,
            },
        };
    }
};

test "代理快照持有并释放节点" {
    const allocator = std.testing.allocator;
    var snapshot = ProxySnapshot{};
    defer snapshot.deinit(allocator);
    try snapshot.append(allocator, .{
        .id = 1,
        .scheme = .http,
        .host = try allocator.dupe(u8, "proxy.example.com"),
        .port = 8080,
        .auth = null,
        .opts = null,
        .channel_keys = &.{},
        .priority = 0,
    });
    try std.testing.expectEqual(@as(usize, 1), snapshot.count());
}
