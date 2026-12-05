//! `gateway-pipeline` —— gate、dispatch、forward 与 protocol_bridge 共享的编排核心。
//! 它从不导入具体的阶段 crate。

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
}
