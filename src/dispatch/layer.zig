//! 分层策略将目录标签转为调度词汇，并统一上下文容量与优先顺序的计算。
//! core 只保存共享记录，选择器和层边界的业务规则均由 dispatch 拥有。

const std = @import("std");
const gateway_core = @import("gateway_core");
const SelectorKind = @import("selector.zig").SelectorKind;

/// 未知标签使目录装载失败，避免拼写错误退回其他调度规则。
pub const ParseError = error{ InvalidLayerStrategy, InvalidSelectorKind };

/// 别名层边界的选择方式。旧目录继续读取渠道级优先级。
pub const LayerStrategy = enum {
    legacy,
    priority,
    context,

    /// 缺省标签沿用旧目录规则，未知标签返回 null。
    pub fn fromWire(text: []const u8) ?LayerStrategy {
        if (text.len == 0) return .legacy;

        return std.meta.stringToEnum(LayerStrategy, text);
    }
};

/// 记录标签在 dispatch 边界转换一次，之后按强类型分支执行。
pub const RoutePolicy = struct {
    strategy: LayerStrategy,
    selector: ?SelectorKind,

    /// 解析单元的策略标签。未知标签返回具名错误。
    pub fn fromUnit(unit: *const gateway_core.RouteUnitRecord) ParseError!RoutePolicy {
        return .{
            .strategy = LayerStrategy.fromWire(unit.layer_strategy) orelse return error.InvalidLayerStrategy,
            .selector = if (unit.selector) |text|
                SelectorKind.fromWire(text) orelse return error.InvalidSelectorKind
            else
                null,
        };
    }

    /// 只有 context 策略拥有层容量，零值保持无限制语义。
    pub fn contextWindow(self: RoutePolicy, unit: *const gateway_core.RouteUnitRecord) u64 {
        return if (self.strategy == .context) unit.context_window else 0;
    }

    /// 把三种层规则映射到同一排序空间，数值越大越先选择。
    pub fn priority(self: RoutePolicy, unit: *const gateway_core.RouteUnitRecord, channel: *const gateway_core.ChannelRecord) i64 {
        return switch (self.strategy) {
            .legacy => channel.settings.priority,
            .priority => unit.priority,
            .context => if (unit.context_window == 0)
                std.math.minInt(i64)
            else
                -@as(i64, @intCast(@min(unit.context_window, std.math.maxInt(i64)))),
        };
    }
};

/// 在发布快照前校验全部路由单元，失败时保留正在服务的旧目录。
pub fn validateUnits(units: []const gateway_core.RouteUnitRecord) ParseError!void {
    for (units) |*unit| _ = try RoutePolicy.fromUnit(unit);
}

test "空标签保留旧目录语义，未知层和选择器标签被拒绝" {
    try std.testing.expectEqual(LayerStrategy.legacy, LayerStrategy.fromWire("").?);
    try std.testing.expectEqual(LayerStrategy.priority, LayerStrategy.fromWire("priority").?);
    try std.testing.expectEqual(LayerStrategy.context, LayerStrategy.fromWire("context").?);
    try std.testing.expectEqual(@as(?LayerStrategy, null), LayerStrategy.fromWire("unknown"));

    var unit: gateway_core.RouteUnitRecord = .{
        .meta = .{ .key = "unit", .schema_version = 4, .logical_version = 0, .origin = "test", .updated_at = .epoch },
        .group = "baseline",
        .public_model = "model",
        .channel_key = "channel",
        .key_index = 0,
        .upstream_model = "upstream",
        .weight = 1,
        .status = 1,
    };

    unit.layer_strategy = "unknown";
    try std.testing.expectError(error.InvalidLayerStrategy, RoutePolicy.fromUnit(&unit));

    unit.layer_strategy = "priority";
    unit.selector = "unknown";
    try std.testing.expectError(error.InvalidSelectorKind, RoutePolicy.fromUnit(&unit));
}
