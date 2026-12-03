//! 响应流持有的预扣守卫。正常 EOF 与客户端提前断开都走同一条 `deinit`
//! 路径，因此退款恰好一次。

const std = @import("std");
const gateway_core = @import("gateway_core");
const ctx_mod = @import("ctx.zig");

const Allocator = std.mem.Allocator;

pub const HeldBodyStream = struct {
    inner: ctx_mod.ByteStream,
    hold: gateway_core.Hold,
    ledger: ?gateway_core.Ledger,
    allocator: Allocator,
    deinitialized: bool = false,

    pub fn create(
        allocator: Allocator,
        inner: ctx_mod.ByteStream,
        hold: gateway_core.Hold,
        ledger: ?gateway_core.Ledger,
    ) Allocator.Error!*HeldBodyStream {
        const state = try allocator.create(HeldBodyStream);
        state.* = .{
            .inner = inner,
            .hold = hold,
            .ledger = ledger,
            .allocator = allocator,
        };
        return state;
    }

    pub fn stream(self: *HeldBodyStream) ctx_mod.ByteStream {
        return ctx_mod.ByteStream.from(HeldBodyStream, self);
    }

    pub fn next(self: *HeldBodyStream) anyerror!?[]const u8 {
        if (self.deinitialized) return null;
        return self.inner.next();
    }

    pub fn deinit(self: *HeldBodyStream) void {
        if (self.deinitialized) return;
        self.deinitialized = true;
        if (self.ledger) |ledger| ledger.release(&self.hold);
        self.hold.deinit(self.allocator);
        self.inner.deinit();
    }
};
