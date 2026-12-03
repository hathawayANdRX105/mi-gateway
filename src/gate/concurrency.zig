//! `concurrency` — 闸门 7：派发后的并发槽（每通道一个信号量）。
//!
//! 与其他闸门不同，它在派发之后运行（需要先选出通道才能取槽），因此必须挂在
//! 流水线的派发阶段之后。
//!
//! 索引是 `ChannelRecord.meta.key`（即 `RouteUnitRecord.channel_key`）——目录快照
//! 暴露的通道级键；通道没有数字 id。
//!
//! ## 许可生命周期（RAII）
//!
//! [`handle`] 同步取槽：成功 → 许可直接挂到 `RequestCtx.drop_guards`，随 ctx 析构
//! 归还槽位（流式响应在流建立时 ctx 就已析构，所以槽在那时归还 —— 见 `DropGuards`
//! 的说明）。没有中间 `hold_id` 记账，因此没有“丢掉句柄导致槽泄漏”的路径。通道满
//! 时 stage 立即返回 `StageError.RateLimited`（映射 429），**从不阻塞或排队**。
//!
//! 未注册通道**不受并发限制**：直接 `Continue` 通过（每通道一次 warn）。闸门绝不
//! `or_insert_with(Semaphore::new(0))` —— 零容量信号量会让第一个请求永久死锁。

const std = @import("std");
const Allocator = std.mem.Allocator;

const gateway_core = @import("gateway_core");
const gateway_pipeline = @import("gateway_pipeline");

/// 一个通道的并发槽（Rust `Semaphore` 的对应物）。
const Slot = struct {
    allocator: Allocator,
    lock: gateway_core.gate.SpinLock = .{},
    capacity: u32,
    used: u32 = 0,
    /// 引用计数：表项 1 个 + 每个在飞许可 1 个。归零时槽自行释放，
    /// 因此注销通道不会让在飞许可踩到已释放的槽。
    refs: u32 = 1,

    fn tryAcquire(self: *Slot) bool {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.used >= self.capacity) return false;
        self.used += 1;
        self.refs += 1;
        return true;
    }

    fn release(self: *Slot) void {
        self.lock.lock();
        std.debug.assert(self.used > 0);
        self.used -= 1;
        std.debug.assert(self.refs > 0);
        self.refs -= 1;
        const dead = self.refs == 0;
        self.lock.unlock();
        if (dead) self.allocator.destroy(self);
    }

    /// 放弃一个非许可引用（表项被移除，或状态整体析构）。
    fn detach(self: *Slot) void {
        self.lock.lock();
        std.debug.assert(self.refs > 0);
        self.refs -= 1;
        const dead = self.refs == 0;
        self.lock.unlock();
        if (dead) self.allocator.destroy(self);
    }

    fn available(self: *Slot) usize {
        self.lock.lock();
        defer self.lock.unlock();
        // 饱和相减：热重载把容量调小到低于在飞数量时，不能下溢 panic。
        return if (self.capacity > self.used) self.capacity - self.used else 0;
    }

    /// 调整容量。缩容到低于在飞数量是允许的：已有许可继续有效，新请求
    /// 等到 `used` 回落到 `capacity` 以下才会被放行。
    fn setCapacity(self: *Slot, capacity: u32) void {
        self.lock.lock();
        defer self.lock.unlock();
        self.capacity = capacity;
    }
};

/// 已取得的并发许可。转发阶段可在失败尝试结束时归还，也可把许可
/// 移交给响应流；`Slot` 的引用计数保证热重载注销不会让在飞许可失效。
pub const Permit = struct {
    slot: *Slot,

    pub fn release(self: *Permit) void {
        self.slot.release();
    }
};

fn releaseSlot(context: *anyopaque) void {
    const slot: *Slot = @ptrCast(@alignCast(context));
    slot.release();
}

