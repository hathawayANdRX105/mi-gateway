//! `pool` —— 代理节点池（单一快照源，按 `channel_key` 建索引）
//!
//! 单一状态 `channel_key → 节点列表`：`install` 一次性构建索引并整体替换；读取
//! 走原子指针，无锁。
//!
//! 一致性是**最终一致**的：`install` 原子地替换指针，但已经持有旧索引的读者在
//! 下一次 `load()` 之前仍看到旧快照。节点选择容忍这点滞后（选中刚被移除的节点
//! 至多让这一个请求走旧出口），换来无锁读路径。强一致需要读写锁和每请求争用，
//! 不值得。
//!
//! Rust 侧用 `ArcSwap<HashMap<String, Vec<Arc<ProxyNode>>>>`；Zig 0.17 没有
//! 等价物，因此这里用「原子指针 + 引用计数」实现同样的语义：索引与节点都是
//! 引用计数对象，`install` 交换指针并释放旧索引的引用，读者先 `retain` 再读取。
//!
//! 快照类型本身是词汇，住在 `gateway_core::proxy::pool`，此处重导出。

const std = @import("std");
const Allocator = std.mem.Allocator;

const gateway_core = @import("gateway_core");
pub const ProxyNode = gateway_core.proxy.node.ProxyNode;
pub const ProxySnapshot = gateway_core.proxy.pool.ProxySnapshot;

/// 一个共享节点（Rust `Arc<ProxyNode>` 的对应物）。
///
/// 同一节点绑定多个 channel 时，各 bucket 持有同一 `*NodeRef` 的引用；节点在
/// 最后一个引用释放时连同其字符串一起销毁。
pub const NodeRef = struct {
    node: ProxyNode,
    refs: std.atomic.Value(u32),
    allocator: Allocator,

    pub fn retain(self: *NodeRef) *NodeRef {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }

    pub fn release(self: *NodeRef) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            var node = self.node;
            node.deinit(self.allocator);
            self.allocator.destroy(self);
        }
    }
};

fn createNodeRef(allocator: Allocator, node: ProxyNode) Allocator.Error!*NodeRef {
    const self = try allocator.create(NodeRef);

    self.* = .{ .node = node, .refs = .init(1), .allocator = allocator };
    return self;
}

const Bucket = struct {
    key: []u8,
    nodes: []*NodeRef,
};

/// 不可变索引：一个 `channel_key` 桶的有序集合。引用计数，读者与安装者共享。
const Index = struct {
    allocator: Allocator,
    refs: std.atomic.Value(u32),
    buckets: []Bucket,

    fn retain(self: *Index) *Index {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }

    fn release(self: *Index) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            for (self.buckets) |bucket| {
                for (bucket.nodes) |node| node.release();
                self.allocator.free(bucket.nodes);
                self.allocator.free(bucket.key);
            }
            self.allocator.free(self.buckets);
            self.allocator.destroy(self);
        }
    }

    fn find(self: *const Index, channel_key: []const u8) ?[]*NodeRef {
        for (self.buckets) |bucket| {
            if (std.mem.eql(u8, bucket.key, channel_key)) return bucket.nodes;
        }
        return null;
    }
};

