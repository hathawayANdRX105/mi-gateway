//! 所有网关缓存共用的有界存储原语。
//!
//! 一个有界并发存储，其驱逐策略（条目数、加权
//! 大小）和新鲜度策略（TTL、空闲超时）在构造时选择。
//! 计数和大小计算集中在这里，消费方不必在每个
//! 使用点重复实现。
//!
//! 两层过期机制有意共存：
//!
//! - **容量驱逐**是存储的职责（LRU）：缓存填满时驱逐仍有效的条目，
//!   而*已过期*条目与任何其他条目一样计入容量上限。因此即使持续承受
//!   写入压力，新值仍始终处于上限之内。
//! - **TTL**是值的新鲜度契约，不是驱逐策略：过期条目会在读取时
//!   （每次命中前检查）和维护巡检时被回收，因此绝不会返回陈旧值。
//!
//! Rust 原实现封装 `moka::sync::Cache`。Zig 0.17 没有等价的
//! 并发映射（也没有 `std.Thread.Mutex`），因此该存储由侵入式
//! LRU 链表和受 `std.Io.Mutex` 保护的哈希表组成。这是
//! 语言/运行时要求的替换：可观察契约（容量上限、
//! LRU 驱逐顺序、TTL/空闲新鲜度、命中/未命中计数器）保持不变。

const std = @import("std");

/// 一个 `TtlCache` 的累计命中/未命中计数器。
///
/// 数据面决策（粘性路由、租约、重放）会读取这些计数器；
/// 计数器按缓存分别统计，因此消费方无需在调用点埋点
/// 就能回答“X 命中了多少次”。
pub const CacheStats = struct {
    /// 找到有效条目的查询次数。
    hits: u64 = 0,
    /// 未找到条目，或只找到过期条目的查询次数。
    misses: u64 = 0,
};

/// 值如何从存储中复制出来并释放。
const ValueKind = enum {
    /// 可直接复制的值（`u32`、不含自有内存的结构体）。
    copy,
    /// 引用计数指针：获取时增加引用计数，`release` 减少引用计数。
    refcounted,
    /// 自有字节切片：获取时复制内容，`release` 释放内存。
    owned_slice,
};

/// 键如何存储并释放。
const KeyKind = enum {
    /// 自有字节切片（复制进存储）。
    slice_u8,
    /// 可直接复制的值（固定大小的结构体/数组）。
    value,
};

fn valueKindOf(comptime V: type) ValueKind {
    switch (@typeInfo(V)) {
        .pointer => |p| {
            if (p.size == .slice and p.child == u8) return .owned_slice;
            if (p.size == .one) {
                switch (@typeInfo(p.child)) {
                    .@"struct" => {
                        if (@hasDecl(p.child, "retain") and @hasDecl(p.child, "release")) return .refcounted;
                    },
                    else => {},
                }
            }
            return .copy;
        },
        else => return .copy,
    }
}

fn keyKindOf(comptime K: type) KeyKind {
    switch (@typeInfo(K)) {
        .pointer => |p| {
            if (p.size == .slice and p.child == u8) return .slice_u8;
            return .value;
        },
        else => return .value,
    }
}

