//! 计价 —— `TokenCounts` → 成本（内部单位）。
//!
//! V1：静态倍率表（合约目录快照）；V2：new-api 的 `price_expression` 引擎（版本化
//! 编译 / AST / 冻结快照 / 请求规则）。
//!
//! 价格来源：模型价格取自目录快照（输入/输出/缓存三列，单位 $/M token）。
//!
//! 价格**词汇** —— `ModelPrice` 与 `PriceTable` 端口 —— 住在 `gateway_core::metering`
//! 并在此重导出，因为计费域在它自己的表上实现该端口，且不得为此链接本引擎。下面的
//! 算术（[`priceOf`]，需要 `scanner.TokenCounts`）留在引擎里：那是结算行为，不是
//! 双方交换的值。

const std = @import("std");
const Allocator = std.mem.Allocator;

const gateway_core = @import("gateway_core");
const scanner = @import("scanner.zig");

pub const ModelPrice = gateway_core.metering.ModelPrice;
pub const PriceTable = gateway_core.metering.PriceTable;

/// 结算价格计算。
///
/// 内部单位换算来自 [`gateway_core.gate.internal_units_per_dollar`]（`500_000`
/// 单位 = $1，new-api 语义），即
/// cost =（in+out+cache 美元）× `price.group_multiplier` × `group_ratio` ×
/// `internal_units_per_dollar`，向上取整（`.ceil()`：非零用量至少 1 单位，零用量保持 0）。
///
/// `group_ratio` 是请求组倍率（`GroupRecord.rate_multiplier`），默认 1.0；它与表里的
/// `group_multiplier` 相乘，两级倍率保持各自独立语义。
///
/// 缓存记账遵循厂商形状（[`TokenCounts.prompt_includes_cache`]）：OpenAI/Gemini 把
/// 缓存 token 报在 `prompt` **之内**，所以缓存部分从输入计费里扣除、按
/// `price.cache` 单独计价一次；Claude 报在 `prompt` 之外，`prompt` 已经是不含缓存的
/// 输入。没有这条，OpenAI 与 Gemini 的缓存命中会被收两次（输入价 + 缓存价）。
/// 缓存**写入**留在输入计费里：价格表没有写入列。
///
/// token 计数受请求大小限制（远低于 2^52），因此 u64 → f64 转换是精确的。f64 → i64
/// 转换安全：snap 后的值非负且受价格行约束。
pub fn priceOf(counts: scanner.TokenCounts, price: *const ModelPrice, group_ratio: f64) i64 {
    var billable_input = if (counts.prompt_includes_cache)
        counts.prompt -| counts.cached
    else
        counts.prompt;
    if (!counts.prompt_includes_cache) billable_input +|= counts.cache_creation;
    const input_cost = @as(f64, @floatFromInt(billable_input)) * price.input / 1e6;
    const output_cost = @as(f64, @floatFromInt(counts.completion)) * price.output / 1e6;
    const cache_cost = @as(f64, @floatFromInt(counts.cached)) * price.cache / 1e6;

    const total_dollars = (input_cost + output_cost + cache_cost) * price.group_multiplier * group_ratio;
    const raw = total_dollars * gateway_core.gate.internal_units_per_dollar;

    // 计费向上取整，但浮点噪声会把本该是整数（如 2250.0）的和推成 2250.0000000002，
    // 直接 ceil 会每次事件多收 1 单位。先在小容差内 snap 到最近整数，再对真实小数
    // 部分 ceil。
    const snapped = if (@abs(raw - @round(raw)) < 1e-6) @round(raw) else @ceil(raw);

    // Rust 的 `as i64` 对超范围浮点饱和、对 NaN 给 0；Zig 的 `@trunc` 会
    // panic。这里的显式分支保留了 Rust 的边界语义（价格表/组倍率是配置输入，
    // 可能被写成极端值）。
    if (std.math.isNan(snapped)) return 0;
    const limit: f64 = 9_223_372_036_854_775_808.0; // 2^63
    if (snapped >= limit) return std.math.maxInt(i64);
    if (snapped <= -limit) return std.math.minInt(i64);

    if (snapped == 0 and total_dollars != 0) return 1;
    return @trunc(snapped);
}

/// 由配置支撑的价格表实现。
///
/// Rust 原实现持有 `HashMap<String, ModelPrice>`（`new` 消费它）。Zig 侧由调用方交出
/// 一组 `(model, price)` 条目，表复制模型键并拥有它们，因此字面量键是安全的。
pub const ConfigPriceTable = struct {
    allocator: Allocator,
    prices: std.StringHashMapUnmanaged(ModelPrice) = .empty,

    pub const Entry = struct {
        model: []const u8,
        price: ModelPrice,
    };

    /// 从条目构建（键被复制，条目本身不被接管）。
    pub fn init(allocator: Allocator, entries: []const Entry) Allocator.Error!ConfigPriceTable {
        var table = ConfigPriceTable{ .allocator = allocator };
        errdefer table.deinit();
        for (entries) |entry| {
            if (table.prices.contains(entry.model)) continue;
            const key = try allocator.dupe(u8, entry.model);
            errdefer allocator.free(key);
            try table.prices.put(allocator, key, entry.price);
        }

        return table;
    }

    pub fn deinit(self: *ConfigPriceTable) void {
        var iterator = self.prices.iterator();
        while (iterator.next()) |entry| self.allocator.free(entry.key_ptr.*);

        self.prices.deinit(self.allocator);
        self.prices = .empty;
    }

    /// 配置表只按模型匹配；权威组倍率（`group_ratio`）由结算时调用方提供，因此本实现
    /// 忽略 `group` 参数。
    pub fn lookup(self: *const ConfigPriceTable, model: []const u8, group: []const u8) ?ModelPrice {
        _ = group;
        return self.prices.get(model);
    }
};