/// 跨请求共享的并发槽状态。
pub const ConcurrencyState = struct {
    allocator: Allocator,
    lock: gateway_core.gate.SpinLock = .{},
    /// `channel_key` → 槽
    semaphores: std.StringHashMapUnmanaged(*Slot) = .empty,
    /// 全局并发槽：所有通道共享。null = 未设上限。
    global: ?*Slot = null,

    pub fn init(allocator: Allocator) ConcurrencyState {
        return .{ .allocator = allocator };
    }

    /// 析构整个状态。调用方必须保证已停止请求线程：仍在飞但未归还的许可
    /// 会持有已释放的槽，这是关闭顺序错误，不是这里的责任。
    pub fn deinit(self: *ConcurrencyState) void {
        var iterator = self.semaphores.iterator();
        while (iterator.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.destroy(entry.value_ptr.*);
        }
        self.semaphores.deinit(self.allocator);
        self.semaphores = .empty;
        if (self.global) |slot| {
            self.allocator.destroy(slot);
            self.global = null;
        }
    }

    /// 设置全局并发上限；`0` 表示取消全局限制。
    ///
    /// 调整容量不会影响已发出的许可，只改变后续 `tryAcquireGlobal` 的结果。
    pub fn setGlobalCapacity(self: *ConcurrencyState, capacity: u32) Allocator.Error!void {
        self.lock.lock();
        defer self.lock.unlock();
        if (capacity == 0) {
            if (self.global) |slot| {
                self.global = null;
                slot.detach();
            }
            return;
        }
        if (self.global) |slot| {
            slot.setCapacity(capacity);
            return;
        }
        const slot = try self.allocator.create(Slot);
        errdefer self.allocator.destroy(slot);
        slot.* = .{ .allocator = self.allocator, .capacity = capacity };
        self.global = slot;
    }

    /// 全局槽当前可用数；未设上限返回 null。
    pub fn availableGlobalPermits(self: *ConcurrencyState) ?usize {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.global) |slot| return slot.available();
        return null;
    }

    /// 尝试取一个全局槽。语义与 [`tryAcquire`] 相同，未设上限返回 null。
    pub fn tryAcquireGlobal(self: *ConcurrencyState) ?AcquireOutcome {
        self.lock.lock();
        defer self.lock.unlock();
        const slot = self.global orelse return null;
        return if (slot.tryAcquire()) .{ .acquired = .{ .slot = slot } } else .saturated;
    }

    /// 注册一个通道的并发上限。
    ///
    /// 已注册的通道只更新容量，保留现有槽与在飞许可；缩容到低于在飞数量是
    /// 允许的，此时新请求要等在飞数量回落。热重载因此不需要重建数据面。
    pub fn registerChannel(self: *ConcurrencyState, channel_key: []const u8, max_concurrency: u32) Allocator.Error!void {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.semaphores.getPtr(channel_key)) |slot| {
            // `getPtr` 返回 `*V`，而 V 本身是 `*Slot`，故这里是 `**Slot`。
            slot.*.setCapacity(max_concurrency);
            return;
        }

        const owned_key = try self.allocator.dupe(u8, channel_key);
        errdefer self.allocator.free(owned_key);
        const slot = try self.allocator.create(Slot);
        errdefer self.allocator.destroy(slot);
        slot.* = .{ .allocator = self.allocator, .capacity = max_concurrency };
        try self.semaphores.put(self.allocator, owned_key, slot);
    }

    /// 注销通道槽。仍在飞中的许可继续有效（槽按引用计数存活，最后一个
    /// 许可归还时才释放），因此热重载删除通道不会造成 UAF。
    pub fn unregisterChannel(self: *ConcurrencyState, channel_key: []const u8) void {
        self.lock.lock();
        if (self.semaphores.fetchRemove(channel_key)) |removed| {
            self.allocator.free(removed.key);
            removed.value.detach();
        }
        self.lock.unlock();
    }

    /// 通道当前可用槽数；未注册通道返回 null，与“已注册但已满”的 `0` 明确区分。
    pub fn availablePermits(self: *ConcurrencyState, channel_key: []const u8) ?usize {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.semaphores.get(channel_key)) |slot| return slot.available();
        return null;
    }

    /// 通道是否已注册并发上限。
    pub fn hasChannel(self: *ConcurrencyState, channel_key: []const u8) bool {
        self.lock.lock();
        defer self.lock.unlock();
        return self.semaphores.contains(channel_key);
    }

    /// 尝试取一个通道槽。
    ///
    /// - null = 通道没有注册并发上限，视为无限；
    /// - `.saturated` = 已注册但已满，调用方应按 `rate_limited` 拒绝；
    /// - `.acquired` = 拿到槽，归还时调用 `permit.release()`（或挂 RAII guard）。
    pub fn tryAcquire(self: *ConcurrencyState, channel_key: []const u8) ?AcquireOutcome {
        self.lock.lock();
        defer self.lock.unlock();
        const slot = self.semaphores.get(channel_key) orelse return null;
        return if (slot.tryAcquire()) .{ .acquired = .{ .slot = slot } } else .saturated;
    }
};