/// 一个有界并发存储，可选 TTL / 空闲超时 / 加权大小限制。
///
/// `get` 返回值的自有副本；过期条目在读取时失效，
/// 因此即使值仍在映射中，查询也可能未命中 —— TTL
/// 是最终判断依据，容量驱逐只保证容量上限。
///
/// 所有权：`insert` 复制键，调用方保留原键；`value` 始终被消费，失败时由存储
/// 负责释放。`get` 返回一个独立拥有的副本，调用方必须按值自身的生命周期
/// 释放它（减少引用计数，或调用 `gpa.free`）。
pub fn TtlCache(comptime K: type, comptime V: type) type {
    return struct {
        const Self = @This();

        const kind = keyKindOf(K);
        const vkind = valueKindOf(V);
        const AcquiredValue = if (vkind == .owned_slice) error{OutOfMemory}!V else V;
        /// `get` 的结果：自有值（仅在值需要复制时可能发生 OOM）。
        pub const LookupValue = if (vkind == .owned_slice) error{OutOfMemory}!?V else ?V;

        const Node = struct {
            key: K,
            value: V,
            prev: ?*Node = null,
            next: ?*Node = null,
            inserted_at: i96,
            last_access: i96,
            weight: u32,
        };

        const KeyContext = struct {
            pub fn hash(_: KeyContext, key: K) u64 {
                return hashKey(key);
            }
            pub fn eql(_: KeyContext, a: K, b: K) bool {
                return eqlKey(a, b);
            }
        };

        const NodeMap = std.HashMapUnmanaged(K, *Node, KeyContext, 80);

        gpa: std.mem.Allocator,
        io: std.Io,
        /// 条目数上限；安装了 weigher 时为总权重上限。
        max_capacity: u64,
        ttl_ns: ?u64 = null,
        idle_ns: ?u64 = null,
        weigher: ?*const fn (*const K, *const V) u32 = null,
        map: NodeMap = .empty,
        /// 最近使用的条目。
        head: ?*Node = null,
        /// 最近最少使用的条目（驱逐对象）。
        tail: ?*Node = null,
        total_weight: u64 = 0,
        hits: std.atomic.Value(u64) = .init(0),
        misses: std.atomic.Value(u64) = .init(0),
        mutex: std.Io.Mutex = .init,

        // ---------- 键生命周期 ----------

        fn hashKey(key: K) u64 {
            switch (kind) {
                .slice_u8 => return std.hash.Wyhash.hash(0, key),
                .value => {
                    var hasher = std.hash.Wyhash.init(0);
                    std.hash.autoHash(&hasher, key);
                    return hasher.final();
                },
            }
        }

        fn eqlKey(a: K, b: K) bool {
            switch (kind) {
                .slice_u8 => return std.mem.eql(u8, a, b),
                .value => return std.meta.eql(a, b),
            }
        }

        fn dupeKey(gpa: std.mem.Allocator, key: K) std.mem.Allocator.Error!K {
            switch (kind) {
                .slice_u8 => return try gpa.dupe(u8, key),
                .value => return key,
            }
        }

        fn freeKey(gpa: std.mem.Allocator, key: K) void {
            switch (kind) {
                .slice_u8 => gpa.free(key),
                .value => {},
            }
        }

        // ---------- 值生命周期 ----------

        fn acquireValue(gpa: std.mem.Allocator, value: V) AcquiredValue {
            switch (vkind) {
                .copy => return value,
                .refcounted => return value.retain(),
                .owned_slice => return try gpa.dupe(u8, value),
            }
        }

        fn freeValue(gpa: std.mem.Allocator, value: V) void {
            switch (vkind) {
                .copy => {},
                .refcounted => value.release(),
                .owned_slice => gpa.free(value),
            }
        }

        // ---------- 构造 ----------

        /// 按条目数设置上限，无 TTL。超过 `max_capacity` 后，LRU 驱逐最近最少使用的
        /// 条目；有效值永不过期。
        pub fn bounded(gpa: std.mem.Allocator, io: std.Io, max_capacity: u64) Self {
            return .{ .gpa = gpa, .io = io, .max_capacity = max_capacity };
        }

        /// 按条目数设置上限，并为每个条目设置 TTL。
        pub fn boundedWithTtl(gpa: std.mem.Allocator, io: std.Io, max_capacity: u64, ttl_ns: u64) Self {
            return .{ .gpa = gpa, .io = io, .max_capacity = max_capacity, .ttl_ns = ttl_ns };
        }

        /// 按总权重设置上限（weigher 返回每个条目的权重，
        /// 例如正文字节数），并为每个条目设置 TTL。超过上限的条目
        /// 会立即被驱逐，因此调用方必须拒绝单个超大的值。
        pub fn boundedWeightedWithTtl(
            gpa: std.mem.Allocator,
            io: std.Io,
            max_capacity: u64,
            ttl_ns: u64,
            weigher: *const fn (*const K, *const V) u32,
        ) Self {
            return .{
                .gpa = gpa,
                .io = io,
                .max_capacity = max_capacity,
                .ttl_ns = ttl_ns,
                .weigher = weigher,
            };
        }

        /// 按条目数设置上限，并采用空闲超时：连续 `idle_ns` 未使用的条目
        /// 会被回收；仍在活跃使用的条目永不过期。
        pub fn boundedWithIdle(gpa: std.mem.Allocator, io: std.Io, max_capacity: u64, idle_ns: u64) Self {
            return .{ .gpa = gpa, .io = io, .max_capacity = max_capacity, .idle_ns = idle_ns };
        }

        /// 释放所有条目和映射。调用时不得有其他线程正在使用该缓存。
        pub fn deinit(self: *Self) void {
            self.mutex.lockUncancelable(self.io);

            var it = self.head;
            while (it) |node| {
                const next = node.next;
                freeValue(self.gpa, node.value);
                freeKey(self.gpa, node.key);
                self.gpa.destroy(node);
                it = next;
            }

            self.head = null;
            self.tail = null;
            self.total_weight = 0;
            self.map.deinit(self.gpa);
            self.mutex.unlock(self.io);
        }

        // ---------- 热路径 ----------

        /// 查询一个条目：已过期 / 不存在 → `null`。累计命中/未命中次数。
        ///
        /// 自有值设计：值会被复制，因此调用方无法跨 await 点
        /// 持有指向映射内部的借用。
        pub fn get(self: *Self, key: *const K) LookupValue {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);

            const node = self.map.get(key.*) orelse {
                _ = self.misses.fetchAdd(1, .monotonic);
                return null;
            };

            const now_ns = self.now();
            if (self.isExpired(node, now_ns)) {
                // 过期值不能复用；先从链表和映射移除，再释放节点自有资源。
                self.removeNode(node);
                _ = self.misses.fetchAdd(1, .monotonic);
                return null;
            }

            node.last_access = now_ns;
            self.moveToFront(node);
            _ = self.hits.fetchAdd(1, .monotonic);

            if (comptime vkind == .owned_slice) {
                return try acquireValue(self.gpa, node.value);
            } else {
                return acquireValue(self.gpa, node.value);
            }
        }

        /// 插入或覆盖一个条目。重新插入已有键会重置
        /// 其 TTL（从插入时开始计时），滑动过期或写入时过期
        /// 由此表达。
        ///
        /// 键会像 Rust 的 `K: Clone` 输入一样被复制；调用方保留
        /// 原键的所有权。`value` 会被消费，发生错误时也会被释放。
        pub fn insert(self: *Self, key: K, value: V) std.mem.Allocator.Error!void {
            errdefer freeValue(self.gpa, value);

            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);

            const now_ns = self.now();
            if (self.map.get(key)) |node| {
                // 覆盖时保留已存储的键（二者比较相等）；
                // 传入的键仍归调用方所有。
                freeValue(self.gpa, node.value);
                self.total_weight -= node.weight;
                node.value = value;
                node.weight = self.weigh(&node.key, &node.value);
                self.total_weight += node.weight;
                node.inserted_at = now_ns;
                node.last_access = now_ns;
                self.moveToFront(node);

                // 覆盖写可能把条目权重推过上限（例如同一键换成更大的正文）。新插入
                // 路径靠 `enforceCapacity` 收敛容量，覆盖路径必须同样收敛，否则加权
                // 缓存可以被反复覆盖无限超限。刚写入的节点已在头部，不是驱逐对象
                // （除非它是唯一节点且自身就超过上限 —— 这与新插入的语义一致）。
                self.enforceCapacity();
                return;
            }

            const stored_key = try dupeKey(self.gpa, key);
            errdefer freeKey(self.gpa, stored_key);
            const node = try self.gpa.create(Node);
            errdefer self.gpa.destroy(node);

            // 节点初始化后接管键和值；后续失败由各自的 errdefer 回收。
            node.* = .{
                .key = stored_key,
                .value = value,
                .inserted_at = now_ns,
                .last_access = now_ns,
                .weight = self.weigh(&stored_key, &value),
            };

            try self.map.put(self.gpa, stored_key, node);
            self.total_weight += node.weight;
            self.pushFront(node);
            self.enforceCapacity();
        }

        /// 删除一个条目（读取时回收过期条目，或显式失效）。
        pub fn invalidate(self: *Self, key: *const K) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.map.get(key.*)) |node| self.removeNode(node);
        }

        // ---------- 可观测性 ----------

        /// 该键当前是否映射到一个条目（有效或已过期 —— 维护巡检
        /// 可能尚未回收它）。仅用于可观测性，
        /// 绝不在热路径调用。
        pub fn containsKey(self: *Self, key: *const K) bool {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            return self.map.contains(key.*);
        }

        /// 执行维护巡检、应用待处理过期后的条目数。
        /// 仅用于可观测性路径。
        pub fn len(self: *Self) usize {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.purgeExpired(self.now());
            return @intCast(self.map.count());
        }

        pub fn isEmpty(self: *Self) bool {
            return self.len() == 0;
        }

        /// 一个快照条目：键和值都是独立拥有的副本。
        pub const Entry = struct { key: K, value: V };

        /// 遍历所有条目的快照迭代器（键和值均已复制），顺序
        /// 不确定。供驱逐冷却状态展示面使用，不用于热路径。
        pub const Iterator = struct {
            entries: []Entry,
            index: usize = 0,
            gpa: std.mem.Allocator,

            pub fn next(self: *Iterator) ?Entry {
                if (self.index >= self.entries.len) return null;
                const entry = self.entries[self.index];
                self.index += 1;
                return entry;
            }

            pub fn deinit(self: *Iterator) void {
                for (self.entries) |entry| {
                    freeValue(self.gpa, entry.value);
                    freeKey(self.gpa, entry.key);
                }
                self.gpa.free(self.entries);
            }
        };

        pub fn iter(self: *Self, gpa: std.mem.Allocator) std.mem.Allocator.Error!Iterator {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);

            var entries: std.ArrayList(Entry) = .empty;
            errdefer {
                for (entries.items) |entry| {
                    freeValue(gpa, entry.value);
                    freeKey(gpa, entry.key);
                }
                entries.deinit(gpa);
            }

            var it = self.head;
            while (it) |node| : (it = node.next) {
                const key = try dupeKey(gpa, node.key);
                errdefer freeKey(gpa, key);

                const value = if (comptime vkind == .owned_slice)
                    try acquireValue(gpa, node.value)
                else
                    acquireValue(gpa, node.value);
                errdefer freeValue(gpa, value);

                try entries.append(gpa, .{ .key = key, .value = value });
            }

            return .{ .entries = try entries.toOwnedSlice(gpa), .gpa = gpa };
        }

        /// 累计命中/未命中状态展示（仅用于可观测性）。
        pub fn stats(self: *Self) CacheStats {
            return .{
                .hits = self.hits.load(.monotonic),
                .misses = self.misses.load(.monotonic),
            };
        }

        // ---------- 内部实现 ----------

        fn now(self: *const Self) i96 {
            return std.Io.Clock.awake.now(self.io).nanoseconds;
        }

        fn weigh(self: *const Self, key: *const K, value: *const V) u32 {
            if (self.weigher) |weigher| return weigher(key, value);
            return 1;
        }

        fn isExpired(self: *const Self, node: *const Node, now_ns: i96) bool {
            if (self.ttl_ns) |ttl| {
                if (now_ns - node.inserted_at >= @as(i96, @intCast(ttl))) return true;
            }
            if (self.idle_ns) |idle| {
                if (now_ns - node.last_access >= @as(i96, @intCast(idle))) return true;
            }
            return false;
        }

        fn pushFront(self: *Self, node: *Node) void {
            node.prev = null;
            node.next = self.head;
            if (self.head) |head| head.prev = node else self.tail = node;
            self.head = node;
        }

        fn unlink(self: *Self, node: *Node) void {
            if (node.prev) |prev| prev.next = node.next else self.head = node.next;
            if (node.next) |next| next.prev = node.prev else self.tail = node.prev;
            node.prev = null;
            node.next = null;
        }

        fn moveToFront(self: *Self, node: *Node) void {
            if (self.head == node) return;
            self.unlink(node);
            self.pushFront(node);
        }

        fn removeNode(self: *Self, node: *Node) void {
            self.unlink(node);
            _ = self.map.remove(node.key);
            self.total_weight -= node.weight;

            freeValue(self.gpa, node.value);
            freeKey(self.gpa, node.key);
            self.gpa.destroy(node);
        }

        fn evictTail(self: *Self) void {
            const node = self.tail orelse return;
            self.removeNode(node);
        }

        /// 应用容量上限。条目数模式限制条目数量；
        /// 加权模式限制权重总和（并先接纳新键，
        /// 因此超过上限的条目会立即被驱逐）。
        fn enforceCapacity(self: *Self) void {
            if (self.weigher != null) {
                while (self.total_weight > self.max_capacity) {
                    if (self.tail == null) break;
                    self.evictTail();
                }
            } else {
                while (@as(u64, self.map.count()) > self.max_capacity) {
                    if (self.tail == null) break;
                    self.evictTail();
                }
            }
        }

        fn purgeExpired(self: *Self, now_ns: i96) void {
            var it = self.tail;
            while (it) |node| {
                // 先保存前驱，removeNode 会断开并释放当前节点。
                const prev = node.prev;
                if (self.isExpired(node, now_ns)) self.removeNode(node);
                it = prev;
            }
        }
    };
}