const __colocated_test_namespace = @This();

// ---- 来自 metering/tests/pricing.zig 的就地测试 ----
const test_metering_tests_pricing = struct {
    // pricing 测试 —— 验证成本计算（`tests/pricing.rs` 的逐项平移）。

    const std_ct = @import("std");

    const metering = @import("root.zig");

    const TokenCounts = metering.scanner.TokenCounts;

    test "零 token 的价格为零" {
        const counts = TokenCounts{};
        const price = ModelPrice{ .input = 15.0, .output = 60.0, .cache = 0.0, .group_multiplier = 1.0 };
        try std_ct.testing.expectEqual(@as(i64, 0), metering.pricing.priceOf(counts, &price, 1.0));
    }

    test "仅输入 token 的价格" {
        const counts = TokenCounts{ .prompt = 1_000_000 };
        const price = ModelPrice{ .input = 15.0, .output = 60.0, .cache = 0.0, .group_multiplier = 1.0 };
        // 1M * $15/M = $15 → 15 * 500_000 = 7_500_000
        try std_ct.testing.expectEqual(@as(i64, 7_500_000), metering.pricing.priceOf(counts, &price, 1.0));
    }

    test "仅输出 token 的价格" {
        const counts = TokenCounts{ .completion = 500_000 };
        const price = ModelPrice{ .input = 15.0, .output = 60.0, .cache = 0.0, .group_multiplier = 1.0 };
        // 500K * $60/M = $30 → 30 * 500_000 = 15_000_000
        try std_ct.testing.expectEqual(@as(i64, 15_000_000), metering.pricing.priceOf(counts, &price, 1.0));
    }

    test "价格应用 `group_multiplier`" {
        const counts = TokenCounts{ .prompt = 1_000_000, .completion = 1_000_000 };
        const price = ModelPrice{ .input = 15.0, .output = 60.0, .cache = 0.0, .group_multiplier = 2.0 };
        // (1M * 15/M + 1M * 60/M) * 2 = ($15 + $60) * 2 = $150 → 75_000_000
        try std_ct.testing.expectEqual(@as(i64, 75_000_000), metering.pricing.priceOf(counts, &price, 1.0));
    }

    test "免费模型价格为零" {
        const counts = TokenCounts{ .prompt = 1000, .completion = 500 };
        const price = ModelPrice{ .input = 0.0, .output = 0.0, .cache = 0.0, .group_multiplier = 1.0 };
        try std_ct.testing.expectEqual(@as(i64, 0), metering.pricing.priceOf(counts, &price, 1.0));
    }

    // ---------- group_ratio（请求组倍率） ----------

    // `group_ratio=2` 在表的 `group_multiplier` 之上再乘一次：成本翻倍。
    test "`group_ratio` 使价格翻倍" {
        const counts = TokenCounts{ .prompt = 1_000_000, .completion = 1_000_000 };
        const price = ModelPrice{ .input = 15.0, .output = 60.0, .cache = 0.0, .group_multiplier = 1.0 };
        // $75 × 倍率 1.0 × 组倍率 2 = $150 → 75_000_000
        try std_ct.testing.expectEqual(@as(i64, 75_000_000), metering.pricing.priceOf(counts, &price, 2.0));
    }

    // 两级倍率相乘：表的 gm 与请求侧 `group_ratio` 独立叠加。
    test "`group_multiplier` 与 `group_ratio` 相乘" {
        const counts = TokenCounts{ .prompt = 1_000_000 };
        const price = ModelPrice{ .input = 15.0, .output = 60.0, .cache = 0.0, .group_multiplier = 3.0 };
        // $15 × 3（倍率）× 4（组倍率）= $180 → 90_000_000
        try std_ct.testing.expectEqual(@as(i64, 90_000_000), metering.pricing.priceOf(counts, &price, 4.0));
    }

    // 下界语义：非零用量向上取整到至少 1 单位（7.5 → 8），零用量保持 0。
    test "非零价格向上取整且不小于 1" {
        const counts = TokenCounts{ .prompt = 1 };
        const price = ModelPrice{ .input = 15.0, .output = 60.0, .cache = 0.0, .group_multiplier = 1.0 };
        // 1 tok × $15/M = $1.5e-5 → ×500_000 = 7.5 → 向上取整 8
        try std_ct.testing.expectEqual(@as(i64, 8), metering.pricing.priceOf(counts, &price, 1.0));
        // 0 tokens 不产生费用（ceil 不会把零抬成非零）
        try std_ct.testing.expectEqual(@as(i64, 0), metering.pricing.priceOf(TokenCounts{}, &price, 2.0));
    }

    // 缓存列独立计价，同样吃两级倍率。
    test "缓存价格应用 `group_multiplier` 和 `group_ratio`" {
        const counts = TokenCounts{ .cached = 1_000_000 };
        const price = ModelPrice{ .input = 15.0, .output = 60.0, .cache = 3.75, .group_multiplier = 2.0 };
        // $3.75 × 2（倍率）× 1（组倍率）= $7.5 → 3_750_000
        try std_ct.testing.expectEqual(@as(i64, 3_750_000), metering.pricing.priceOf(counts, &price, 1.0));
    }

    // ---------- ConfigPriceTable::lookup(model, group)（按模型查价） ----------

    // 配置表按模型匹配，与组无关（真实组倍率走 settle 的 `group_ratio`，不经过表）；
    // 未知模型 → null（settle 视为免费）。
    test "配置表忽略分组并按模型命中" {
        const gpa = std_ct.testing.allocator;
        var table = try metering.pricing.ConfigPriceTable.init(gpa, &.{
            .{ .model = "gpt-4o", .price = .{ .input = 15.0, .output = 60.0, .cache = 0.0, .group_multiplier = 1.0 } },
        });
        defer table.deinit();

        try std_ct.testing.expect(table.lookup("gpt-4o", "default") != null);
        try std_ct.testing.expect(table.lookup("gpt-4o", "vip") != null);
        try std_ct.testing.expect(table.lookup("unknown-model", "vip") == null);

        // 端口形状（Rust 的 `impl PriceTable for ConfigPriceTable`）：调用方只拿 vtable
        // 也能按模型命中。
        const port = metering.pricing.PriceTable.from(metering.pricing.ConfigPriceTable, &table);
        try std_ct.testing.expect(port.lookup("gpt-4o", "default") != null);
        try std_ct.testing.expect(port.lookup("unknown-model", "default") == null);
    }

    // OpenAI/Gemini 把缓存 token 报在 `prompt_tokens` **之内**；Claude 报在
    // `input_tokens` 之外。两种形状描述同一请求，必须计价相同：200 输入按输入价 +
    // 800 缓存按缓存价。
    test "缓存 token 不重复计费" {
        const price = ModelPrice{ .input = 15.0, .output = 60.0, .cache = 3.0, .group_multiplier = 1.0 };
        const openai_shape = TokenCounts{ .prompt = 1000, .cached = 800, .prompt_includes_cache = true };
        const claude_shape = TokenCounts{ .prompt = 200, .cached = 800, .prompt_includes_cache = false };
        // 200 * $15/M + 800 * $3/M = $0.0054 → 2_700 单位。
        try std_ct.testing.expectEqual(@as(i64, 2_700), metering.pricing.priceOf(openai_shape, &price, 1.0));
        try std_ct.testing.expectEqual(@as(i64, 2_700), metering.pricing.priceOf(claude_shape, &price, 1.0));
    }

    // 畸形厂商负载（cached > prompt）必须把可计费输入夹在零，而不是回绕。
    test "缓存超过 `prompt` 时输入计费饱和为零" {
        const price = ModelPrice{ .input = 15.0, .output = 60.0, .cache = 3.0, .group_multiplier = 1.0 };
        const counts = TokenCounts{ .prompt = 10, .cached = 800, .prompt_includes_cache = true };
        // 输入侧夹到 0；只剩缓存费用：800 * $3/M = $0.0024 → 1_200 单位。
        try std_ct.testing.expectEqual(@as(i64, 1_200), metering.pricing.priceOf(counts, &price, 1.0));
    }

    // 边界：Rust 的 `as i64` 对超范围浮点**饱和**、对 NaN 给 0；Zig 的显式分支必须
    // 复现同一语义（价格/组倍率是配置输入，可能被写成极端值）。
    test "价格转换的饱和行为与 Rust `as i64` 一致" {
        const price = ModelPrice{
            .input = std_ct.math.floatMax(f64),
            .output = 0.0,
            .cache = 0.0,
            .group_multiplier = 1.0,
        };
        const counts = TokenCounts{ .prompt = std_ct.math.maxInt(u64) };
        // 输入成本溢出到 +inf → 饱和到 i64 上界。
        try std_ct.testing.expectEqual(std_ct.math.maxInt(i64), metering.pricing.priceOf(counts, &price, 1.0));
        // NaN 组倍率 → NaN → Rust 的 `NaN as i64` = 0。
        try std_ct.testing.expectEqual(@as(i64, 0), metering.pricing.priceOf(counts, &price, std_ct.math.nan(f64)));
    }
};
test {
    std.testing.refAllDecls(test_metering_tests_pricing);
}
