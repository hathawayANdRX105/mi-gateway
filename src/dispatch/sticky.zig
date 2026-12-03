//! `sticky` —— 前缀缓存粘性绑定表。
//!
//! 同一 (session × public model) 对命中过上游前缀缓存后，渠道被绑定进本表；后续
//! 请求在**先验层**获得加成（加成消费方是 select），而健康/冷却/限流/并发门控的
//! 否决权完全不变 —— 粘性是提示，不是事实。
//!
//! ## 键构成
//!
//! [`StickyKey`] = `(public_model, prefix)`，其中 `prefix` 是以下之一：
//!
//! - `"sid:" + 显式 session id`（**首选**）：`x-session-id` 头（或装配时预填的
//!   `RequestCtx.session_hint`），截断到 [`session_prefix_limit`] 字节，超大头部
//!   不会撑爆表内存；
//! - `"fp:" + 原始请求体前 4KB 的 64 位零键哈希`（[`fingerprint_window`] 字节）：
//!   共享前缀的弱粘性。**只存哈希，从不存前缀文本**（隐私 + 内存有界）。
//!
//! ## 指纹来源：原始请求体，而不是适配后的体
//!
//! 设计 §3.1 最初说“用 `adapted_body`（协议桥适配后的统一上游视图）”，但路由侧
//! **物理上拿不到**：协议适配（`rewrite_upstream_model` + `translate_request`）发生在
//! `forward_once` 内部，即 **`dispatch.select` 之后**。因此指纹来源是
//! `RequestMeta.body` 的 `InMemory` 原始字节，且**写侧（结算写表）与读侧（路由查找）
//! 必须用同一来源** —— 两者都取 `ctx.request.body` 的原始字节。
//!
//! **已知限制（不粉饰）**：同一 session 经不同客户端协议（`[OI]` / Anthropic /
//! Gemini 入口）进入时，原始字节不同 ⇒ 指纹键不同 ⇒ 查找未命中 ⇒ 行为退化为现状
//!（仅 P2C，无粘性）。这是**分布变化，不是正确性损失**：未命中只损失一次加成。
//! 跨协议强粘性的主路径是显式 `x-session-id` 头。
//!
//! ## 生命周期
//!
//! - 存储坐在共享缓存底座 [`TtlCache`](gateway_cache.TtlCache) 上：**容量驱逐是存储
//!   的职责** —— 表满时驱逐最近最少使用的绑定，新 session 永不被稳定热集饿死；
//! - 默认 TTL 300s（在 Claude 的 5m 缓存寿命内）；重复 `bind` **滑动过期**。两层
//!   强制：每条目的 `expire_at_ms` 对本表自己的（可注入）时钟检查 —— 读时权威，
//!   `expire_at <= now` 即过期 —— 以及存储层 TTL，机会性回收过期条目（维护 + 读时
//!   过期）；
//! - 过期查找当场删除条目，所以它不能占位；
//! - 表满 / 过期 / 无键来源 / 表未挂载 ⇒ 一律退化为“不粘性”，从不 panic。容量 0
//!   被字面遵守：什么都不写。

const std = @import("std");
const Allocator = std.mem.Allocator;

const gateway_cache = @import("gateway_cache");

const Clock = @import("root.zig").Clock;

/// 喂给指纹的原始体字节数（前 4KB）。长会话的键由开头段决定，所以尾部改写（继续
/// 对话的正常形态）不会分裂键。
pub const fingerprint_window: usize = 4096;

/// `sid:` 前缀的字节上限（含 `"sid:"` 本身）。超长值在 UTF-8 字符边界上截断 ——
/// 头部值由客户端控制，不截断就是内存放大面。
pub const session_prefix_limit: usize = 128;

/// 显式 session 头名（路由侧从 `RequestMeta.headers` 提取的兜底来源）。
pub const session_header: []const u8 = "x-session-id";

