//! `gateway-pipeline` —— gate、dispatch、forward 与 protocol-bridge 共享的编排核心。
//! 它从不导入具体的阶段模块。

const std = @import("std");
const gateway_core = @import("gateway_core");

pub const ctx = @import("ctx.zig");
pub const pipeline = @import("pipeline.zig");
pub const router = @import("router.zig");
pub const stage = @import("stage.zig");

pub const BodyReader = ctx.BodyReader;
pub const BodySource = ctx.BodySource;
pub const DropGuard = ctx.DropGuard;
pub const DropGuards = ctx.DropGuards;
pub const PipeStream = ctx.PipeStream;
pub const ByteStream = ctx.ByteStream;
pub const Body = ctx.Body;
pub const Header = ctx.Header;
pub const Response = ctx.Response;
pub const RequestCtx = ctx.RequestCtx;
pub const RequestMeta = ctx.RequestMeta;
pub const RouteAttribution = ctx.RouteAttribution;
pub const SelectedRoute = ctx.SelectedRoute;
pub const StreamedAccum = ctx.StreamedAccum;
pub const UpstreamResponse = ctx.UpstreamResponse;
pub const TokenInfo = ctx.TokenInfo;
pub const TrustedProxies = ctx.TrustedProxies;

pub const ProtocolKind = gateway_core.ProtocolKind;
pub const Pipeline = pipeline.Pipeline;
pub const PipelineRunOutcome = pipeline.PipelineRunOutcome;
pub const Router = router.Router;
pub const buildRouter = router.buildRouter;
pub const dataPlaneGuard = router.dataPlaneGuard;
pub const errorToResponse = router.errorToResponse;

pub const Stage = stage.Stage;
pub const StageOutcome = stage.StageOutcome;
pub const StageError = stage.StageError;
pub const StageRunOutcome = stage.StageRunOutcome;
pub const UpstreamError = stage.UpstreamError;

test {
    std.testing.refAllDecls(@This());

    // 就地测试容器（嵌套 struct 内的 test 声明只有引用容器才会运行）：
    std.testing.refAllDecls(ctx.test_pipeline_tests_pipeline);
    std.testing.refAllDecls(pipeline.test_pipeline_tests_pipeline);
    std.testing.refAllDecls(router.test_gate_tests_gate);
    std.testing.refAllDecls(router.test_pipeline_tests_pipeline);
}
