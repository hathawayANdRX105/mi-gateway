//! 响应缓存：完全相同的非流式请求直接重放此前的上游答复。
//!
//! 一条缓存响应由面向客户端的响应体，以及重放时所需的一切组成：记录的
//! usage 计数和记录的渠道归属。缓存键由请求方的身份隔离范围 + 公开模型 +
//! 入站协议 + 原始请求体派生 —— 特意纳入请求体（两个语义不同的请求只有在
//! 本身就是同一请求时才可能序列化成相同字节），也特意纳入隔离范围，确保缓存
//! 答复绝不会跨用户、群组或模型价格类别重放。
//!
//! 存储布局：每个字符串组件都以长度前缀界定边界后送入哈希
//! （客户端可控的模型值不会产生拼接歧义）；原始请求体也先带长度前缀。
//!
//! 键空间带有显式版本（[`cache_key_version`]）。更改摘要算法或组件布局时，
//! 必须提升该版本，而不是原地替换：提升版本会产生全新的键空间，因此旧版本
//! 写入的条目会直接停止匹配并随时间过期淘汰。迁移期间，部署通过
//! [`responseKeyVersioned`] 计算两个版本，并同时从两个版本读取，避免切换当天
//! 缓存命中率突然归零。

const std = @import("std");

const ttl = @import("ttl.zig");

/// 缓存响应的隔离范围。两个值都来自请求方身份：缓存答复归用户所有，
/// 群组成员关系决定模型允许列表和价格倍率，因此群组也是键的一部分。
pub const CacheScope = struct {
    /// 所属用户的 UUID（`TokenInfo.user_key`）。
    user_key: []const u8,
    /// 生效群组（`TokenInfo.group`）。
    group: []const u8,
};

/// 用于隔离请求身份的响应缓存不透明键。
///
/// 保存两个原始 SHA-256 摘要：`scope` 覆盖身份字段（用户、
/// 群组、模型、协议），`body` 覆盖请求字节。保存原始字节而非十六进制字符串，
/// 省去了每个可缓存请求的编码步骤及其内存分配。构造只能经
/// [`responseKey`]，因此组件布局只有一处权威定义。
pub const CacheKey = struct {
    scope: [32]u8,
    body: [32]u8,
};

/// 缓存键空间的版本。
///
/// 提升此版本会使所有已存储条目失效，这也是摘要算法或组件布局变化时
/// 预期的迁移路径。版本被绑定进 `scope` 摘要，因此两个版本绝不会为同一请求
/// 产生相同的键 —— 这正是提升版本能实现干净切换、而不是静默别名化的原因。
pub const cache_key_version: u8 = 1;

/// 为一个请求派生按隔离范围区分的缓存键。
///
/// 组件（按顺序）：用户键、群组、公开模型、入站协议、原始
/// 请求体。每个组件都有长度前缀，因此客户端可控的值（模型
/// 名称、请求体字节）绝不会通过跨边界拼接发生碰撞。
///
/// 条目记录*原始*渠道以用于归属：两个键相同的请求逐字节相同，
/// 因此最先由哪个上游提供服务，就决定了重放时如何计费和归属。
pub fn responseKey(scope: CacheScope, model: []const u8, protocol: []const u8, body: []const u8) CacheKey {
    return responseKeyVersioned(scope, model, protocol, body, cache_key_version);
}

/// 在显式键空间版本下派生键。
///
/// 用于迁移：两个版本同时生效时，部署同时用两个版本读写，
/// 因此切换版本当天不会出现请求全部未命中。生产调用方使用
/// [`responseKey`]。
pub fn responseKeyVersioned(
    scope: CacheScope,
    model: []const u8,
    protocol: []const u8,
    body: []const u8,
    version: u8,
) CacheKey {
    var scope_hasher = std.crypto.hash.sha2.Sha256.init(.{});
    scope_hasher.update(&[_]u8{version});

    // 每个组件先写长度再写内容，避免跨组件拼接碰撞。
    for ([_][]const u8{ scope.user_key, scope.group, model, protocol }) |part| {
        var len_buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &len_buf, @intCast(part.len), .big);
        scope_hasher.update(&len_buf);
        scope_hasher.update(part);
    }

    var scope_digest: [32]u8 = undefined;
    scope_hasher.final(&scope_digest);

    var body_hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var body_len_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &body_len_buf, @intCast(body.len), .big);
    body_hasher.update(&body_len_buf);
    body_hasher.update(body);
    var body_digest: [32]u8 = undefined;
    body_hasher.final(&body_digest);

    return .{ .scope = scope_digest, .body = body_digest };
}