/// 粘性键：(公共模型名, 前缀身份)。
pub const StickyKey = struct {
    public_model: []const u8,
    /// `"sid:<session>"` 或 `"fp:<016x 哈希>"`（见模块文档）。
    prefix: []const u8,

    /// 构造粘性键。null = “本请求不粘性”（调用方直接走现状路径）。
    ///
    /// 优先级：
    /// 1. `session_hint` trim 后非空 ⇒ `prefix = "sid:" + hint`（截断到
    ///    [`session_prefix_limit`] 字节）。空白 / 空串视为**没有** session 头 ——
    ///    否则所有会话会挤进同一个 `"sid:"` 键互相污染。
    /// 2. 否则回退到原始体指纹（[`fingerprint_window`] 字节）；`raw_body` 为 null
    ///    （不是 `InMemory`）或体为空 ⇒ null：没有共享前缀，没有理由粘性。
    pub fn fromRequest(
        allocator: Allocator,
        public_model: []const u8,
        session_hint: ?[]const u8,
        raw_body: ?[]const u8,
    ) Allocator.Error!?StickyKey {
        const prefix: []const u8 = blk: {
            if (session_hint) |raw_hint| {
                const hint = std.mem.trim(u8, raw_hint, " \t\r\n");
                if (hint.len != 0) {
                    const joined = try std.mem.concat(allocator, u8, &.{ "sid:", hint });
                    defer allocator.free(joined);
                    break :blk try allocator.dupe(u8, truncateUtf8(joined, session_prefix_limit));
                }
            }
            const body = raw_body orelse return null;
            if (body.len == 0) return null;
            break :blk try fingerprint(allocator, body);
        };
        errdefer allocator.free(prefix);
        return .{
            .public_model = try allocator.dupe(u8, public_model),
            .prefix = prefix,
        };
    }

    pub fn deinit(self: *const StickyKey, allocator: Allocator) void {
        allocator.free(self.public_model);
        allocator.free(self.prefix);
    }

    pub fn dupe(self: StickyKey, allocator: Allocator) Allocator.Error!StickyKey {
        const model = try allocator.dupe(u8, self.public_model);
        errdefer allocator.free(model);
        return .{ .public_model = model, .prefix = try allocator.dupe(u8, self.prefix) };
    }

    pub fn eql(a: StickyKey, b: StickyKey) bool {
        return std.mem.eql(u8, a.public_model, b.public_model) and
            std.mem.eql(u8, a.prefix, b.prefix);
    }
};

/// 一条绑定：渠道键 + 绝对过期时刻（ms，本表自己的时钟帧）。
///
/// 过期随值一起走，因为表的时钟可注入（测试用假时钟）：存储层 TTL 跑真实时钟，
/// 读时边界跑这个。
///
/// 引用计数：`gateway_cache.TtlCache` 对引用计数型值在 `get` 时 `retain`、驱逐时
/// `release`，所以这里提供 `retain` / `release`（Rust `Arc` 的对应物）。
pub const StickyEntry = struct {
    allocator: Allocator,
    refs: std.atomic.Value(u32) = .init(1),
    channel_key: []const u8,
    expire_at_ms: u64,

    /// 堆上创建一条绑定（引用计数 1，所有权交给调用方/缓存）。
    pub fn create(allocator: Allocator, channel_key: []const u8, expire_at_ms: u64) Allocator.Error!*StickyEntry {
        const self = try allocator.create(StickyEntry);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .channel_key = try allocator.dupe(u8, channel_key),
            .expire_at_ms = expire_at_ms,
        };
        return self;
    }

    pub fn retain(self: *StickyEntry) *StickyEntry {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }

    pub fn release(self: *StickyEntry) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            self.allocator.free(self.channel_key);
            self.allocator.destroy(self);
        }
    }

    /// 按值克隆（公开 API 形状；调用方 `deinit`）。
    pub fn dupe(self: *const StickyEntry, allocator: Allocator) Allocator.Error!StickyEntry {
        return .{
            .allocator = allocator,
            .channel_key = try allocator.dupe(u8, self.channel_key),
            .expire_at_ms = self.expire_at_ms,
        };
    }

    pub fn deinit(self: *const StickyEntry, allocator: Allocator) void {
        allocator.free(self.channel_key);
    }
};

