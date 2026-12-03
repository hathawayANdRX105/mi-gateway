//! 结算 —— 扫描结果 + 计价 → `UsageEvent`（交给消费方的 settle sink）。
//!
//! 非流式响应体的 `finish_reason` / `usage` 提取现在住在 [`usage`]
//! （`extractFinishReason` / `extractUsage`）；本文件只保留 [`settleEvent`]。
//!
//! 调用方：`gateway_forward` 的结算点 —— 流式路径的 `stream::finish` 与非流式
//! 成功/失败出口上的 stage telemetry 钩子。sink 持久化事件（并赋值记录身份：sync
//! key / 版本 / origin / 时间）；observe 直接从存储表聚合，不阻塞转发。

const std = @import("std");
const Allocator = std.mem.Allocator;

const gateway_core = @import("gateway_core");
const records = gateway_core.records;
const UsageEvent = records.UsageEvent;

const ledger = @import("ledger.zig");
const pricing = @import("pricing.zig");
const scanner = @import("scanner.zig");

/// 构建一个 `UsageEvent`，由调用方通过 settle sink 持久化。
///
/// `is_stream` 是请求的流式意图（流式扫描链传 true；非流式提交点与失败观测事件传
/// 请求体的 `stream` 字段）；它逐字进入 `UsageEvent.is_stream`。
/// `finish_reason` 是上游 stop reason（非流式提交点通过
/// [`usage.extractFinishReason`] 从响应体提取，流式扫描链传末帧捕获的值，失败观测
/// 路径传 null，因为结构上不存在）；它逐字进入 `UsageEvent.finish_reason`。
/// `group` 与 model 一起进入 [`pricing.PriceTable.lookup`]（实现可以按组定价），
/// 并逐字复制进 `UsageEvent.group_id`（生效分组）；
/// `group_ratio` 是请求组倍率（`GroupRecord.rate_multiplier`），乘进
/// [`pricing.priceOf`]；拿不到真实组倍率的库层调用方传 1.0。
///
/// 记录身份（去重键 / schema 版本 / origin / 时间戳）**不**在这里赋值：sink 实现
/// 在持久化时赋值，唯一性与去重属于事件消费方。
///
/// `allocator` 拥有返回事件里的全部字符串（Rust 的 `String` 分配在此显式化），
/// 调用方用 [`UsageEvent.deinit`] 释放。
pub fn settleEvent(
    allocator: Allocator,
    counts: scanner.TokenCounts,
    is_stream: bool,
    group: []const u8,
    group_ratio: f64,
    hold: *const ledger.Hold,
    price_table: pricing.PriceTable,
    channel_key: []const u8,
    route_unit_key: []const u8,
    public_model: []const u8,
    upstream_model: []const u8,
    first_token_ms: u32,
    duration_ms: u32,
    status_code: u16,
    error_message: ?[]const u8,
    finish_reason: ?[]const u8,
) Allocator.Error!UsageEvent {
    // 组倍率完全来自调用方传入的 group_ratio。
    const price = price_table.lookup(public_model, group) orelse pricing.ModelPrice{
        .input = 0.0,
        .output = 0.0,
        .cache = 0.0,
        .group_multiplier = 1.0,
    };

    const cost = pricing.priceOf(counts, &price, group_ratio);

    // 先建立不含动态字符串的事件，后续任何分配失败都由 errdefer 统一清理。
    var event = UsageEvent{
        .token_key = "",
        .user_key = "",
        .channel_key = "",
        .route_unit_key = "",
        .group_id = "",
        .public_model = "",
        .upstream_model = "",
        .prompt_tokens = counts.prompt,
        .completion_tokens = counts.completion,
        .cached_tokens = counts.cached,
        .cache_creation_tokens = counts.cache_creation,
        .reasoning_tokens = counts.reasoning,
        .is_stream = is_stream,
        .first_token_ms = first_token_ms,
        .duration_ms = duration_ms,
        .cost = cost,
        .status_code = status_code,
        .error_message = null,
        .finish_reason = null,
    };
    errdefer event.deinit(allocator);

    // 生效分组就是本次结算传入的组；记录里必须带真实组名，而不是空串。
    event.group_id = try records.dupe(allocator, group);

    event.token_key = try records.dupe(allocator, hold.token_key);
    event.user_key = try records.dupe(allocator, hold.user_key);
    event.channel_key = try records.dupe(allocator, channel_key);
    event.route_unit_key = try records.dupe(allocator, route_unit_key);
    event.public_model = try records.dupe(allocator, public_model);
    event.upstream_model = try records.dupe(allocator, upstream_model);

    event.error_message = try records.dupeOpt(allocator, error_message);
    event.finish_reason = try records.dupeOpt(allocator, finish_reason);

    return event;
}

const __colocated_test_namespace = @This();

