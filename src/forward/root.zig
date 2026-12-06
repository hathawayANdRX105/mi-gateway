//! `gateway-forward` —— 上游 I/O 编排、协议转发、重试、流式处理与结算。
//!
//! 各模块按原有文件边界加入；请求路径上的行为不会迁入 `protocol-bridge`。
//!
//! ## 功能状态
//!
//! 已实现：请求准备、上游状态分类、直连 Egress、单次转发管线、
//! ForwardStage 编排（`stage`）、单次尝试状态（`stage_attempt`）、
//! 同协议 SSE 透传与流生命周期（`stage_stream`）。
//!
//! 尚未实现或接线：代理 Egress、计费结算、响应缓存、词过滤、
//! 跨协议 SSE 转换、HTTP/2 流式出口与流式韧性窗口。

const std = @import("std");

pub const adapter = @import("adapter.zig");
pub const egress = @import("egress.zig");
pub const pipeline = @import("pipeline.zig");
pub const status = @import("status.zig");
pub const stage = @import("stage.zig");
pub const stream = @import("stream.zig");
pub const stream_resilience = @import("stream_resilience.zig");

pub const PreparedRequest = adapter.PreparedRequest;
pub const Egress = egress.Egress;
pub const DirectEgress = egress.DirectEgress;
pub const ForwardedResponse = egress.ForwardedResponse;
pub const ForwardStage = stage.ForwardStage;
pub const prepare = adapter.prepare;
pub const extraHeadersFromSettings = adapter.extraHeadersFromSettings;
pub const sanitizeClientHeaders = adapter.sanitizeClientHeaders;

pub const classifyUpstreamFailure = status.classifyUpstreamFailure;
pub const parseRetryAfterMs = status.parseRetryAfterMs;

pub const SseContext = stream.SseContext;
pub const PipedChunk = stream.PipedChunk;
pub const pipeChunk = stream.pipeChunk;
pub const FinishOutcome = stream.FinishOutcome;

pub const StreamResilience = stream_resilience.StreamResilience;
pub const StreamPhase = stream_resilience.StreamPhase;
pub const ResilientChunk = stream_resilience.ResilientChunk;
pub const hasCompletionEvidence = stream_resilience.hasCompletionEvidence;

test {
    std.testing.refAllDecls(@This());

    // 就地测试容器（嵌套 struct 内的 test 声明只有引用容器才会运行）：
    std.testing.refAllDecls(adapter.test_forward_tests_forward);
    std.testing.refAllDecls(pipeline.test_forward_tests_pipeline);
    std.testing.refAllDecls(status.test_forward_tests_classify_status);
    std.testing.refAllDecls(stream_resilience.test_forward_tests_stream_resilience);
}