/// 粘性绑定表：`(public model, prefix)` → 渠道。
///
/// 纯内存、单实例（绑定不跨实例共享）。时钟可注入（测试用假时钟）；默认 `std.Io`
/// 墙钟毫秒。容量驱逐与回收委托给共享 [`TtlCache`](gateway_cache.TtlCache) 底座；
/// 本表拥有绑定语义（本表时钟上的滑动 TTL）。
pub const StickyTable = struct {
    allocator: Allocator,
    entries: gateway_cache.TtlCache([]const u8, *StickyEntry),
    clock: Clock,
    ttl_ms: u64,
    capacity: usize,

    /// 默认档：TTL 300s / 容量 10_000 / 墙钟毫秒。
    pub fn init(allocator: Allocator, io: std.Io) StickyTable {
        // 默认档：TTL 300s / 容量 10_000 / 墙钟毫秒。
        return initWithClock(allocator, io, .{ .real = io }, 300_000, 10_000);
    }

    /// 注入时钟 + 自定义 TTL / 容量（测试用假时钟与小容量）。
    pub fn initWithClock(
        allocator: Allocator,
        io: std.Io,
        clock: Clock,
        ttl_ms: u64,
        capacity: usize,
    ) StickyTable {
        return .{
            .allocator = allocator,
            .entries = gateway_cache.TtlCache([]const u8, *StickyEntry).boundedWithTtl(
                allocator,
                io,
                @intCast(capacity),
                ttl_ms * std.time.ns_per_ms,
            ),
            .clock = clock,
            .ttl_ms = ttl_ms,
            .capacity = capacity,
        };
    }

    pub fn deinit(self: *StickyTable) void {
        self.entries.deinit();
    }

    /// 本表的时钟读数（ms）。[`lookup`] 的 `now_ms` 必须来自这里 —— 调用方不持有
    /// 表的时钟，混入外部时钟会扭曲 TTL 判定。
    pub fn nowMs(self: *StickyTable) u64 {
        return self.clock.nowMs();
    }

    /// 当前条目数（活绑定；存储维护尚未回收的过期条目也计入）。用于可观测性与
    /// 回收行为的测试断言。
    pub fn len(self: *StickyTable) usize {
        return self.entries.len();
    }

    pub fn isEmpty(self: *StickyTable) bool {
        return self.entries.isEmpty();
    }

    /// 写入 / 延长绑定：`expire_at = now + ttl`（滑动 TTL；活跃会话不断自我续期）。
    /// 容量压力是存储的事：表满时驱逐最近最少使用的绑定以容纳新条目。容量 0 在任何
    /// 写入前拒绝。
    ///
    /// 消费 `key`（Rust 侧按值传入的 `String` 所有权）。
    pub fn bind(self: *StickyTable, key: StickyKey, channel_key: []const u8) Allocator.Error!void {
        defer key.deinit(self.allocator);
        if (self.capacity == 0) return;

        const now = self.clock.nowMs();

        // 缓存会复制编码键并消费条目；临时编码键仍由调用方释放。
        const encoded: []const u8 = try encodeKey(self.allocator, key);
        defer self.allocator.free(encoded);
        const entry = try StickyEntry.create(self.allocator, channel_key, now +| self.ttl_ms);

        try self.entries.insert(encoded, entry);
    }

    /// 查找粘性渠道：命中返回渠道键（调用方负责释放）；过期 / 不存在返回 null
    ///（过期条目当场删除）。
    ///
    /// `now_ms` 必须是本表时钟的读数（见 [`nowMs`]）。
    pub fn lookup(self: *StickyTable, key: *const StickyKey, now_ms: u64) Allocator.Error!?[]u8 {
        const encoded: []const u8 = try encodeKey(self.allocator, key.*);
        defer self.allocator.free(encoded);
        const entry = self.entries.get(&encoded) orelse return null;
        defer entry.release();
        if (entry.expire_at_ms > now_ms) {
            return try self.allocator.dupe(u8, entry.channel_key);
        }
        // 读时边界：`expire_at <= now` 即过期 → 当场删除；不存在无需动作。
        self.entries.invalidate(&encoded);
        return null;
    }
};