// ---- 来自 metering/tests/settle_group.zig 的就地测试 ----
const test_metering_tests_settle_group = struct {
    // settle / sink 测试 —— 组感知的计价链，以及落结算产物的通道
    // （`tests/settle_group.rs` 的逐项平移）。
    //
    // 覆盖三种行为：
    // 1. `settleEvent` 把 `group` 透传给 `PriceTable.lookup` 并把 `group_ratio` 乘进
    //    成本（库层证据：此前断开的组倍率链确实接通了）；
    // 2. 未知模型使用默认免费价，但仍产出事件（下界语义）；
    // 3. `SettleSink` 可由应用侧的内存 mock 实现并收到事件。

    const std_ct = @import("std");

    const gateway_core_ct = @import("gateway_core");

    const metering = @import("root.zig");

    const ModelPrice = metering.pricing.ModelPrice;

    const TokenCounts = metering.scanner.TokenCounts;

    /// 假价格表：同一模型按组返回不同价格 —— 证明 group 真的到达 lookup。
    const GroupTable = struct {
        pub fn lookup(_: *const GroupTable, model: []const u8, group: []const u8) ?ModelPrice {
            if (std_ct.mem.eql(u8, model, "gpt-4o")) {
                if (std_ct.mem.eql(u8, group, "vip")) {
                    return .{ .input = 30.0, .output = 60.0, .cache = 0.0, .group_multiplier = 1.0 };
                }
                return .{ .input = 15.0, .output = 60.0, .cache = 0.0, .group_multiplier = 1.0 };
            }
            return null;
        }
    };

    fn hold(gpa: std_ct.mem.Allocator) !metering.Hold {
        return metering.Hold.init(gpa, 0, 0, "u1", "t1");
    }

    /// 内存 sink mock（与应用侧实现同形状）：可以收集结算产物。
    ///
    /// `submit` 拿到的是借用事件：mock 深拷贝并拥有副本，调用方随后仍释放自己的事件。
    const VecSink = struct {
        allocator: std_ct.mem.Allocator,
        events: std_ct.ArrayList(UsageEvent) = .empty,

        pub fn submit(self: *VecSink, event: *const UsageEvent) void {
            const owned = event.dupe(self.allocator) catch @panic("vec sink: out of memory");
            self.events.append(self.allocator, owned) catch @panic("vec sink: out of memory");
        }

        fn deinit(self: *VecSink) void {
            for (self.events.items) |*event| event.deinit(self.allocator);
            self.events.deinit(self.allocator);
        }

        fn sink(self: *VecSink) metering.SettleSink {
            return metering.SettleSink.from(VecSink, self);
        }
    };

    // 组选择价格，`group_ratio` 再乘上去：1M prompt 按 vip 价（$30/M）× ratio 2 → $60。
    test "结算事件应用分组价格和 `group_ratio`" {
        const gpa = std_ct.testing.allocator;
        var table = GroupTable{};
        const price_table = metering.pricing.PriceTable.from(GroupTable, &table);
        const attribution = try hold(gpa);
        defer attribution.deinit(gpa);

        const counts = TokenCounts{ .prompt = 1_000_000 };
        var event = try metering.settleEvent(
            gpa,
            counts,
            true,
            "vip",
            2.0,
            &attribution,
            price_table,
            "ch",
            "ru",
            "gpt-4o",
            "gpt-4o",
            0,
            0,
            200,
            null,
            null,
        );
        defer event.deinit(gpa);
        // $30/M × 1M × 组倍率 2 = $60 → 60 * 500_000 = 30_000_000
        try std_ct.testing.expectEqual(@as(i64, 30_000_000), event.cost);
        // 生效分组逐字落入事件（此前恒为空串，消费方无法按组归属）。
        try std_ct.testing.expectEqualStrings("vip", event.group_id);
        // is_stream 逐字进入记录（流式路径的证据）。
        try std_ct.testing.expect(event.is_stream);

        // 默认组回落到 $15/M、ratio 1.0 → 7_500_000
        var baseline_event = try metering.settleEvent(
            gpa,
            counts,
            false,
            "default",
            1.0,
            &attribution,
            price_table,
            "ch",
            "ru",
            "gpt-4o",
            "gpt-4o",
            0,
            0,
            200,
            null,
            null,
        );
        defer baseline_event.deinit(gpa);
        try std_ct.testing.expectEqual(@as(i64, 7_500_000), baseline_event.cost);
        try std_ct.testing.expect(!baseline_event.is_stream);
        try std_ct.testing.expectEqualStrings("default", baseline_event.group_id);

        // 事件归属键来自 hold。
        try std_ct.testing.expectEqualStrings("u1", baseline_event.user_key);
        try std_ct.testing.expectEqualStrings("t1", baseline_event.token_key);
    }

    // 未知模型 → 默认免费价（0），但事件仍然产出；error/status 逐字落入事件。
    test "未知模型免费结算并透传错误字段" {
        const gpa = std_ct.testing.allocator;
        var table = GroupTable{};
        const price_table = metering.pricing.PriceTable.from(GroupTable, &table);
        const attribution = try hold(gpa);
        defer attribution.deinit(gpa);

        const counts = TokenCounts{ .prompt = 1000, .completion = 500 };
        var free_event = try metering.settleEvent(
            gpa,
            counts,
            false,
            "vip",
            2.0,
            &attribution,
            price_table,
            "ch",
            "ru",
            "free-model",
            "free",
            0,
            0,
            200,
            null,
            null,
        );
        defer free_event.deinit(gpa);
        try std_ct.testing.expectEqual(@as(i64, 0), free_event.cost);

        var failed_event = try metering.settleEvent(
            gpa,
            counts,
            false,
            "default",
            1.0,
            &attribution,
            price_table,
            "ch",
            "ru",
            "gpt-4o",
            "gpt-4o",
            0,
            0,
            500,
            "upstream exploded",
            null,
        );
        defer failed_event.deinit(gpa);
        try std_ct.testing.expectEqual(@as(u16, 500), failed_event.status_code);
        try std_ct.testing.expectEqualStrings("upstream exploded", failed_event.error_message.?);
    }

    test "`SettleSink` 接收结算事件" {
        const gpa = std_ct.testing.allocator;
        var table = GroupTable{};
        const price_table = metering.pricing.PriceTable.from(GroupTable, &table);
        const attribution = try hold(gpa);
        defer attribution.deinit(gpa);
        var sink = VecSink{ .allocator = gpa };
        defer sink.deinit();

        const counts = TokenCounts{ .prompt = 100, .completion = 50 };
        var event = try metering.settleEvent(
            gpa,
            counts,
            false,
            "default",
            1.0,
            &attribution,
            price_table,
            "ch",
            "ru",
            "gpt-4o",
            "gpt-4o",
            0,
            0,
            200,
            null,
            null,
        );
        defer event.deinit(gpa);
        sink.sink().submit(&event);

        const events = sink.events.items;
        try std_ct.testing.expectEqual(@as(usize, 1), events.len);
        try std_ct.testing.expectEqual(@as(u64, 100), events[0].prompt_tokens);
        try std_ct.testing.expectEqual(@as(u64, 50), events[0].completion_tokens);
        // (100×15 + 50×60)/1e6 × 500_000 = 2_250
        try std_ct.testing.expectEqual(@as(i64, 2_250), events[0].cost);
    }

    // `settleEvent` 透传 `finish_reason`：给了就落入记录，没给就是 null。
    test "结算事件透传 `finish_reason`" {
        const gpa = std_ct.testing.allocator;
        var table = GroupTable{};
        const price_table = metering.pricing.PriceTable.from(GroupTable, &table);
        const attribution = try hold(gpa);
        defer attribution.deinit(gpa);

        const counts = TokenCounts{ .prompt = 1, .completion = 1 };
        var with_reason = try metering.settleEvent(
            gpa,
            counts,
            false,
            "default",
            1.0,
            &attribution,
            price_table,
            "ch",
            "ru",
            "gpt-4o",
            "gpt-4o",
            0,
            0,
            200,
            null,
            "stop",
        );
        defer with_reason.deinit(gpa);
        try std_ct.testing.expectEqualStrings("stop", with_reason.finish_reason.?);

        var without_reason = try metering.settleEvent(
            gpa,
            counts,
            false,
            "default",
            1.0,
            &attribution,
            price_table,
            "ch",
            "ru",
            "gpt-4o",
            "gpt-4o",
            0,
            0,
            200,
            null,
            null,
        );
        defer without_reason.deinit(gpa);
        try std_ct.testing.expectEqual(@as(?[]const u8, null), without_reason.finish_reason);
    }

    // 数量明细透传到事件；缓存写入属于输入计费，必须反映在 `cost`。
    test "结算事件透传数量明细并按缓存写入计价" {
        const gpa = std_ct.testing.allocator;
        var table = GroupTable{};
        const price_table = metering.pricing.PriceTable.from(GroupTable, &table);
        const attribution = try hold(gpa);
        defer attribution.deinit(gpa);

        const base = TokenCounts{
            .prompt = 100,
            .completion = 40,
            .cached = 30,
            .cache_creation = 0,
            .reasoning = 0,
            .prompt_includes_cache = false,
        };
        const detailed = TokenCounts{
            .prompt = base.prompt,
            .completion = base.completion,
            .cached = base.cached,
            .cache_creation = 20,
            .reasoning = 12,
            .prompt_includes_cache = base.prompt_includes_cache,
        };

        var plain = try metering.settleEvent(
            gpa,
            base,
            true,
            "default",
            1.0,
            &attribution,
            price_table,
            "ch",
            "ru",
            "gpt-4o",
            "gpt-4o",
            0,
            0,
            200,
            null,
            null,
        );
        defer plain.deinit(gpa);
        var with_details = try metering.settleEvent(
            gpa,
            detailed,
            true,
            "default",
            1.0,
            &attribution,
            price_table,
            "ch",
            "ru",
            "gpt-4o",
            "gpt-4o",
            0,
            0,
            200,
            null,
            null,
        );
        defer with_details.deinit(gpa);

        try std_ct.testing.expectEqual(@as(u64, 20), with_details.cache_creation_tokens);
        try std_ct.testing.expectEqual(@as(u64, 12), with_details.reasoning_tokens);
        try std_ct.testing.expectEqual(
            plain.cost + 150,
            with_details.cost,
        );
    }
};
test {
    std.testing.refAllDecls(test_metering_tests_settle_group);
}