/// 随条目记录的 token 计数：条目重放时的结算依据，与原调用完全一致。
pub const CachedUsage = struct {
    prompt_tokens: u64 = 0,
    completion_tokens: u64 = 0,
    cached_tokens: u64 = 0,
    /// 原调用的缓存写入 token（仅数量，不计价）。
    cache_creation_tokens: u64 = 0,
    /// 原调用的推理/思考 token（仅数量，不计价）。
    reasoning_tokens: u64 = 0,
    /// `prompt_tokens` 是否已包含 `cached_tokens`（厂商数据形状），
    /// 从而确保重放的计价与原调用相同。
    prompt_includes_cache: bool = false,
};

/// 一条缓存响应：面向客户端的响应体（已转换为客户端的
/// 入站协议形状），外加重放时完全一致地结算所需的一切。
///
/// 与 Rust 的 `Arc<CachedResponse>` 一样采用引用计数：存储持有一个
/// 引用，`lookup` 再交出另一个，因此即使调用方正在读取时条目被驱逐，
/// 它仍保持有效，直到该调用方调用 `release`。
pub const CachedResponse = struct {
    allocator: std.mem.Allocator,
    refs: std.atomic.Value(u32) = .init(1),
    status: u16,
    body: []u8,
    usage: CachedUsage = .{},
    /// 最初生成此响应的渠道（重放时用于完全一致地结算归属）。
    channel_key: []u8,
    /// 生成此响应的路由单元。
    unit_key: []u8,
    public_model: []u8,
    upstream_model: []u8,
    /// 原请求结算时所在的群组（路由语义的权威来源：
    /// 重放按记录的群组计价，而不是重新读取
    /// 请求方当前的群组成员关系）。
    group: []u8,

    /// 获取一个新引用（调用方拥有它，必须调用 `release`）。
    pub fn retain(self: *CachedResponse) *CachedResponse {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }

    /// 释放一个引用；最后一个引用释放时，释放所有自有字段和节点。
    pub fn release(self: *CachedResponse) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            self.deinitFields(self.allocator);
            self.allocator.destroy(self);
        }
    }

    /// 释放一个从未包装进节点的响应所含的自有字段。
    pub fn deinitFields(self: *CachedResponse, gpa: std.mem.Allocator) void {
        gpa.free(self.body);
        gpa.free(self.channel_key);
        gpa.free(self.unit_key);
        gpa.free(self.public_model);
        gpa.free(self.upstream_model);
        gpa.free(self.group);
    }
};