/// 代理节点池。
pub const ProxyPool = struct {
    allocator: Allocator,
    io: std.Io,
    /// 保护 `index` 的 load+retain 与 swap：Zig 没有 ArcSwap 的 hazard pointer，
    /// 引用计数只有在「取引用」与「替换指针」互斥时才安全。读路径仍只在取
    /// 快照的瞬间持锁，之后无锁。
    mutex: std.Io.Mutex = .init,
    index: std.atomic.Value(*Index),

    pub fn init(allocator: Allocator, io: std.Io) Allocator.Error!ProxyPool {
        const index = try allocator.create(Index);

        index.* = .{
            .allocator = allocator,
            .refs = .init(1),
            .buckets = try allocator.alloc(Bucket, 0),
        };
        return .{ .allocator = allocator, .io = io, .index = .init(index) };
    }

    /// 取一份带引用的索引快照；调用方负责 `release`。
    fn loadIndex(self: *ProxyPool) *Index {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.index.load(.acquire).retain();
    }

    /// 释放池自己持有的那一份索引引用。调用后池不可再用。
    pub fn deinit(self: *ProxyPool) void {
        self.mutex.lockUncancelable(self.io);
        const index = self.index.load(.acquire);
        self.mutex.unlock(self.io);
        index.release();
        self.* = undefined;
    }

    /// 整体替换快照：重建 channel 索引。
    ///
    /// 接管 `snapshot` 的所有权（Rust 侧按值传入 `Vec<ProxyNode>`）。分配失败时
    /// 保留旧索引并释放快照——安装是管理面操作，不能让一次 OOM 使进程崩溃。
    pub fn install(self: *ProxyPool, snapshot: ProxySnapshot) void {
        // `buildIndex` 接管快照所有权；失败时它已释放全部节点，不能再释放一次。
        const new_index = buildIndex(self.allocator, snapshot) catch |err| {
            std.log.scoped(.gateway_proxy).err("proxy pool install failed: {s}", .{@errorName(err)});
            return;
        };

        self.mutex.lockUncancelable(self.io);
        const old = self.index.swap(new_index, .acq_rel);
        self.mutex.unlock(self.io);

        old.release();
    }

    /// 为 channel 选一个代理节点（按优先级分层，层内随机）。
    ///
    /// 注入 `random` 让随机选择在测试中完全确定，沿用
    /// `gateway_dispatch.selector.Selector.pick` 的约定（不依赖全局随机源）。
    ///
    /// channel 没有代理节点时返回 `null`（调用方按直连处理）。
    pub fn pick(self: *ProxyPool, channel_key: []const u8, random: std.Random) ?*NodeRef {
        const index = self.loadIndex();
        defer index.release();
        const nodes = index.find(channel_key) orelse return null;
        if (nodes.len == 0) return null;

        // 列表按优先级降序：最高层是前缀，其长度就是层大小。
        const max_priority = nodes[0].node.priority;
        var tier_len: usize = 0;
        while (tier_len < nodes.len and nodes[tier_len].node.priority == max_priority) tier_len += 1;

        const index_in_tier = random.uintLessThan(usize, tier_len);
        return nodes[index_in_tier].retain();
    }

    /// channel 下的全部节点（已按优先级降序）。没有节点时返回空切片。
    ///
    /// 返回的切片与其中每个引用都归调用方：逐个 `release` 后 `free`。
    pub fn candidates(self: *ProxyPool, allocator: Allocator, channel_key: []const u8) Allocator.Error![]*NodeRef {
        const index = self.loadIndex();
        defer index.release();
        const nodes = index.find(channel_key) orelse return allocator.alloc(*NodeRef, 0);
        const out = try allocator.alloc(*NodeRef, nodes.len);
        for (nodes, 0..) |node, i| out[i] = node.retain();
        return out;
    }

    /// 当前快照的全部节点，按 id 去重并升序排列。
    ///
    /// 索引是 `channel_key → 节点列表`，绑定多个 channel 的节点会作为同一个
    /// `*NodeRef` 出现在多个桶里。探测与状态导出需要节点**集合**，因此按 id 去重
    /// （`AutoHashMap(i64, void)`），与 Rust 的 `HashSet<i64>` 语义一致。
    pub fn allNodes(self: *ProxyPool, allocator: Allocator) Allocator.Error![]*NodeRef {
        const index = self.loadIndex();
        defer index.release();
        var seen: std.AutoHashMapUnmanaged(i64, void) = .empty;
        defer seen.deinit(allocator);
        var out: std.ArrayListUnmanaged(*NodeRef) = .empty;
        errdefer {
            for (out.items) |node| node.release();
            out.deinit(allocator);
        }
        for (index.buckets) |bucket| {
            for (bucket.nodes) |node| {
                const gop = try seen.getOrPut(allocator, node.node.id);
                if (!gop.found_existing) {
                    const retained = node.retain();
                    errdefer retained.release();
                    try out.append(allocator, retained);
                }
            }
        }

        std.mem.sort(*NodeRef, out.items, {}, struct {
            fn lessThan(_: void, a: *NodeRef, b: *NodeRef) bool {
                return a.node.id < b.node.id;
            }
        }.lessThan);

        return out.toOwnedSlice(allocator);
    }
};

