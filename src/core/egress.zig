//! 出站超时词汇，管理面与转发引擎共享。
//!
//! 转发引擎拥有执行器（池化客户端、代理租赁、流处理）。管理面拥有*参数*：从
//! options 表读出、写进 [`Timeouts`]、交给执行器。把类型放在这里，`api-gateway-state`
//! 才能在不依赖 `gateway-forward` 的前提下配置出站超时。

/// 超时配置（ms）。
///
/// 运行时来源：`first_byte_ms` 读 PG `options` 表的
/// `gateway.timeout.first_byte_ms`（缺行回退注册表默认 10s；本类型字段默认 30s
/// 只在调用方直接构造 `Timeouts{}` 时生效）；`stream_idle_ms` / `stream_max_ms`
/// 读 `gateway.timeout.stream_idle_ms` / `gateway.timeout.stream_max_ms`（注册表
/// 默认 300s / 1800s；键缺失时应用）；`connect_ms` / `total_ms` 没有配置键，用本
/// 类型默认的 5s / 300s。
pub const Timeouts = struct {
    connect_ms: u64 = 5_000,
    first_byte_ms: u64 = 30_000,
    total_ms: u64 = 300_000,
    /// 上游流在首字节之后、两个 chunk 之间允许的最大静默（ms）。默认 300s：
    /// 推理模型（o 系列 / Claude extended thinking）合法地可以静默两分钟以上，
    /// 更低的默认会杀掉有效流。
    stream_idle_ms: u64 = 300_000,
    /// 流式响应自提交起总时长的硬上限（ms），防止上游涓流无限占住
    /// permit/token。默认 30 分钟。
    stream_max_ms: u64 = 1_800_000,

    pub const initial: Timeouts = .{};
};

test "超时默认值与文档一致" {
    const t = Timeouts.initial;
    try @import("std").testing.expectEqual(@as(u64, 5_000), t.connect_ms);
    try @import("std").testing.expectEqual(@as(u64, 30_000), t.first_byte_ms);
    try @import("std").testing.expectEqual(@as(u64, 300_000), t.total_ms);
    try @import("std").testing.expectEqual(@as(u64, 300_000), t.stream_idle_ms);
    try @import("std").testing.expectEqual(@as(u64, 1_800_000), t.stream_max_ms);
}