/// 按字节设置上限的响应缓存：逐字节相同的请求 → 此前的上游
/// 答复。存储受*响应体总字节数*限制（按权重，不按条目数 ——
/// LLM 响应通常为 KB 级，但可能飙至 MB 级，内存上限才是保护进程的关键）。
/// 超过 `max_entry_bytes` 的条目在存储时会被拒绝
/// （否则会独占一个槽位的预算）。
pub const ResponseCache = struct {
    gpa: std.mem.Allocator,
    entries: ttl.TtlCache(CacheKey, *CachedResponse),
    max_entry_bytes: usize,

    /// 仅在响应缓存开关开启时挂载（见 app-assembly）；
    /// 否则为 `null`。容量受响应体总字节数限制，单条目超过
    /// `max_entry_bytes` 时会被拒绝。
    pub fn withLimits(
        gpa: std.mem.Allocator,
        io: std.Io,
        ttl_ns: u64,
        max_total_bytes: u64,
        max_entry_bytes: usize,
    ) std.mem.Allocator.Error!*ResponseCache {
        const self = try gpa.create(ResponseCache);

        self.* = .{
            .gpa = gpa,
            .entries = ttl.TtlCache(CacheKey, *CachedResponse).boundedWeightedWithTtl(
                gpa,
                io,
                max_total_bytes,
                ttl_ns,
                weighResponse,
            ),
            .max_entry_bytes = max_entry_bytes,
        };

        return self;
    }

    pub fn deinit(self: *ResponseCache) void {
        self.entries.deinit();
        self.gpa.destroy(self);
    }

    /// 查询一个条目。未命中 / 不存在或已过期 → `null`。返回的条目
    /// 是一个自有引用；使用完毕后调用 `CachedResponse.release`。
    pub fn lookup(self: *ResponseCache, key: *const CacheKey) ?*CachedResponse {
        return self.entries.get(key);
    }

    /// 条目数，强制通过存储的维护巡检获取（仅用于可观测性，
    /// 绝不在热路径调用 —— 维护巡检会获取策略锁）。
    pub fn len(self: *ResponseCache) usize {
        return self.entries.len();
    }

    pub fn isEmpty(self: *ResponseCache) bool {
        return self.len() == 0;
    }

    /// 存储一个条目。响应体超过单条目上限时会被拒绝
    /// （否则会独占一个槽位的字节预算）。
    ///
    /// 消费 `key` 和 `response`；拒绝存入时会释放 `response`，
    /// 存储接管后的插入失败也会由存储释放它。
    pub fn store(self: *ResponseCache, key: CacheKey, response: CachedResponse) std.mem.Allocator.Error!void {
        if (response.body.len > self.max_entry_bytes) {
            // 与 Rust 调试日志一致：被拒绝的值会被释放。
            var dropped = response;
            dropped.deinitFields(response.allocator);
            return;
        }

        var moved = response;
        errdefer moved.deinitFields(moved.allocator);
        const node = try self.gpa.create(CachedResponse);
        errdefer self.gpa.destroy(node);
        node.* = moved;
        node.allocator = self.gpa;
        node.refs = std.atomic.Value(u32).init(1);

        // 插入成功后，存储持有节点的唯一初始引用。
        try self.entries.insert(key, node);
    }

    /// 累计命中/未命中计数器（仅用于可观测性）。
    pub fn stats(self: *ResponseCache) ttl.CacheStats {
        return self.entries.stats();
    }

    fn weighResponse(_: *const CacheKey, value: *const *CachedResponse) u32 {
        return std.math.cast(u32, value.*.body.len) orelse std.math.maxInt(u32);
    }
};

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
            .allocator = gpa,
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

    // ---------- response_key：键空间版本 ----------

    // 默认键必须是在 `cache_key_version` 下产生的键，因此提升版本
    // 就是移动整个键空间的唯一开关。
    test "默认缓存键使用声明的版本号" {
        const s = scope("u-1", "default");
        const expected = cache.responseKeyVersioned(s, "gpt-4o", "openai", "body", cache.cache_key_version);
        const actual = cache.responseKey(s, "gpt-4o", "openai", "body");
        try std_ct.testing.expect(std_ct.meta.eql(expected, actual));
    }

    // 提升版本必须使所有键失效，因此迁移是干净切换，
    // 而不是新旧布局之间静默共用别名。
    test "提升版本号使所有缓存键失效" {
        const samples = [_]struct {
            scope: cache.CacheScope,
            model: []const u8,
            protocol: []const u8,
            body: []const u8,
        }{
            .{ .scope = scope("u-1", "default"), .model = "gpt-4o", .protocol = "openai", .body = "body" },
            .{ .scope = scope("u-123", "premium"), .model = "23gpt-4o", .protocol = "anthropic", .body = "other" },
        };
        for (samples) |sample| {
            const v1 = cache.responseKeyVersioned(sample.scope, sample.model, sample.protocol, sample.body, 1);
            const v2 = cache.responseKeyVersioned(sample.scope, sample.model, sample.protocol, sample.body, 2);
            try std_ct.testing.expect(!std_ct.meta.eql(v1, v2));
        }
    }

    // ---------- response_key：隔离 ----------

    // 相同输入 → 相同键（写入侧和读取侧必须派生完全相同的键，
    // 否则缓存永远不会命中）。捕获的缺陷：键派生中的任何非确定性
    // （随机盐、映射迭代顺序、不稳定的序列化）。
    test "相同请求生成稳定缓存键" {
        const body = "{\"model\":\"gpt-4o\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}";
        const k1 = cache.responseKey(scope("u-1", "default"), "gpt-4o", "openai", body);
        const k2 = cache.responseKey(scope("u-1", "default"), "gpt-4o", "openai", body);
        try std_ct.testing.expect(std_ct.meta.eql(k1, k2));
    }

    // 隔离范围（用户 + 群组）隔离条目：缓存答复绝不会跨用户、群组或
    // 模型价格类别重放。捕获的缺陷：用户范围泄漏
    // （用户 A 读到用户 B 的答复）。
    test "缓存键随 scope、model、protocol 和 body 变化" {
        const body_a = "{\"prompt\":\"a\"}";
        const base = cache.responseKey(scope("u-1", "default"), "gpt-4o", "openai", body_a);

        try std_ct.testing.expect(!std_ct.meta.eql(cache.responseKey(scope("u-2", "default"), "gpt-4o", "openai", body_a), base));
        try std_ct.testing.expect(!std_ct.meta.eql(cache.responseKey(scope("u-1", "premium"), "gpt-4o", "openai", body_a), base));
        try std_ct.testing.expect(!std_ct.meta.eql(cache.responseKey(scope("u-1", "default"), "gpt-4o-mini", "openai", body_a), base));
        try std_ct.testing.expect(!std_ct.meta.eql(cache.responseKey(scope("u-1", "default"), "gpt-4o", "anthropic", body_a), base));
        try std_ct.testing.expect(!std_ct.meta.eql(cache.responseKey(scope("u-1", "default"), "gpt-4o", "openai", "{\"prompt\":\"b\"}"), base));
    }

    // 按长度分隔的组件边界：`("ab", "c")` 和 `("a", "bc")` 这类
    // 拼接不得发生碰撞。捕获的缺陷：用普通拼接连接组件 —— 客户端可控的
    // 模型名称可能跨越请求体边界，导致重放另一个请求的答复。
    test "缓存键组件边界隔离且不因拼接碰撞" {
        const k1 = cache.responseKey(scope("u-1", "default"), "23gpt-4o", "openai", "body");
        const k2 = cache.responseKey(scope("u-123", "default"), "gpt-4o", "openai", "body");
        try std_ct.testing.expect(!std_ct.meta.eql(k1, k2));
    }

    // ---------- ResponseCache：存储 / 查询 / 防护 ----------

    // 存储 → 查询的往返会重放相同的响应体和归属。捕获的缺陷：
    // 丢失任何重放字段（状态 / 响应体 / 计数 / 渠道）都会使重放的
    // 计费或行为与原调用不同。
    test "存储后查询完整还原缓存条目" {
        const gpa = std_ct.testing.allocator;
        const c = try cache.ResponseCache.withLimits(gpa, std_ct.testing.io, 60 * std_ct.time.ns_per_s, 64 * 1024 * 1024, 1024 * 1024);
        defer c.deinit();

        const key = cache.responseKey(scope("u-1", "default"), "gpt-4o", "openai", "req");
        try c.store(key, try entry(gpa, 200, "{\"answer\":true}", "ch-a"));

        const hit = c.lookup(&key).?;
        defer hit.release();
        try std_ct.testing.expectEqual(@as(u16, 200), hit.status);
        try std_ct.testing.expectEqualStrings("{\"answer\":true}", hit.body);
        try std_ct.testing.expectEqual(@as(u64, 10), hit.usage.prompt_tokens);
        try std_ct.testing.expectEqual(@as(u64, 20), hit.usage.completion_tokens);
        try std_ct.testing.expectEqualStrings("ch-a", hit.channel_key);
        try std_ct.testing.expectEqualStrings("unit-ch-a", hit.unit_key);
        try std_ct.testing.expectEqualStrings("gpt-4o", hit.public_model);
        try std_ct.testing.expectEqualStrings("gpt-4o-2024", hit.upstream_model);
        try std_ct.testing.expectEqualStrings("default", hit.group);
    }

    // 超过单条目上限的条目在存储时会被拒绝。捕获的缺陷：
    // 一个巨大答复独占一个槽位的全部字节预算。
    test "拒绝存储超出单条目上限的 body" {
        const gpa = std_ct.testing.allocator;
        const c = try cache.ResponseCache.withLimits(gpa, std_ct.testing.io, 60 * std_ct.time.ns_per_s, 64 * 1024 * 1024, 100);
        defer c.deinit();

        const key = cache.responseKey(scope("u-1", "default"), "gpt-4o", "openai", "req");
        const oversized: [101]u8 = @splat(0);
        try c.store(key, try entry(gpa, 200, &oversized, "ch-a"));
        try std_ct.testing.expect(c.lookup(&key) == null);
    }

    // 总字节预算限制已存储的响应体：第二个 1500 字节的答复
    // 超过 2000 字节预算，从而驱逐第一个条目（LRU）。捕获的缺陷：
    // 内存上限完全没有得到执行。
    test "总字节预算超限时驱逐最旧条目" {
        const gpa = std_ct.testing.allocator;
        const c = try cache.ResponseCache.withLimits(gpa, std_ct.testing.io, 60 * std_ct.time.ns_per_s, 2000, 10_000);
        defer c.deinit();

        const k1 = cache.responseKey(scope("u-1", "default"), "gpt-4o", "openai", "req-1");
        const k2 = cache.responseKey(scope("u-1", "default"), "gpt-4o", "openai", "req-2");
        const body: [1500]u8 = @splat(0);
        try c.store(k1, try entry(gpa, 200, &body, "ch-a"));
        try c.store(k2, try entry(gpa, 200, &body, "ch-b"));

        try std_ct.testing.expectEqual(@as(usize, 1), c.len());
        try std_ct.testing.expect(c.lookup(&k1) == null);
        const hit = c.lookup(&k2);
        try std_ct.testing.expect(hit != null);
        if (hit) |h| h.release();
    }

    // 过期条目在查询时未命中。捕获的缺陷：超过 TTL 仍重放答复 ——
    // TTL 是新鲜度契约，不是驱逐提示。
    test "过期缓存条目查询时未命中" {
        const gpa = std_ct.testing.allocator;
        const c = try cache.ResponseCache.withLimits(gpa, std_ct.testing.io, 50 * std_ct.time.ns_per_ms, 64 * 1024 * 1024, 1024 * 1024);
        defer c.deinit();

        const key = cache.responseKey(scope("u-1", "default"), "gpt-4o", "openai", "req");
        try c.store(key, try entry(gpa, 200, "{}", "ch-a"));
        const first = c.lookup(&key);
        try std_ct.testing.expect(first != null);
        if (first) |hit| hit.release();

        try sleepMs(120);
        try std_ct.testing.expect(c.lookup(&key) == null);
    }

    // 命中/未命中计数器体现缓存的价值。捕获的缺陷：计数器漂移
    // 让坏缓存看起来健康（或让好缓存看起来毫无作用）。
    test "ResponseCache 正确统计命中与未命中" {
        const gpa = std_ct.testing.allocator;
        const c = try cache.ResponseCache.withLimits(gpa, std_ct.testing.io, 60 * std_ct.time.ns_per_s, 64 * 1024 * 1024, 1024 * 1024);
        defer c.deinit();

        const key = cache.responseKey(scope("u-1", "default"), "gpt-4o", "openai", "req");
        _ = c.lookup(&key);
        try c.store(key, try entry(gpa, 200, "{}", "ch-a"));
        const hit = c.lookup(&key);
        if (hit) |h| h.release();

        const stats = c.stats();
        try std_ct.testing.expectEqual(@as(u64, 1), stats.hits);
        try std_ct.testing.expectEqual(@as(u64, 1), stats.misses);
    }
};
test {
    std.testing.refAllDecls(test_cache_tests_cache);
}