/// 原始请求体指纹：对前 4 KiB 使用零密钥 SipHash-1-3。
/// Rust 的 `[u8]::hash` 会在原始字节前喂入长度前缀。
fn fingerprint(allocator: Allocator, body: []const u8) Allocator.Error![]u8 {
    const window = body[0..@min(body.len, fingerprint_window)];
    const zero_key: [16]u8 = @splat(0);
    var hasher = std.hash.SipHash64(1, 3).init(&zero_key);
    var length: [8]u8 = undefined;
    std.mem.writeInt(u64, &length, @intCast(window.len), .little);
    hasher.update(&length);
    hasher.update(window);
    return std.fmt.allocPrint(allocator, "fp:{x:0>16}", .{hasher.finalInt()});
}

/// 带长度分隔的映射键：模型字节不会与前缀边界混淆。
fn encodeKey(allocator: Allocator, key: StickyKey) Allocator.Error![]u8 {
    const out = try allocator.alloc(u8, 8 + key.public_model.len + key.prefix.len);
    const length: *[8]u8 = @ptrCast(out.ptr);
    std.mem.writeInt(u64, length, @intCast(key.public_model.len), .big);
    @memcpy(out[8..][0..key.public_model.len], key.public_model);
    @memcpy(out[8 + key.public_model.len ..], key.prefix);
    return out;
}

fn truncateUtf8(text: []const u8, limit: usize) []const u8 {
    if (text.len <= limit) return text;
    var index = limit;
    while (index > 0 and (text[index] & 0xc0) == 0x80) : (index -= 1) {}
    return text[0..index];
}

const __colocated_test_namespace = @This();