fn nodeLessThan(_: void, a: *NodeRef, b: *NodeRef) bool {
    if (a.node.priority != b.node.priority) return a.node.priority > b.node.priority;
    return a.node.id < b.node.id;
}

/// 构建索引并接管 `snapshot` 的节点所有权。
fn buildIndex(allocator: Allocator, snapshot: ProxySnapshot) Allocator.Error!*Index {
    var owned = snapshot;

    // 已迁移的节点数：失败时只需释放尚未迁移的那些（迁移过的由 NodeRef 负责）。
    var moved: usize = 0;
    errdefer {
        for (owned.nodes.items[moved..]) |*node| node.deinit(allocator);
        owned.nodes.deinit(allocator);
    }

    // 第一遍：统计每个 channel 的节点数。
    var counts: std.StringHashMapUnmanaged(usize) = .empty;
    defer counts.deinit(allocator);
    for (owned.nodes.items) |node| {
        for (node.channel_keys) |key| {
            const gop = try counts.getOrPut(allocator, key);
            if (!gop.found_existing) gop.value_ptr.* = 0;
            gop.value_ptr.* += 1;
        }
    }

    // 第二遍：分配桶与精确大小的节点数组（key 复制一份，索引不再借用快照内存）。
    const buckets = try allocator.alloc(Bucket, counts.count());
    var buckets_filled: usize = 0;
    errdefer {
        for (buckets[0..buckets_filled]) |bucket| {
            allocator.free(bucket.nodes);
            allocator.free(bucket.key);
        }
        allocator.free(buckets);
    }

    var bucket_of: std.StringHashMapUnmanaged(usize) = .empty;
    defer bucket_of.deinit(allocator);

    var counts_it = counts.iterator();
    while (counts_it.next()) |entry| {
        const key = try allocator.dupe(u8, entry.key_ptr.*);
        errdefer allocator.free(key);
        const nodes = try allocator.alloc(*NodeRef, entry.value_ptr.*);
        errdefer allocator.free(nodes);
        try bucket_of.put(allocator, key, buckets_filled);

        buckets[buckets_filled] = .{ .key = key, .nodes = nodes };
        buckets_filled += 1;
    }

    const index = try allocator.create(Index);
    index.* = .{
        .allocator = allocator,
        .refs = .init(1),
        .buckets = buckets,
    };
    errdefer allocator.destroy(index);

    // 第三遍：把节点搬进 NodeRef，并给每个桶挂一个引用。
    var fill = try allocator.alloc(usize, buckets.len);
    defer allocator.free(fill);
    @memset(fill, 0);
    errdefer for (buckets, 0..) |bucket, bucket_index| {
        for (bucket.nodes[0..fill[bucket_index]]) |node| node.release();
    };

    var created: std.ArrayListUnmanaged(*NodeRef) = .empty;
    defer {
        for (created.items) |node| node.release();
        created.deinit(allocator);
    }
    try created.ensureTotalCapacity(allocator, owned.nodes.items.len);

    for (owned.nodes.items) |*node| {
        const node_ref = try createNodeRef(allocator, node.*);
        moved += 1;
        created.appendAssumeCapacity(node_ref);
        for (node_ref.node.channel_keys) |key| {
            const bucket_index = bucket_of.get(key) orelse unreachable;
            const bucket = &buckets[bucket_index];
            bucket.nodes[fill[bucket_index]] = node_ref.retain();
            fill[bucket_index] += 1;
        }
    }

    // 桶内按优先级降序、id 升序。
    for (buckets) |bucket| std.mem.sort(*NodeRef, bucket.nodes, {}, nodeLessThan);

    // 快照的节点值已全部迁移；只释放列表的存储。
    owned.nodes.deinit(allocator);

    return index;
}