// ---- 来自 cache/tests/hash_consistency.zig 的就地测试 ----
const test_cache_tests_hash_consistency = struct {
    // 哈希候选比较的共享测试框架（Zig 移植）。
    //
    // 候选算法、送入每个哈希的精确字节布局和样本语料集中在一处定义，
    // 因此缓存键的隔离语义使用与 Rust `benches/support/hash_candidates.rs`
    // 框架相同的输入来断言。
    //
    // 每个候选都对同一个预编码缓冲区做哈希：隔离字段和请求体，
    // 各自带有 8 字节大端长度前缀。前缀用于防止边界碰撞
    // （`("u-1","23gpt-4o")` 与 `("u-123","gpt-4o")`），因此各候选间
    // 必须完全一致 —— 否则比较衡量的是不同语义，而不是不同哈希函数。
    //
    // ## Zig 侧替换（明示，不静默）
    //
    // Rust 框架测量了 `blake3`、`xxhash-rust`、`siphasher`、`ahash` 和
    // `foldhash`。Zig 0.17 的 std_ct 提供 SHA-256、BLAKE3、SipHash-2-4（128 位）和
    // XXH3-64，但没有 XXH3-128、ahash 或 foldhash。移植保留相同的
    // 候选名单和相同的可观察属性：
    //
    // - `xxh3_128` 由两个使用不同种子的 64 位 XXH3 通道组合而成
    //   （16 字节输出）。它是确定性的 128 位指纹，宽度/确定性/碰撞/隔离
    //   断言考察的正是这一点；它与 Rust XXH3-128 摘要并非逐字节相同。
    // - `ahash_fixed` 和 `foldhash_fixed` 被声明为跨进程不稳定
    //   （本测试锁定的上游策略），此处用固定种子的 std_ct 哈希器计算，
    //   使机械断言仍可运行。
    //
    // SHA-256 仍是生产基线，并对照 `hash_consistency.zig` 中发布的
    // NIST 向量进行验证。

    const Allocator = std_ct.mem.Allocator;

    /// 每个候选在响应缓存中会存储的摘要宽度。
    pub const Algorithm = enum {
        /// 生产基线：SHA-256，32 字节摘要。
        sha256,
        /// BLAKE3，32 字节摘要。
        blake3_256,
        /// BLAKE3 摘要，保留前 16 字节。
        blake3_128,
        /// XXH3 128 位，保存为两个小端字。
        xxh3_128,
        /// XXH3 64 位。跨用户隔离键的碰撞余量太小；仅保留用于展示
        /// 速度与碰撞之间的权衡。
        xxh3_64,
        /// 固定密钥的 SipHash-2-4：跨进程确定（不同于随机化的
        /// std_ct 哈希器），因此可作为稳定指纹进行测量。
        siphash24_128,
        /// 固定种子的 ahash。纳入是为了展示它无法跨构建/平台复现，
        /// 因此不具备共享缓存键资格。
        ahash_fixed,
        /// 固定种子的 foldhash。与 ahash 存在相同的可复现性限制。
        foldhash_fixed,

        /// 所有候选，按报告顺序排列（生产基线优先）。
        pub const all = [_]Algorithm{
            .sha256,
            .blake3_256,
            .blake3_128,
            .xxh3_128,
            .xxh3_64,
            .siphash24_128,
            .ahash_fixed,
            .foldhash_fixed,
        };

        /// 报告中使用的简短稳定标签。
        pub fn label(self: Algorithm) []const u8 {
            return switch (self) {
                .sha256 => "sha256",
                .blake3_256 => "blake3_256",
                .blake3_128 => "blake3_128",
                .xxh3_128 => "xxh3_128",
                .xxh3_64 => "xxh3_64",
                .siphash24_128 => "siphash24_128",
                .ahash_fixed => "ahash_fixed",
                .foldhash_fixed => "foldhash_fixed",
            };
        }

        /// 此候选在缓存键中存储的摘要宽度（字节）。
        pub fn digestLen(self: Algorithm) usize {
            return switch (self) {
                .sha256, .blake3_256 => 32,
                .blake3_128, .xxh3_128, .siphash24_128 => 16,
                .xxh3_64, .ahash_fixed, .foldhash_fixed => 8,
            };
        }

        /// 摘要是否预期跨进程和重新构建保持一致。
        ///
        /// `false` 表示该值只在单个进程内有效：若用作共享缓存键，
        /// 跨工作进程或重启后都会静默未命中。
        pub fn isCrossProcessStable(self: Algorithm) bool {
            return switch (self) {
                .sha256,
                .blake3_256,
                .blake3_128,
                .xxh3_128,
                .xxh3_64,
                .siphash24_128,
                => true,
                .ahash_fixed, .foldhash_fixed => false,
            };
        }

        /// 用此候选计算 `input` 的摘要。结果归调用方所有。
        pub fn digest(self: Algorithm, gpa: Allocator, input: []const u8) Allocator.Error![]u8 {
            switch (self) {
                .sha256 => {
                    var out: [32]u8 = undefined;
                    std_ct.crypto.hash.sha2.Sha256.hash(input, &out, .{});
                    return gpa.dupe(u8, &out);
                },
                .blake3_256 => {
                    var out: [32]u8 = undefined;
                    std_ct.crypto.hash.Blake3.hash(input, &out, .{});
                    return gpa.dupe(u8, &out);
                },
                .blake3_128 => {
                    var out: [32]u8 = undefined;
                    std_ct.crypto.hash.Blake3.hash(input, &out, .{});
                    return gpa.dupe(u8, out[0..16]);
                },
                .xxh3_128 => {
                    var out: [16]u8 = undefined;
                    writeU64Le(out[0..], std_ct.hash.XxHash3.hash(0, input));
                    writeU64Le(out[8..], std_ct.hash.XxHash3.hash(1, input));
                    return gpa.dupe(u8, &out);
                },
                .xxh3_64 => {
                    var out: [8]u8 = undefined;
                    writeU64Le(out[0..], std_ct.hash.XxHash3.hash(0, input));
                    return gpa.dupe(u8, &out);
                },
                .siphash24_128 => {
                    // 固定密钥（k0、k1 来自 Rust 框架，小端）；带随机密钥的
                    // 键控哈希无法作为共享缓存键。
                    const key = [_]u8{
                        0x00, 0x0b, 0x00, 0x05, 0x00, 0x09, 0x00, 0x07,
                        0x00, 0x13, 0x00, 0x11, 0x00, 0x0f, 0x00, 0x0d,
                    };
                    // SipHash-2-4，128 位输出：`std_ct.hash.SipHash128` 是泛型
                    // 构造器，接收压缩/终结轮数。
                    var hasher = std_ct.hash.SipHash128(2, 4).init(&key);
                    hasher.update(input);
                    var out: [16]u8 = undefined;
                    hasher.final(&out);
                    return gpa.dupe(u8, &out);
                },
                .ahash_fixed, .foldhash_fixed => {
                    // 替代实现：Zig std_ct 没有 ahash/foldhash。固定种子保证
                    // 进程内确定；使其不具备共享键资格的是声明的稳定性标志。
                    var hasher = std_ct.hash.Wyhash.init(0);
                    hasher.update(input);
                    var out: [8]u8 = undefined;
                    writeU64Le(out[0..], hasher.final());
                    return gpa.dupe(u8, &out);
                },
            }
        }
    };

    fn writeU64Le(out: []u8, value: u64) void {
        const buffer: *[8]u8 = @ptrCast(out.ptr);
        std_ct.mem.writeInt(u64, buffer, value, .little);
    }

    fn writeU64Be(out: []u8, value: u64) void {
        const buffer: *[8]u8 = @ptrCast(out.ptr);
        std_ct.mem.writeInt(u64, buffer, value, .big);
    }

    /// 生产键所看到的四个隔离字段和请求体。
    pub const RequestCase = struct {
        user_key: []const u8,
        group: []const u8,
        model: []const u8,
        protocol: []const u8,
        body: []const u8,

        /// 按 `responseKey` 的组件布局编码；固定的键空间版本字节不参与此测试编码。
        ///
        /// 每个组件都带有 8 字节大端长度前缀；请求体也不例外。
        pub fn encode(self: RequestCase, gpa: Allocator) Allocator.Error![]u8 {
            const parts = [_][]const u8{ self.user_key, self.group, self.model, self.protocol, self.body };
            var total: usize = 0;
            for (parts) |part| total += 8 + part.len;

            const out = try gpa.alloc(u8, total);
            errdefer gpa.free(out);
            var pos: usize = 0;
            for (parts) |part| {
                writeU64Be(out[pos..], @intCast(part.len));
                pos += 8;
                @memcpy(out[pos..][0..part.len], part);
                pos += part.len;
            }
            return out;
        }
    };

    /// 覆盖已观察请求分布的请求体大小：短聊天请求、
    /// 携带工具的请求、长上下文请求，以及 32 KiB 的最坏情况。
    pub const body_sizes = [_]usize{ 512, 4 * 1024, 16 * 1024, 32 * 1024 };

    /// 用固定种子构建由不同请求组成的语料，使每次运行完全一致。
    ///
    /// 样本循环使用各种请求体大小，并改变每个隔离字段，这正是碰撞测试
    /// 所需的：仅在一个组件上有所不同的近似重复输入。
    pub fn corpus(gpa: Allocator, count: usize) Allocator.Error![]RequestCase {
        const models = [_][]const u8{ "gpt-4o", "gpt-4o-mini", "claude-3-5-sonnet", "gemini-1.5-pro" };
        const protocols = [_][]const u8{ "openai", "anthropic", "gemini", "responses" };
        const groups = [_][]const u8{ "default", "premium", "internal" };

        var prng = std_ct.Random.DefaultPrng.init(0x5eed_1e55);
        const random = prng.random();

        const cases = try gpa.alloc(RequestCase, count);
        errdefer gpa.free(cases);
        for (cases, 0..) |*item, index| {
            const size = body_sizes[index % body_sizes.len];
            const body = try gpa.alloc(u8, size);
            errdefer gpa.free(body);
            random.bytes(body);
            item.* = .{
                .user_key = try std_ct.fmt.allocPrint(gpa, "user-{d}", .{index}),
                .group = try gpa.dupe(u8, groups[index % groups.len]),
                .model = try gpa.dupe(u8, models[index % models.len]),
                .protocol = try gpa.dupe(u8, protocols[index % protocols.len]),
                .body = body,
            };
        }
        return cases;
    }

    /// 一对绝不能碰撞的输入，并附断言失败时使用的描述。
    pub const BoundaryPair = struct {
        description: []const u8,
        left: RequestCase,
        right: RequestCase,
    };

    /// 绝不能碰撞的输入对：每一对恰好在一个组件上不同。
    ///
    /// 拼接陷阱是 `"u-1","23gpt-4o"` 与 `"u-123","gpt-4o"` 这一对：
    /// 没有长度前缀时它们会拼成相同字节，因此只有前缀能保持二者不同。
    pub const boundary_pairs = [_]BoundaryPair{
        .{
            .description = "body differs by one trailing byte",
            .left = .{ .user_key = "u-1", .group = "default", .model = "gpt-4o", .protocol = "openai", .body = "{\"q\":\"hi\"}" },
            .right = .{ .user_key = "u-1", .group = "default", .model = "gpt-4o", .protocol = "openai", .body = "{\"q\":\"hi \"}" },
        },
        .{
            .description = "user+model boundary trap",
            .left = .{ .user_key = "u-1", .group = "default", .model = "23gpt-4o", .protocol = "openai", .body = "{\"q\":\"hi\"}" },
            .right = .{ .user_key = "u-123", .group = "default", .model = "gpt-4o", .protocol = "openai", .body = "{\"q\":\"hi\"}" },
        },
        .{
            .description = "different user",
            .left = .{ .user_key = "u-1", .group = "default", .model = "gpt-4o", .protocol = "openai", .body = "{\"q\":\"hi\"}" },
            .right = .{ .user_key = "u-2", .group = "default", .model = "gpt-4o", .protocol = "openai", .body = "{\"q\":\"hi\"}" },
        },
        .{
            .description = "different group",
            .left = .{ .user_key = "u-1", .group = "default", .model = "gpt-4o", .protocol = "openai", .body = "{\"q\":\"hi\"}" },
            .right = .{ .user_key = "u-1", .group = "premium", .model = "gpt-4o", .protocol = "openai", .body = "{\"q\":\"hi\"}" },
        },
        .{
            .description = "different protocol",
            .left = .{ .user_key = "u-1", .group = "default", .model = "gpt-4o", .protocol = "openai", .body = "{\"q\":\"hi\"}" },
            .right = .{ .user_key = "u-1", .group = "default", .model = "gpt-4o", .protocol = "anthropic", .body = "{\"q\":\"hi\"}" },
        },
    };

    // 哈希候选比较的正确性和一致性测试。
    //
    // 目的：以证据判断响应缓存键是否必须继续使用 SHA-256。
    // 基准测试测量速度；本文件检查缓存键所需的属性：
    //
    // - **正确性**：每个候选返回声明宽度的摘要，且生产所用的
    //   SHA-256 与已发布的 NIST 向量一致（证明测试框架送入的
    //   字节符合预期）。
    // - **确定性**：相同输入在重复调用时产生相同摘要 —— 在同一进程内
    //   也会变化的键永远不会命中。
    // - **样本规模下的碰撞抵抗力**：2048 个不同请求为每个候选产生 2048
    //   个不同摘要。这是冒烟检查，不是碰撞抵抗力证明：2048 个样本无法
    //   区分 64 位与 256 位的生日碰撞界限。
    // - **隔离性**：恰好在一个组件上不同的输入（包括拼接陷阱）
    //   绝不共享摘要。
    //
    // 验收：`Algorithm.all` 中的每个候选都通过正确性、确定性、
    // 碰撞和隔离检查。跨进程稳定性是一项声明的策略
    // （`isCrossProcessStable`），单独断言，因为它无法在单个进程内观察。
    //
    // Zig 移植将候选替换为 Zig 标准库可提供的实现；哈希
    // 测试框架内联于下方。

    const std_ct = @import("std");

    // 碰撞/隔离扫描的样本数。按要求超过 2000，且足以让意外碰撞
    // 或损坏的编码立即显现。
    const sample_count: usize = 2048;

    fn encodedCorpus(gpa: std_ct.mem.Allocator) ![][]u8 {
        const cases = try corpus(gpa, sample_count);
        const encoded = try gpa.alloc([]u8, cases.len);
        for (cases, 0..) |item, index| encoded[index] = try item.encode(gpa);
        return encoded;
    }

    // 每个候选都返回声明宽度的摘要，且重复结果完全一致。
    test "各摘要宽度符合声明且结果确定" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const gpa = arena.allocator();

        const samples = try encodedCorpus(gpa);
        for (Algorithm.all) |algorithm| {
            for (samples) |bytes| {
                const first = try algorithm.digest(gpa, bytes);
                const second = try algorithm.digest(gpa, bytes);
                try std_ct.testing.expectEqual(algorithm.digestLen(), first.len);
                try std_ct.testing.expectEqualSlices(u8, first, second);
            }
        }
    }

    // 对每个候选而言，2048 个不同请求都绝不碰撞。
    test "2048 个不同请求的摘要无碰撞" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const gpa = arena.allocator();

        const samples = try encodedCorpus(gpa);
        for (Algorithm.all) |algorithm| {
            var seen: std_ct.StringHashMapUnmanaged(void) = .empty;
            for (samples) |bytes| {
                const digest = try algorithm.digest(gpa, bytes);
                const gop = try seen.getOrPut(gpa, digest);
                try std_ct.testing.expect(!gop.found_existing);
            }
            try std_ct.testing.expectEqual(@as(u32, sample_count), seen.count());
            seen.deinit(gpa);
        }
    }

    // 仅在一个组件上不同的输入（包括拼接陷阱）始终保持不同。
    test "隔离边界不同的输入摘要不碰撞" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const gpa = arena.allocator();

        for (Algorithm.all) |algorithm| {
            for (&boundary_pairs) |pair| {
                const left_bytes = try pair.left.encode(gpa);
                const right_bytes = try pair.right.encode(gpa);
                try std_ct.testing.expect(!std_ct.mem.eql(u8, left_bytes, right_bytes));
                const left = try algorithm.digest(gpa, left_bytes);
                const right = try algorithm.digest(gpa, right_bytes);
                try std_ct.testing.expect(!std_ct.mem.eql(u8, left, right));
            }
        }
    }

    // SHA-256 与已发布的 NIST 向量一致，证明测试框架哈希的是预期字节。
    test "SHA-256 匹配已发布测试向量" {
        var empty_digest: [32]u8 = undefined;
        std_ct.crypto.hash.sha2.Sha256.hash("", &empty_digest, .{});
        const empty_hex = std_ct.fmt.bytesToHex(empty_digest, .lower);
        try std_ct.testing.expectEqualStrings(
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
            &empty_hex,
        );

        var abc_digest: [32]u8 = undefined;
        std_ct.crypto.hash.sha2.Sha256.hash("abc", &abc_digest, .{});
        const abc_hex = std_ct.fmt.bytesToHex(abc_digest, .lower);
        try std_ct.testing.expectEqualStrings(
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
            &abc_hex,
        );
    }

    // 独立计算的摘要彼此一致，因此不存在隐藏的逐实例随机种子。
    test "稳定哈希候选的摘要可独立复现" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const gpa = arena.allocator();

        const samples = try encodedCorpus(gpa);
        for (Algorithm.all) |algorithm| {
            if (!algorithm.isCrossProcessStable()) continue;
            for (samples[0..64]) |bytes| {
                const first = try algorithm.digest(gpa, bytes);
                const second = try algorithm.digest(gpa, bytes);
                try std_ct.testing.expectEqualSlices(u8, first, second);
            }
        }
    }

    // 稳定性策略是明确的：只有非随机化摘要才能作为共享缓存的键。
    test "哈希稳定性策略与声明标志一致" {
        try std_ct.testing.expect(Algorithm.sha256.isCrossProcessStable());
        try std_ct.testing.expect(!Algorithm.ahash_fixed.isCrossProcessStable());
        try std_ct.testing.expect(!Algorithm.foldhash_fixed.isCrossProcessStable());
        try std_ct.testing.expect(Algorithm.blake3_256.isCrossProcessStable() and Algorithm.xxh3_128.isCrossProcessStable());
    }
};

test {
    std.testing.refAllDecls(test_cache_tests_hash_consistency);
}