const __colocated_test_namespace = @This();

// ---- 来自 cache/tests/cache.zig 的就地测试 ----
const test_cache_tests_cache = struct {
    // `gateway-cache` 行为测试：有界容量（LRU）、TTL 过期、空闲回收、
    // 加权字节上限、键隔离，以及响应缓存的存储/查询和超大小/字节预算防护。
    // 纯内存测试，使用真实时钟并留出充足余量；CI 直接运行这些测试。

    const std_ct = @import("std");

    const cache = @import("root.zig");

    const Allocator = std_ct.mem.Allocator;

    fn entry(gpa: Allocator, status: u16, body: []const u8, channel: []const u8) !cache.CachedResponse {
        const body_copy = try gpa.dupe(u8, body);
        errdefer gpa.free(body_copy);
        const channel_key = try gpa.dupe(u8, channel);
        errdefer gpa.free(channel_key);
        const unit_key = try std_ct.fmt.allocPrint(gpa, "unit-{s}", .{channel});
        errdefer gpa.free(unit_key);
        const public_model = try gpa.dupe(u8, "gpt-4o");
        errdefer gpa.free(public_model);
        const upstream_model = try gpa.dupe(u8, "gpt-4o-2024");
        errdefer gpa.free(upstream_model);
        const group = try gpa.dupe(u8, "default");
        errdefer gpa.free(group);
        return .{
            .status = status,
            .body = body_copy,
            .usage = .{ .prompt_tokens = 10, .completion_tokens = 20, .cached_tokens = 0 },
            .channel_key = channel_key,
            .unit_key = unit_key,
            .public_model = public_model,
            .upstream_model = upstream_model,
            .group = group,
        };
    }

    fn scope(user: []const u8, group: []const u8) cache.CacheScope {
        return .{ .user_key = user, .group = group };
    }

    fn sleepMs(ms: u64) !void {
        try std_ct.Io.sleep(std_ct.testing.io, .fromMilliseconds(@intCast(ms)), .awake);
    }

    // ---------- TtlCache：加权大小 ----------

    fn weighBytes(_: *const []const u8, value: *const []u8) u32 {
        return std_ct.math.cast(u32, value.len) orelse std_ct.math.maxInt(u32);
    }

    // ---------- TtlCache：容量（LRU） ----------

    // 容量是硬上限：第 (capacity+1) 次插入会驱逐最近最少使用的条目。
    // 捕获的缺陷：一个顶着“缓存”名字的无界映射
    // （原来的粘性表 / 客户端缓存会无限增长）。
    test "达到容量上限时驱逐最久未使用条目" {
        const gpa = std_ct.testing.allocator;
        var c = cache.TtlCache([]const u8, u32).bounded(gpa, std_ct.testing.io, 3);
        defer c.deinit();

        try c.insert("a", 1);
        try c.insert("b", 2);
        try c.insert("c", 3);
        try std_ct.testing.expectEqual(@as(usize, 3), c.len());

        try c.insert("d", 4);
        try std_ct.testing.expectEqual(@as(usize, 3), c.len());

        const k_d: []const u8 = "d";
        try std_ct.testing.expectEqual(@as(?u32, 4), c.get(&k_d));
        const k_a: []const u8 = "a";
        try std_ct.testing.expectEqual(@as(?u32, null), c.get(&k_a));
        const k_b: []const u8 = "b";
        try std_ct.testing.expectEqual(@as(?u32, 2), c.get(&k_b));
        const k_c: []const u8 = "c";
        try std_ct.testing.expectEqual(@as(?u32, 3), c.get(&k_c));
    }

    // 溢出插入并执行维护巡检后，新键仍被接纳，即使读取交错进行也保持上限。
    // 捕获的缺陷：存储来者不拒（未执行上限），或表过热时
    // 饿死新键。
    test "交错读取后仍接纳新键且不超容量" {
        const gpa = std_ct.testing.allocator;
        var c = cache.TtlCache([]const u8, u32).bounded(gpa, std_ct.testing.io, 3);
        defer c.deinit();

        try c.insert("a", 1);
        try c.insert("b", 2);

        const k_a: []const u8 = "a";
        _ = c.get(&k_a);
        try c.insert("c", 3);
        try c.insert("d", 4);
        try std_ct.testing.expectEqual(@as(usize, 3), c.len());

        const k_d: []const u8 = "d";
        try std_ct.testing.expectEqual(@as(?u32, 4), c.get(&k_d));
    }

    // ---------- TtlCache：TTL ----------

    // 过期条目即使仍在映射中，读取时也会未命中。捕获的缺陷：
    // 把存储层 TTL 当成“被驱逐前始终有效”。
    test "TTL 过期条目读取时未命中" {
        const gpa = std_ct.testing.allocator;
        var c = cache.TtlCache([]const u8, u32).boundedWithTtl(gpa, std_ct.testing.io, 10, 50 * std_ct.time.ns_per_ms);
        defer c.deinit();

        try c.insert("k", 1);
        const k: []const u8 = "k";
        try std_ct.testing.expectEqual(@as(?u32, 1), c.get(&k));

        try sleepMs(120);
        try std_ct.testing.expectEqual(@as(?u32, null), c.get(&k));
    }

    // 重新插入会滑动 TTL（从最后一次写入时计时）。捕获的缺陷：
    // 覆盖时保留原来的过期时间 —— 长会话中的缓存值会在中途变陈旧。
    test "重新插入刷新 TTL" {
        const gpa = std_ct.testing.allocator;
        var c = cache.TtlCache([]const u8, u32).boundedWithTtl(gpa, std_ct.testing.io, 10, 100 * std_ct.time.ns_per_ms);
        defer c.deinit();

        try c.insert("k", 1);
        try sleepMs(60);
        try c.insert("k", 2);
        try sleepMs(60);

        const k: []const u8 = "k";
        try std_ct.testing.expectEqual(@as(?u32, 2), c.get(&k));
    }

    // weigher 限制总权重而非条目数：第二个 600 字节的值
    // 超过 1000 字节预算，从而驱逐第一个值。捕获的缺陷：按条目数
    // 限制响应缓存 —— 数千个小值中夹一个 1 MB 答复就会突破内存上限。
    test "总权重超限时驱逐条目" {
        const gpa = std_ct.testing.allocator;
        var c = cache.TtlCache([]const u8, []u8).boundedWeightedWithTtl(
            gpa,
            std_ct.testing.io,
            1000,
            60 * std_ct.time.ns_per_s,
            weighBytes,
        );
        defer c.deinit();

        const big1 = try gpa.alloc(u8, 600);
        @memset(big1, 0);
        try c.insert("big1", big1);
        const big2 = try gpa.alloc(u8, 600);
        @memset(big2, 0);
        try c.insert("big2", big2);

        _ = c.len(); // 强制执行维护：应用待处理的驱逐

        const k_big1: []const u8 = "big1";
        const got1 = try c.get(&k_big1);
        try std_ct.testing.expectEqual(@as(?[]u8, null), got1);

        const k_big2: []const u8 = "big2";
        const got2 = (try c.get(&k_big2)).?;
        defer gpa.free(got2);
        const zeros: [600]u8 = @splat(0);
        try std_ct.testing.expectEqualSlices(u8, &zeros, got2);

        try std_ct.testing.expect(c.len() <= 1);
    }

    // 覆盖写同样受加权上限约束。捕获的缺陷：覆盖分支更新 weight 后直接返回，未
    // 执行容量收敛 —— 反复用更大的值覆盖同一个键可以让加权缓存无限超限。
    test "加权覆盖后仍不超过容量上限" {
        const gpa = std_ct.testing.allocator;
        var c = cache.TtlCache([]const u8, []u8).boundedWeightedWithTtl(
            gpa,
            std_ct.testing.io,
            1000,
            60 * std_ct.time.ns_per_s,
            weighBytes,
        );
        defer c.deinit();

        const small_a = try gpa.alloc(u8, 400);
        @memset(small_a, 0);
        try c.insert("a", small_a);
        const small_b = try gpa.alloc(u8, 400);
        @memset(small_b, 0);
        try c.insert("b", small_b);
        _ = c.len();

        // 覆盖 "b" 成 900 字节：总量 400 + 900 超过 1000，必须驱逐最近最少使用的 "a"。
        const big_b = try gpa.alloc(u8, 900);
        @memset(big_b, 1);
        try c.insert("b", big_b);
        _ = c.len();

        const k_a: []const u8 = "a";
        try std_ct.testing.expectEqual(@as(?[]u8, null), try c.get(&k_a));

        const k_b: []const u8 = "b";
        const got_b = (try c.get(&k_b)).?;
        defer gpa.free(got_b);
        try std_ct.testing.expectEqual(@as(usize, 900), got_b.len);
        try std_ct.testing.expectEqual(@as(usize, 1), c.len());
    }

    // ---------- TtlCache：空闲超时（time-to-idle） ----------

    // 空闲回收会删除超过空闲窗口未使用的条目；读取会刷新
    // 计时，因此仍在活跃使用的条目永不过期。捕获的缺陷：旧的
    // 客户端缓存会永久保留每个陈旧的 (node, fingerprint) 配置。
    test "空闲回收未使用条目且读取刷新计时" {
        const gpa = std_ct.testing.allocator;
        var c = cache.TtlCache([]const u8, u32).boundedWithIdle(gpa, std_ct.testing.io, 10, 100 * std_ct.time.ns_per_ms);
        defer c.deinit();

        try c.insert("k", 1);
        const k: []const u8 = "k";
        try sleepMs(50);
        try std_ct.testing.expectEqual(@as(?u32, 1), c.get(&k));

        try sleepMs(60);
        try std_ct.testing.expectEqual(@as(?u32, 1), c.get(&k));

        try sleepMs(150);
        try std_ct.testing.expectEqual(@as(?u32, null), c.get(&k));
    }

    // ---------- TtlCache：统计 + 失效 ----------

    // 命中/未命中计数器与显式失效。捕获的缺陷：计数器静默漂移
    // （未命中被记为命中，或反之）。
    test "统计命中与未命中并支持显式失效" {
        const gpa = std_ct.testing.allocator;
        var c = cache.TtlCache([]const u8, u32).bounded(gpa, std_ct.testing.io, 10);
        defer c.deinit();

        const absent: []const u8 = "absent";
        _ = c.get(&absent);
        try c.insert("k", 1);
        const k: []const u8 = "k";
        _ = c.get(&k);
        _ = c.get(&k);

        const stats = c.stats();
        try std_ct.testing.expectEqual(@as(u64, 2), stats.hits);
        try std_ct.testing.expectEqual(@as(u64, 1), stats.misses);

        c.invalidate(&k);
        try std_ct.testing.expectEqual(@as(?u32, null), c.get(&k));
        try std_ct.testing.expect(c.isEmpty());
        try std_ct.testing.expectEqual(@as(u64, 2), c.stats().misses);
    }
};
test {
    std.testing.refAllDecls(test_cache_tests_cache);
}
