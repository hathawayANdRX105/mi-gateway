//! # metering —— 计量（在热路径之外）
//!
//! 三个子职责，都基于一条原则：**转发路径只做本地内存操作**。
//!
//! ```text
//! ① prehold  预扣（ledger）    准入后，在本地余额里预留估算成本
//! ② scan     流扫描（scanner）  在 SSE 管道旁捕获 usage/计数
//! ③ settle   结算（settle）     请求结束 → 退差额（内存）+ UsageEvent → WAL
//! ```
//!
//! 计价住在 [`pricing`]；上游 usage 缺失时的估算住在 [`estimate`]。
//!
//! 应用侧与本引擎交换的两样东西 —— [`SettleSink`] 投递通道与 [`pricing.PriceTable`]
//! 端口 —— 声明在 `gateway_core.metering` 并在此重导出，因此计费域实现它们时不必
//! 依赖本引擎。向 center 的 WAL 推送由 service/sync 驱动；本模块只“产出正确的事件”。
//!
//! 崩溃语义（明确的取舍）：预扣只活在内存里，崩溃即丢失 —— 可接受，因为
//! `UsageEvent`（WAL）是权威计费来源；账面余额是 center 收敛后的 `used_quota`。

const std = @import("std");

pub const calibration = @import("calibration.zig");
pub const estimate = @import("estimate.zig");
pub const ledger = @import("ledger.zig");
pub const pricing = @import("pricing.zig");
pub const scanner = @import("scanner.zig");
pub const settle = @import("settle.zig");
pub const usage = @import("usage.zig");

const gateway_core = @import("gateway_core");

pub const SettleSink = gateway_core.metering.SettleSink;
pub const Hold = ledger.Hold;
pub const Ledger = ledger.Ledger;
pub const StreamScanner = scanner.StreamScanner;
pub const settleEvent = settle.settleEvent;
pub const extractFinishReason = usage.extractFinishReason;
pub const extractUsage = usage.extractUsage;

test {
    std.testing.refAllDecls(@This());

    // 就地测试容器（嵌套 struct 内的 test 声明只有引用容器才会运行）：
    std.testing.refAllDecls(calibration.test_metering_tests_calibration);
    std.testing.refAllDecls(estimate.test_metering_tests_estimate);
    std.testing.refAllDecls(ledger.test_metering_tests_ledger);
    std.testing.refAllDecls(pricing.test_metering_tests_pricing);
    std.testing.refAllDecls(scanner.test_metering_tests_stream_scanner);
    std.testing.refAllDecls(settle.test_metering_tests_settle_group);
    std.testing.refAllDecls(usage.test_metering_tests_settle_group);
    std.testing.refAllDecls(usage.test_metering_tests_usage_shapes);
}
