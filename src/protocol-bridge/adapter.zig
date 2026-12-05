//! `adapter` —— 协议转换的共享词汇：格式标识与错误类型。
//!
//! 转换逻辑本身不在本模块：每格式的双向编解码器位于 [`format_codec`] 的
//! `FormatCodec` 之后（`openai` / `claude` / `gemini` / `responses` 四个实现），
//! 注册与两跳派发在 `FormatRegistry` 中。
//!
//! 这里只保留每个编解码器都必须引用的两样东西 —— [`Protocol`] 与
//! [`AdapterError`] —— 从而与任何具体编解码器解耦。
//!
//! [`format_codec`]: format_codec.zig

const std = @import("std");
const gateway_pipeline = @import("gateway_pipeline");

const Kind = gateway_pipeline.ProtocolKind;

/// core 的入站协议标签（值域与 `ProtocolKind` 一一对应）。
///
/// 这两个常量直接引用共享面的枚举标签：桥接层不复制字符串，也不做名字匹配，
/// 编译期即可保证两个值域同步。
pub const kind_chat: Kind = .openai;
pub const kind_resp: Kind = .openai_responses;

/// 协议族 —— 值域对应契约 `ChannelRecord.provider_type`。
///
/// 它同时充当 “入站格式”（客户端说的协议，由请求路径决定）与 “上游格式”（由渠道的
/// `provider_type` 决定）；两个方向共用这一个枚举。
pub const Protocol = enum {
    /// `OpenAI` Chat Completions（`/v1/chat/completions`）。
    openai,
    /// `OpenAI` Responses API（`/v1/responses`）—— 与 Chat Completions 同名但形状不同。
    openai_responses,
    /// Anthropic Messages（`/v1/messages`）。
    anthropic,
    /// Gemini `generateContent`（`/v1beta/...:generateContent`）。
    gemini,
    /// 其他厂商：不转换，字节原样透传。
    passthrough,

    /// 入站协议决策（pipeline 侧）→ 本 crate 的格式标识。
    ///
    /// 两个值域一一对应但属于不同模块：`ProtocolKind` 是共享面的入站契约（住在
    /// `gateway_core`，由 pipeline facade 重导出、在阶段之间传递），而 `Protocol`
    /// 只服务协议转换。转换集中在这里，避免每个调用点各写一份 match。
    pub fn fromKind(kind: Kind) Protocol {
        if (kind == kind_chat) return .openai;
        if (kind == kind_resp) return .openai_responses;
        if (kind == .anthropic) return .anthropic;
        return .gemini;
    }

    /// 渠道 `provider_type` → 上游格式。未知值按透传处理（零转换最安全）。
    pub fn fromProviderType(provider_type: []const u8) Protocol {
        if (std.mem.eql(u8, provider_type, "claude") or
            std.mem.eql(u8, provider_type, "anthropic")) return .anthropic;
        if (std.mem.eql(u8, provider_type, "gemini") or
            std.mem.eql(u8, provider_type, "google")) return .gemini;
        if (std.mem.eql(u8, provider_type, "openai-resp") or
            std.mem.eql(u8, provider_type, "openai-responses") or
            std.mem.eql(u8, provider_type, "responses")) return .openai_responses;
        if (std.mem.eql(u8, provider_type, "openai") or provider_type.len == 0) return .openai;
        return .passthrough;
    }

    /// 稳定的短标签（测试与诊断用；Rust 侧为 `Debug` 名的小写形式）。
    pub fn tag(self: Protocol) []const u8 {
        return switch (self) {
            .openai => "openai",
            .openai_responses => "openai_resp",
            .anthropic => "claude",
            .gemini => "gemini",
            .passthrough => "passthrough",
        };
    }
};

/// 协议转换错误。
///
/// Rust 侧 `NotRegistered { from, to }` 携带两个格式值；Zig 错误集不能携带载荷，
/// 调用点本来就知道自己请求的方向，因此这里只保留类别，由调用方在错误路径上补齐
/// 方向信息。
pub const AdapterError = error{
    /// 没有为请求的方向注册编解码器（源或目标缺失）。
    NotRegistered,
    /// 编码失败（无法把 IR 渲染成目标格式）。
    EncodeFailed,
    /// 解码失败（无法解析源格式的字节）。
    DecodeFailed,
    /// 不支持的转换方向。
    Unsupported,
};

test "协议映射流水线种类与提供方类型" {
    try std.testing.expectEqual(Protocol.openai, Protocol.fromKind(kind_chat));
    try std.testing.expectEqual(Protocol.openai_responses, Protocol.fromKind(kind_resp));
    try std.testing.expectEqual(Protocol.anthropic, Protocol.fromKind(.anthropic));
    try std.testing.expectEqual(Protocol.gemini, Protocol.fromKind(.gemini));

    // 两个值域大小一致，且映射是双射（无遗漏、无重复）。
    try std.testing.expectEqual(@typeInfo(Kind).@"enum".field_names.len, @typeInfo(Protocol).@"enum".field_names.len - 1);
    var seen: u8 = 0;
    inline for (@typeInfo(Kind).@"enum".field_values) |value| {
        const protocol = Protocol.fromKind(@fromBackingInt(value));
        try std.testing.expect(protocol != .passthrough);
        seen |= @as(u8, 1) << @intCast(@backingInt(protocol));
    }
    try std.testing.expectEqual(@as(u8, 0b1111), seen);

    try std.testing.expectEqual(Protocol.anthropic, Protocol.fromProviderType("anthropic"));
    try std.testing.expectEqual(Protocol.gemini, Protocol.fromProviderType("google"));
    try std.testing.expectEqual(Protocol.openai_responses, Protocol.fromProviderType("openai-responses"));
    try std.testing.expectEqual(Protocol.openai, Protocol.fromProviderType(""));
    try std.testing.expectEqual(Protocol.passthrough, Protocol.fromProviderType("vertex"));
}