pub const AcquireOutcome = union(enum) {
    acquired: Permit,
    saturated,
};

pub const ConcurrencyGate = struct {
    state: *ConcurrencyState,
    warn_lock: gateway_core.gate.SpinLock = .{},
    /// 未注册通道的 warn 去重标记：每通道一次，避免每请求刷屏。
    warned_unregistered: std.StringHashMapUnmanaged(void) = .empty,
    /// 饱和通道的 warn 去重标记：通道持续顶到并发上限时每通道一次。
    warned_saturated: std.StringHashMapUnmanaged(void) = .empty,

    pub fn init(state: *ConcurrencyState) ConcurrencyGate {
        return .{ .state = state };
    }

    pub fn deinit(self: *ConcurrencyGate) void {
        self.freeWarnSet(&self.warned_unregistered);
        self.freeWarnSet(&self.warned_saturated);
    }

    fn freeWarnSet(self: *ConcurrencyGate, set: *std.StringHashMapUnmanaged(void)) void {
        var iterator = set.iterator();
        while (iterator.next()) |entry| self.state.allocator.free(entry.key_ptr.*);
        set.deinit(self.state.allocator);
        set.* = .empty;
    }

    /// 注册 / 更新通道并发上限。
    pub fn registerChannel(self: *ConcurrencyGate, channel_key: []const u8, max_concurrency: u32) Allocator.Error!void {
        try self.state.registerChannel(channel_key, max_concurrency);
    }

    /// 当前可用槽数；未注册通道 → null，已注册但已满 → `0`。
    pub fn availablePermits(self: *ConcurrencyGate, channel_key: []const u8) ?usize {
        return self.state.availablePermits(channel_key);
    }

    pub fn name(self: *ConcurrencyGate) []const u8 {
        _ = self;
        return "concurrency";
    }

    pub fn handle(self: *ConcurrencyGate, request: *gateway_pipeline.RequestCtx) anyerror!gateway_pipeline.StageRunOutcome {
        // 1. 需要 SelectedRoute 才知道取哪个通道的槽。
        const route = request.route orelse return .{
            .failure = .{ .internal = "concurrency gate requires SelectedRoute" },
        };

        const channel_key = route.unit.channel_key;

        // 2. 全局并发上限先行：通道级判定失败时必须立刻归还全局槽，
        //    否则全局闸门会被错误路径永久占满。
        var global_permit: ?Permit = null;
        if (self.state.tryAcquireGlobal()) |outcome| switch (outcome) {
            .acquired => |permit| global_permit = permit,
            .saturated => return .{ .failure = .rate_limited },
        };

        // 3. 通道级并发上限：未注册通道视为无限（每通道一次 warn）。
        var channel_permit: ?Permit = null;
        if (self.state.tryAcquire(channel_key)) |outcome| {
            switch (outcome) {
                .acquired => |permit| channel_permit = permit,
                .saturated => {
                    if (global_permit) |*permit| permit.release();
                    self.warnOnce(
                        &self.warned_saturated,
                        channel_key,
                        "concurrency gate: channel saturated, request rate limited",
                    );
                    return .{ .failure = .rate_limited };
                },
            }
        } else {
            self.warnOnce(
                &self.warned_unregistered,
                channel_key,
                "concurrency gate: channel not registered, passing through unlimited",
            );
        }

        // 4. 许可作为 RAII guard 挂到 ctx，ctx 析构时归还；挂载中途失败则
        //    把所有已取得的许可原路归还。
        var appended: [2]*Slot = undefined;
        var appended_len: usize = 0;

        for ([_]?Permit{ global_permit, channel_permit }) |maybe_permit| {
            const permit = maybe_permit orelse continue;
            const slot = permit.slot;
            request.drop_guards.append(request.allocator, .{
                .context = slot,
                .deinit_fn = releaseSlot,
            }) catch |err| {
                slot.release();
                for (appended[0..appended_len]) |done| done.release();
                return err;
            };
            appended[appended_len] = slot;
            appended_len += 1;
        }

        return .{ .outcome = .proceed };
    }

    fn warnOnce(
        self: *ConcurrencyGate,
        set: *std.StringHashMapUnmanaged(void),
        channel_key: []const u8,
        message: []const u8,
    ) void {
        const allocator = self.state.allocator;
        self.warn_lock.lock();
        defer self.warn_lock.unlock();

        const owned = allocator.dupe(u8, channel_key) catch return;
        const gop = set.getOrPut(allocator, owned) catch {
            allocator.free(owned);
            return;
        };
        if (gop.found_existing) {
            allocator.free(owned);
            return;
        }
        std.log.scoped(.gateway_gate).warn("{s}: {s}", .{ channel_key, message });
    }
};