// ---- 就近放置的测试，来源 dispatch/tests/sticky_table.zig ----
const test_dispatch_tests_sticky_table = struct {
    // 粘性键构造、TTL/容量行为，以及 DispatchStage 的查找接线。

    const std_ct = @import("std");

    const dispatch = @import("root.zig");

    const pipeline = @import("gateway_pipeline");

    const t0: u64 = 1_000_000;

    const body = "{\"model\":\"gpt-4o\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}";

    fn fpKey(a: std_ct.mem.Allocator, model: []const u8, payload: []const u8) !dispatch.StickyKey {
        return (try dispatch.StickyKey.fromRequest(a, model, null, payload)).?;
    }

    fn sidKey(a: std_ct.mem.Allocator, model: []const u8, sid: []const u8) !dispatch.StickyKey {
        return (try dispatch.StickyKey.fromRequest(a, model, sid, null)).?;
    }

    fn table(a: std_ct.mem.Allocator, now: *const u64, ttl: u64, capacity: usize) dispatch.StickyTable {
        return dispatch.StickyTable.initWithClock(a, std_ct.testing.io, dispatch.Clock.fixed(now), ttl, capacity);
    }

    fn stageRequest(a: std_ct.mem.Allocator, model: []const u8, payload: []const u8, hint: ?[]const u8, header: ?[]const u8) !pipeline.RequestCtx {
        const headers = if (header != null) try a.alloc(pipeline.Header, 1) else try a.alloc(pipeline.Header, 0);
        if (header) |value| headers[0] = .{ .name = "x-session-id", .value = value };
        var ctx = try pipeline.RequestCtx.fromParts(a, "POST", "/v1/chat/completions", headers, payload, "127.0.0.1");
        ctx.requested_model = model;
        ctx.session_hint = hint;
        return ctx;
    }

    test "键忽略指纹窗口之外的差异" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const left = try a.alloc(u8, 5_000);
        const right = try a.alloc(u8, 5_000);
        @memset(left, 'a');
        @memcpy(right, left);
        right[4_999] = 'b';
        var k1 = try fpKey(a, "gpt", left);
        defer k1.deinit(a);
        var k2 = try fpKey(a, "gpt", right);
        defer k2.deinit(a);
        try std_ct.testing.expect(k1.eql(k2));
        left[0] = 'b';
        var changed = try fpKey(a, "gpt", left);
        defer changed.deinit(a);
        try std_ct.testing.expect(!k1.eql(changed));
    }

    test "模型或会话提示变化会改变键" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var one = try sidKey(a, "gpt-4o", "s-1");
        defer one.deinit(a);
        var other_model = try sidKey(a, "claude", "s-1");
        defer other_model.deinit(a);
        var other_sid = try sidKey(a, "gpt-4o", "s-2");
        defer other_sid.deinit(a);
        try std_ct.testing.expect(!one.eql(other_model));
        try std_ct.testing.expect(!one.eql(other_sid));
    }

    test "会话提示优先于请求体指纹" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var one = (try dispatch.StickyKey.fromRequest(a, "gpt", "session", body)).?;
        defer one.deinit(a);
        var two = (try dispatch.StickyKey.fromRequest(a, "gpt", "session", "{}")).?;
        defer two.deinit(a);
        try std_ct.testing.expect(one.eql(two));
        try std_ct.testing.expectEqualStrings("sid:session", one.prefix);
    }

    test "指纹稳定，不同协议包装产生不同键" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var one = try fpKey(a, "gpt", body);
        defer one.deinit(a);
        var same = try fpKey(a, "gpt", body);
        defer same.deinit(a);
        var wrapped = try fpKey(a, "gpt", "{\"different\":true}");
        defer wrapped.deinit(a);
        try std_ct.testing.expect(one.eql(same));
        try std_ct.testing.expect(!one.eql(wrapped));
    }

    test "无可用请求体返回 null，空白会话提示回退到指纹" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        try std_ct.testing.expect((try dispatch.StickyKey.fromRequest(a, "gpt", null, null)) == null);
        try std_ct.testing.expect((try dispatch.StickyKey.fromRequest(a, "gpt", null, "")) == null);
        var blank = (try dispatch.StickyKey.fromRequest(a, "gpt", "  \t", body)).?;
        defer blank.deinit(a);
        try std_ct.testing.expect(std_ct.mem.startsWith(u8, blank.prefix, "fp:"));
    }

    test "会话提示键截断至 128 字节且保持 UTF-8 有效" {
        var arena = std_ct.heap.ArenaAllocator.init(std_ct.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const hint = try a.alloc(u8, 300);
        for (0..100) |index| @memcpy(hint[index * 3 ..][0..3], "界");
        var key = (try dispatch.StickyKey.fromRequest(a, "gpt", hint, null)).?;
        defer key.deinit(a);
        try std_ct.testing.expect(key.prefix.len <= 128);
        try std_ct.testing.expect(std_ct.unicode.utf8ValidateSlice(key.prefix));
    }

    test "绑定后在 TTL 内命中，重新绑定会滑动过期时间" {
        var now = t0;
        var sticky = table(std_ct.testing.allocator, &now, 100, 10);
        defer sticky.deinit();
        const key = try sidKey(std_ct.testing.allocator, "gpt", "s");
        const lookup_key = try key.dupe(std_ct.testing.allocator);
        defer lookup_key.deinit(std_ct.testing.allocator);
        try sticky.bind(key, "ch");
        const hit = (try sticky.lookup(&lookup_key, now)).?;
        defer std_ct.testing.allocator.free(hit);
        try std_ct.testing.expectEqualStrings("ch", hit);
        now += 60;
        try sticky.bind(try sidKey(std_ct.testing.allocator, "gpt", "s"), "ch");
        now += 60;
        const rebound = (try sticky.lookup(&lookup_key, now)).?;
        defer std_ct.testing.allocator.free(rebound);
        try std_ct.testing.expectEqualStrings("ch", rebound);
        now += 41;
        try std_ct.testing.expect((try sticky.lookup(&lookup_key, now)) == null);
    }

    test "过期条目会删除而非仅未命中" {
        var now = t0;
        var sticky = table(std_ct.testing.allocator, &now, 10, 1);
        defer sticky.deinit();
        const key = try sidKey(std_ct.testing.allocator, "gpt", "s");
        const lookup_key = try key.dupe(std_ct.testing.allocator);
        defer lookup_key.deinit(std_ct.testing.allocator);
        try sticky.bind(key, "ch");
        now += 11;
        try std_ct.testing.expect((try sticky.lookup(&lookup_key, now)) == null);
        try std_ct.testing.expect(sticky.isEmpty());
    }

    test "有效条目满表时仍接纳新键" {
        var now = t0;
        var sticky = table(std_ct.testing.allocator, &now, 100, 2);
        defer sticky.deinit();
        try sticky.bind(try sidKey(std_ct.testing.allocator, "gpt", "s-0"), "ch-0");
        try sticky.bind(try sidKey(std_ct.testing.allocator, "gpt", "s-1"), "ch-1");
        try sticky.bind(try sidKey(std_ct.testing.allocator, "gpt", "s-2"), "ch-2");
        try std_ct.testing.expectEqual(@as(usize, 2), sticky.len());
        var first = try sidKey(std_ct.testing.allocator, "gpt", "s-0");
        defer first.deinit(std_ct.testing.allocator);
        try std_ct.testing.expect((try sticky.lookup(&first, now)) == null);
        var fresh = try sidKey(std_ct.testing.allocator, "gpt", "s-2");
        defer fresh.deinit(std_ct.testing.allocator);
        const hit = (try sticky.lookup(&fresh, now)).?;
        defer std_ct.testing.allocator.free(hit);
        try std_ct.testing.expectEqualStrings("ch-2", hit);
    }

    /// 生产默认容量（与 `StickyTable.init` 一致）。
    const capacity_cap: usize = 10_000;

    test "默认容量为一万条" {
        var now = t0;
        var sticky = table(std_ct.testing.allocator, &now, 100_000, capacity_cap);
        defer sticky.deinit();
        for (0..capacity_cap + 1) |index| {
            const sid = try std_ct.fmt.allocPrint(std_ct.testing.allocator, "s-{d}", .{index});
            defer std_ct.testing.allocator.free(sid);
            try sticky.bind(try sidKey(std_ct.testing.allocator, "gpt", sid), "ch");
        }
        try std_ct.testing.expectEqual(capacity_cap, sticky.len());
    }

    test "容量为零时不写入且不报错" {
        var now = t0;
        var sticky = table(std_ct.testing.allocator, &now, 100, 0);
        defer sticky.deinit();
        var key = try sidKey(std_ct.testing.allocator, "gpt", "s");
        try sticky.bind(key, "ch");
        try std_ct.testing.expect(sticky.isEmpty());
        try std_ct.testing.expect((try sticky.lookup(&key, now)) == null);
    }

    test "满表条目过期后可接纳新绑定" {
        var now = t0;
        var sticky = table(std_ct.testing.allocator, &now, 1, 1);
        defer sticky.deinit();
        try sticky.bind(try sidKey(std_ct.testing.allocator, "gpt", "old"), "old");
        now += 2;
        try sticky.bind(try sidKey(std_ct.testing.allocator, "gpt", "fresh"), "fresh");
        try std_ct.testing.expectEqual(@as(usize, 1), sticky.len());
        var fresh = try sidKey(std_ct.testing.allocator, "gpt", "fresh");
        defer fresh.deinit(std_ct.testing.allocator);
        const hit = (try sticky.lookup(&fresh, now)).?;
        defer std_ct.testing.allocator.free(hit);
        try std_ct.testing.expectEqualStrings("fresh", hit);
    }

    /// 并发向同一粘性表写入绑定关系的工作线程。
    const StickyBindWorker = struct {
        fn run(t: *dispatch.StickyTable, id: usize) void {
            for (0..100) |index| {
                const sid = std_ct.fmt.allocPrint(t.allocator, "{d}-{d}", .{ id, index }) catch return;
                defer t.allocator.free(sid);
                const key = sidKey(t.allocator, "gpt", sid) catch return;
                t.bind(key, "ch") catch return;
            }
        }
    };

    test "并发写入满表不会 panic 或死锁" {
        var now = t0;
        var sticky = table(std_ct.testing.allocator, &now, 100_000, 16);
        defer sticky.deinit();
        var threads: [4]std_ct.Thread = undefined;
        for (&threads, 0..) |*thread, index| thread.* = try std_ct.Thread.spawn(.{}, StickyBindWorker.run, .{ &sticky, index });
        for (threads) |thread| thread.join();
        try std_ct.testing.expect(sticky.len() <= 16);
    }
};
test {
    std.testing.refAllDecls(test_dispatch_tests_sticky_table);
}
