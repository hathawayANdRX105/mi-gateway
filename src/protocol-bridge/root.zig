//! `gateway_protocol_bridge` —— 数据面协议适配层。
//!
//! 厂商协议兼容性的集中住所，对应 new-api 的 `relay/channel/*/adaptor.go`。
//!
//! ## 架构：单格式双向编解码器，恰好两跳
//!
//! 每种协议只实现**一个** [`FormatCodec`]（本格式 ↔ IR，双向）；跨格式转换永远是两跳
//! `src.decode → IR → dst.encode`。N 种格式只需 N 个编解码器，而不是 N×(N-1) 个定向
//! 转换器；增加一种格式 = 增加一个文件。
//!
//! 流式响应由每条流一个 [`StreamEncoder`] 编码（`*self` 持有块边界与累积的工具片段
//! 状态），而解码侧 [`FormatCodec.decodeEvent`] 保持无状态 —— Claude 的
//! `input_json_delta` → `OpenAI` 的 `tool_calls[].arguments` 是逐事件 1:1 映射；真正需要
//! 跨事件状态的是编码侧。
//!
//! ## 职责
//!
//! - [`ir`] —— 提供方无关的中间表示（请求 / 响应 / 流事件），带未知字段逃生舱
//! - [`format_codec`] —— [`FormatCodec`] / [`StreamEncoder`] 接口与
//!   [`FormatRegistry`] 中的两跳派发
//! - [`openai`] / [`claude`] / [`gemini`] / [`responses`] —— 四种格式的单格式编解码器
//! - [`adapter`] —— 共享词汇：[`Protocol`] 格式标识与 [`AdapterError`]
//! - [`sse`] —— SSE 帧扫描（字节精确透传 + 事件边界 + 转换消费方用的完整帧）
//! - [`error_mapping`] —— `gateway_core.NormalizedError` → 各协议错误形状
//! - [`stage`] —— 流水线第 4 阶段：错误映射，并把 forward 准备好的响应打包成 HTTP 响应
//!
//! ## 与其他模块的边界
//!
//! | 模块 | 角色 |
//! |-------|------|
//! | `gateway_forward` | IO 编排 + 双向转换循环（请求与响应方向必须共用同一编解码器） |
//! | `gateway_protocol_bridge` | 转换规则本身（纯函数，无 IO） |
//! | `gateway_core.NormalizedError` | 单一跨模块错误协议 |

const std = @import("std");

pub const adapter = @import("adapter.zig");
pub const claude = @import("claude.zig");
pub const codec_kit = @import("codec_kit.zig");
pub const error_mapping = @import("error_mapping.zig");
pub const format_codec = @import("format_codec.zig");
pub const gemini = @import("gemini.zig");
pub const ir = @import("ir.zig");
pub const openai = @import("openai.zig");
pub const responses = @import("responses.zig");
pub const responses_items = @import("responses_items.zig");
pub const responses_stream = @import("responses_stream.zig");
pub const sse = @import("sse.zig");
pub const stage = @import("stage.zig");

pub const AdapterError = adapter.AdapterError;
pub const Protocol = adapter.Protocol;
pub const mapStageErrorToResponse = error_mapping.mapStageErrorToResponse;
pub const FormatCodec = format_codec.FormatCodec;
pub const FormatRegistry = format_codec.FormatRegistry;
pub const StreamEncoder = format_codec.StreamEncoder;
pub const ContentBlock = ir.ContentBlock;
pub const LlmRequest = ir.LlmRequest;
pub const LlmResponse = ir.LlmResponse;
pub const Message = ir.Message;
pub const Role = ir.Role;
pub const SamplingParams = ir.SamplingParams;
pub const StopReason = ir.StopReason;
pub const StreamEvent = ir.StreamEvent;
pub const TextBlock = ir.TextBlock;
pub const ToolChoice = ir.ToolChoice;
pub const ToolDef = ir.ToolDef;
pub const Usage = ir.Usage;
pub const ProtocolBridgeStage = stage.ProtocolBridgeStage;

// ============================================================================
// 测试与实现同文件：各功能文件的 `test_*` 容器在此统一引用，文件内不再各自声明 test 块。
// ============================================================================

test {
    std.testing.refAllDecls(@This());

    // 就地测试容器（嵌套 struct 内的 test 声明只有引用容器才会运行）：
    std.testing.refAllDecls(claude.test_protocol_bridge_tests_claude);
    std.testing.refAllDecls(error_mapping.test_protocol_bridge_tests_error_mapping);
    std.testing.refAllDecls(format_codec.test_protocol_bridge_tests_format_codec);
    std.testing.refAllDecls(format_codec.test_protocol_bridge_tests_registry_defaults);
    std.testing.refAllDecls(gemini.test_protocol_bridge_tests_gemini);
    std.testing.refAllDecls(ir.test_protocol_bridge_tests_ir);
    std.testing.refAllDecls(openai.test_protocol_bridge_tests_openai);
    std.testing.refAllDecls(responses.test_protocol_bridge_tests_responses);
    std.testing.refAllDecls(sse.test_protocol_bridge_tests_sse_scanner);
}