const __colocated_test_namespace = @This();

// ---- 同文件测试，来源于 gate/tests/gate.zig ----
const test_gate_tests_gate = struct {
    // `gateway_gate` 集成测试 —— 七个闸门 + 链顺序。
    //
    // （`tests/gate.rs` 的逐项平移。）

    const std_ct = @import("std");

    const gateway_core_ct = @import("gateway_core");

    const gateway_metering = @import("gateway_metering");

    const gateway_pipeline_ct = @import("gateway_pipeline");

    const records = gateway_core_ct.records;

    const gate = @import("root.zig");

    // ---------------------------------------------------------------------------
    // 辅助函数
    // ---------------------------------------------------------------------------

    fn meta(gpa: Allocator, key: []const u8) !records.SyncMeta {
        return .{
            .key = try gpa.dupe(u8, key),
            .schema_version = 1,
            .logical_version = 1,
            .origin = try gpa.dupe(u8, "test"),
            .updated_at = records.DateTime.fromUnixSeconds(0),
        };
    }

    fn userRecord(gpa: Allocator, key: []const u8, group: []const u8, enabled: bool) !records.UserRecord {
        return .{
            .meta = try meta(gpa, key),
            .username = try std_ct.fmt.allocPrint(gpa, "u-{s}", .{key}),
            .display_name = try std_ct.fmt.allocPrint(gpa, "User {s}", .{key}),
            .email = try std_ct.fmt.allocPrint(gpa, "{s}@test.io", .{key}),
            .quota = 100_000_000,
            .used_quota = 0,
            .request_count = 0,
            .group = try gpa.dupe(u8, group),
            .status = if (enabled) 1 else 2,
            .role = 1,
            .created_at = records.DateTime.fromUnixSeconds(0),
        };
    }

    fn tokenRecord(gpa: Allocator, key: []const u8, user_key: []const u8, group: ?[]const u8) !records.TokenRecord {
        return .{
            .meta = try meta(gpa, key),
            .user_key = try gpa.dupe(u8, user_key),
            .name = try std_ct.fmt.allocPrint(gpa, "tok-{s}", .{key}),
            .key_hash = try gpa.dupe(u8, "abcd"),
            .key_preview = try gpa.dupe(u8, "sk-ab****cd"),
            .group = if (group) |value| try gpa.dupe(u8, value) else null,
            .quota = 10_000_000,
            .unlimited_quota = false,
            .used_quota = 0,
            .expires_at = null,
            .status = 1,
        };
    }

    // 由 arena 拥有请求元数据（headers / body / 地址）。
    fn makeMeta(arena: Allocator, headers: []const gateway_pipeline_ct.Header, body: []const u8) !gateway_pipeline_ct.RequestMeta {
        const request = try gateway_pipeline_ct.RequestCtx.fromParts(
            arena,
            "POST",
            "/v1/chat/completions",
            headers,
            body,
            "10.0.0.5",
        );
        return request.request;
    }

    fn makeCtx(gpa: Allocator, request_meta: gateway_pipeline_ct.RequestMeta) gate.GateCtx {
        return gate.GateCtx.init(gpa, request_meta);
    }

    fn bearerHeader(arena: Allocator, key: []const u8) ![]const gateway_pipeline_ct.Header {
        const headers = try arena.alloc(gateway_pipeline_ct.Header, 1);
        headers[0] = .{
            .name = "authorization",
            .value = try std_ct.fmt.allocPrint(arena, "Bearer {s}", .{key}),
        };
        return headers;
    }

    fn singleHeader(arena: Allocator, name: []const u8, value: []const u8) ![]const gateway_pipeline_ct.Header {
        const headers = try arena.alloc(gateway_pipeline_ct.Header, 1);
        headers[0] = .{ .name = name, .value = value };
        return headers;
    }

    // 复刻 auth 闸门的 token 视图构造（测试需要独立于闸门内部助手）。
    fn tokenInfoFromEntry(gpa: Allocator, entry: gate.TokenEntry, hash: [32]u8) !gate.TokenInfo {
        const record = &entry.record;
        var token = gate.TokenInfo{
            .id = try gpa.dupe(u8, record.meta.key),
            .user_key = try gpa.dupe(u8, record.user_key),
            .user_id = 0,
            .id_hash = hash,
            .group = try gpa.dupe(u8, gate.snapshot.TokenView.group(record) orelse ""),
            .enabled = gate.snapshot.TokenView.isEnabled(record),
            .expires_at = gate.snapshot.TokenView.expiresAtUnix(record),
            .allowed_models = null,
            .auth_version = gate.snapshot.TokenView.authVersion(record),
        };
        errdefer token.deinit(gpa);
        if (entry.allowed_models) |allowed| token.allowed_models = try records.dupeList(gpa, allowed);
        return token;
    }

    fn ctxWithToken(
        gpa: Allocator,
        arena: Allocator,
        raw: []const u8,
        user_key: []const u8,
        snapshot: *gate.TokenSnapshot,
    ) !gate.GateCtx {
        const hash = gate.sha256(raw);
        const entry = snapshot.lookup(&hash) orelse return error.TokenMissing;
        var ctx = makeCtx(gpa, try makeMeta(arena, try bearerHeader(arena, raw), "{}"));
        ctx.raw_key = try gpa.dupe(u8, raw);
        ctx.user_key = try gpa.dupe(u8, user_key);
        ctx.token = try tokenInfoFromEntry(gpa, entry, hash);
        return ctx;
    }

    fn expectStageError(result: gateway_pipeline_ct.StageRunOutcome, comptime expected_tag: std_ct.meta.Tag(gateway_pipeline_ct.StageError)) !void {
        switch (result) {
            .failure => |stage_error| try std_ct.testing.expectEqual(expected_tag, std_ct.meta.activeTag(stage_error)),
            .outcome => return error.ExpectedStageError,
        }
    }

    fn freeResponse(gpa: Allocator, response: *gateway_pipeline_ct.Response) void {
        gpa.free(response.body.bytes);
        gpa.free(response.headers);
    }

    // ---------------------------------------------------------------------------
    // 7. concurrency —— RAII 槽：ctx 析构时归还 / 满槽 RateLimited / 未注册放行
    // ---------------------------------------------------------------------------

    // 构造带 `SelectedRoute` 的 `RequestCtx`（concurrency 是派发后闸门；handle 需要
    // ctx.route 才知道取哪个通道的槽）。
    fn ctxWithChannel(gpa: Allocator, channel_key: []const u8) !gateway_pipeline_ct.RequestCtx {
        var ctx = try gateway_pipeline_ct.RequestCtx.fromParts(
            gpa,
            "POST",
            "/v1/chat/completions",
            &.{},
            "{}",
            "10.0.0.5",
        );
        ctx.route = .{
            .unit = .{
                .meta = try meta(gpa, channel_key),
                .group = try gpa.dupe(u8, "default"),
                .public_model = try gpa.dupe(u8, "gpt-4o"),
                .channel_key = try gpa.dupe(u8, channel_key),
                .key_index = 0,
                .upstream_model = try gpa.dupe(u8, "gpt-4o"),
                .weight = 1,
                .status = 1,
            },
            .secret = try gpa.dupe(u8, "sk-upstream"),
            .base_url = try gpa.dupe(u8, "http://127.0.0.1:9999"),
            .upstream_model = try gpa.dupe(u8, "gpt-4o"),
            .provider_type = try gpa.dupe(u8, "openai"),
            .settings = .{},
        };
        return ctx;
    }

    test "ctx 析构时释放并发许可" {
        const gpa = std_ct.testing.allocator;
        var state = gate.ConcurrencyState.init(gpa);
        defer state.deinit();
        var concurrency_gate = gate.ConcurrencyGate.init(&state);
        defer concurrency_gate.deinit();

        // 槽以 channel_key（对齐 RouteUnitRecord.channel_key）为索引，不是数字 id。
        const channel = "ch-42";
        try concurrency_gate.registerChannel(channel, 1);

        // 请求 1：占用唯一槽，Continue；许可挂在 ctx.drop_guards 上。
        var ctx1 = try ctxWithChannel(gpa, channel);
        switch (try concurrency_gate.handle(&ctx1)) {
            .outcome => |outcome| try std_ct.testing.expect(outcome == .proceed),
            .failure => return error.ExpectedContinue,
        }
        try std_ct.testing.expectEqual(@as(?usize, 0), concurrency_gate.availablePermits(channel));

        // 请求 1 未结束；请求 2 并发进入（两个 ctx 都活着）：槽满 → try_acquire 失败
        // → RateLimited（不排队、不阻塞）。
        var ctx2 = try ctxWithChannel(gpa, channel);
        try expectStageError(try concurrency_gate.handle(&ctx2), .rate_limited);
        ctx2.deinit();

        // 请求 1 结束：ctx 析构 → RAII 许可析构 → 槽归还。
        ctx1.deinit();
        try std_ct.testing.expectEqual(@as(?usize, 1), concurrency_gate.availablePermits(channel));

        // 请求 3 可以占用归还的槽。
        var ctx3 = try ctxWithChannel(gpa, channel);
        switch (try concurrency_gate.handle(&ctx3)) {
            .outcome => |outcome| try std_ct.testing.expect(outcome == .proceed),
            .failure => return error.ExpectedContinue,
        }
        try std_ct.testing.expectEqual(@as(?usize, 0), concurrency_gate.availablePermits(channel));
        ctx3.deinit();
    }

    test "未注册 channel 直接放行且不创建槽位" {
        const gpa = std_ct.testing.allocator;
        var state = gate.ConcurrencyState.init(gpa);
        defer state.deinit();
        var concurrency_gate = gate.ConcurrencyGate.init(&state);
        defer concurrency_gate.deinit();

        var ctx = try ctxWithChannel(gpa, "ghost-channel");
        defer ctx.deinit();
        switch (try concurrency_gate.handle(&ctx)) {
            .outcome => |outcome| try std_ct.testing.expect(outcome == .proceed),
            .failure => return error.ExpectedContinue,
        }
        // 未注册通道不会创建槽条目；查询返回 null 且不 panic。
        try std_ct.testing.expectEqual(@as(?usize, null), concurrency_gate.availablePermits("ghost-channel"));
        try std_ct.testing.expect(!state.hasChannel("ghost-channel"));

        var ctx2 = try ctxWithChannel(gpa, "ghost-channel");
        defer ctx2.deinit();
        switch (try concurrency_gate.handle(&ctx2)) {
            .outcome => |outcome| try std_ct.testing.expect(outcome == .proceed),
            .failure => return error.ExpectedContinue,
        }
    }
};
test {
    std.testing.refAllDecls(test_gate_tests_gate);
}
