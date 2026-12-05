//! 独立数据面的控制面客户端：目录拉取与用量回传。
//!
//! 数据面进程没有数据库，也不导入 `api`：它通过管理面的两个 HTTP 端点获得
//! 目录（`GET /api/gateway/catalog`）并提交结算事件
//! （`POST /api/gateway/usage`）。两个请求都用 `X-Gateway-Control-Token` 认证，
//! 而不是用户 JWT —— 这是进程间服务凭据，不是用户凭据。
//!
//! 所有权：`Catalog` 拥有解析出的全部快照；`Client` 拥有自己的 URL/token 副本和
//! `std.http.Client`；`UsageSink` 拥有有界队列与工作线程。所有 `deinit` 都按
//! “停止线程 → 排空/释放队列 → 释放连接池” 的顺序执行。

const std = @import("std");
const assembly = @import("gateway_assembly");
const control_wire = @import("gateway_control_wire");

const Allocator = std.mem.Allocator;

/// 单个目录响应的大小上限。目录是低频控制数据，不应接近进程内存上限；显式
/// 拒绝超限响应，避免错误的对端把数据面拖进 OOM。
pub const max_catalog_bytes: usize = 64 * 1024 * 1024;

/// 结算队列容量。事件在 `submit` 中深拷贝后入队，满队列丢弃新事件，转发热路径
/// 只做一次可能有界的内存分配。
pub const queue_capacity: usize = 1024;

/// 单个事件的 POST 尝试次数（含首次）。失败后丢弃该事件并记日志；绝不无限重试。
pub const max_post_attempts: u8 = 2;

/// 解析后的目录：网关可直接发布的快照集合。
///
/// 与 `CatalogWire` 的区别是这里已经是引擎消费的快照类型。`*_owned` 标记表示
/// 该字段是否仍由本结构负责释放；`Runtime.reloadOnce` 把字段移进
/// `SharedSnapshot` 后清除标记，避免发布成功后的双重释放。
pub const Catalog = struct {
    dispatch: *assembly.Snapshot,
    dispatch_owned: bool = true,
    tokens: assembly.TokenSnapshot,
    tokens_owned: bool = true,
    users: assembly.UserSnapshot,
    users_owned: bool = true,
    groups: assembly.GroupSnapshot,
    groups_owned: bool = true,
    quotas: assembly.QuotaSnapshot,
    quotas_owned: bool = true,
    pricing: assembly.PricingSnapshot,
    pricing_owned: bool = true,
    grants: assembly.GrantSnapshot,
    grants_owned: bool = true,

    pub fn deinit(self: *Catalog, allocator: Allocator) void {
        if (self.dispatch_owned) {
            self.dispatch.deinit();
            allocator.destroy(self.dispatch);
        }
        if (self.tokens_owned) self.tokens.deinit();
        if (self.users_owned) self.users.deinit();
        if (self.groups_owned) self.groups.deinit();
        if (self.quotas_owned) self.quotas.deinit();
        if (self.pricing_owned) self.pricing.deinit();
        if (self.grants_owned) self.grants.deinit();
    }

    /// 从线上形状构造快照。渠道、路由单元、组、用户、token 与配额记录按值
    /// 移入快照（只转移所有权，不深拷贝）；价格行体积小且构造独立，复制两份
    /// 字符串后由 `wire` 统一释放原值。`wire` 的已移动切片会被缩短为空，
    /// 因此调用方随后的 `CatalogWire.deinit` 仍然安全。
    pub fn fromWire(allocator: Allocator, wire: *control_wire.CatalogWire) !Catalog {
        const snapshot = try allocator.create(assembly.Snapshot);
        snapshot.* = assembly.Snapshot.init(allocator);
        errdefer {
            snapshot.deinit();
            allocator.destroy(snapshot);
        }

        var tokens = assembly.TokenSnapshot.init(allocator);
        errdefer tokens.deinit();
        var users = assembly.UserSnapshot.init(allocator);
        errdefer users.deinit();
        var groups = assembly.GroupSnapshot.init(allocator);
        errdefer groups.deinit();
        var quotas = assembly.QuotaSnapshot.init(allocator);
        errdefer quotas.deinit();
        var pricing = assembly.PricingSnapshot.init(allocator);
        errdefer pricing.deinit();
        var grants = assembly.GrantSnapshot.init(allocator);
        errdefer grants.deinit();

        try moveChannels(allocator, snapshot, &wire.channels);
        try moveUnits(allocator, snapshot, &wire.units);
        // 反向搬移避免逐个构造“空记录”；恢复原顺序，保证派发候选顺序与目录一致。
        std.mem.reverse(assembly.RouteUnitRecord, snapshot.units.items);
        try moveGroups(allocator, &groups, &wire.groups);
        try moveUsers(allocator, &users, &wire.users);
        try moveTokens(allocator, &tokens, &wire.tokens);
        try moveQuotas(allocator, &quotas, &wire.quotas);

        for (wire.prices) |*price| {
            const model = try allocator.dupe(u8, price.model);
            const group = allocator.dupe(u8, price.group) catch |err| {
                allocator.free(model);
                return err;
            };

            pricing.upsert(model, group, .{
                .input_per_m = price.input_per_m,
                .output_per_m = price.output_per_m,
                .cache_per_m = price.cache_per_m,
            }) catch |err| {
                // `upsert` 先插入 model 桶再插入 group；失败时 model 可能已归快照
                // 所有，因此只释放尚未被接管的字符串，绝不能双重释放。
                if (!pricing.rows.contains(model)) allocator.free(model);
                allocator.free(group);
                return err;
            };
        }

        try moveGrants(allocator, &grants, &wire.grants);

        return .{
            .dispatch = snapshot,
            .tokens = tokens,
            .users = users,
            .groups = groups,
            .quotas = quotas,
            .pricing = pricing,
            .grants = grants,
        };
    }
};

/// 把线上 Grant 记录移入快照；成功转移的记录从源切片裁掉，
/// 因此调用方随后的 `CatalogWire.deinit` 仍然安全。
fn moveGrants(allocator: Allocator, grants: *assembly.GrantSnapshot, slice: *[]control_wire.GrantWire) !void {
    const allocated = slice.*;
    errdefer {
        for (slice.*) |*record| record.deinit(allocator);
        allocator.free(allocated);
        slice.* = &.{};
    }

    var moved: usize = 0;
    while (moved < allocated.len) {
        const record = allocated[moved];
        var prices = try allocator.alloc(assembly.GrantPrice, record.prices.len);
        var prices_built: usize = 0;
        errdefer {
            for (prices[0..prices_built]) |*price| price.deinit(allocator);
            allocator.free(prices);
        }
        for (record.prices, 0..) |price, index| {
            prices[index] = .{
                .model_pattern = try allocator.dupe(u8, price.model_pattern),
                .price = .{
                    .input_per_m = price.input_per_m,
                    .output_per_m = price.output_per_m,
                    .cache_per_m = price.cache_per_m,
                },
                .multiplier = price.multiplier,
            };
            prices_built += 1;
        }

        var budgets = try allocator.alloc(assembly.GrantBudget, record.budgets.len);
        var budgets_built: usize = 0;
        errdefer {
            for (budgets[0..budgets_built]) |*budget| budget.deinit(allocator);
            allocator.free(budgets);
        }
        for (record.budgets, 0..) |budget, index| {
            budgets[index] = .{
                .target = try allocator.dupe(u8, budget.target),
                .unit = try allocator.dupe(u8, budget.unit),
                .period = try allocator.dupe(u8, budget.period),
                .limit_value = budget.limit_value,
                .used_value = budget.used_value,
            };
            budgets_built += 1;
        }

        const access = try allocator.alloc([]const u8, record.access.len);
        var access_built: usize = 0;
        errdefer {
            for (access[0..access_built]) |item| allocator.free(item);
            allocator.free(access);
        }
        for (record.access, 0..) |item, index| {
            access[index] = try allocator.dupe(u8, item);
            access_built += 1;
        }

        try grants.upsert(try allocator.dupe(u8, record.user_key), .{
            .key = try allocator.dupe(u8, record.key),
            .user_key = try allocator.dupe(u8, record.user_key),
            .product_key = try allocator.dupe(u8, record.product_key),
            .priority = record.priority,
            .granted_at = try allocator.dupe(u8, record.granted_at),
            .expires_at = if (record.expires_at) |text| try allocator.dupe(u8, text) else null,
            .access = access,
            .prices = prices,
            .budgets = budgets,
        });

        moved += 1;
    }

    for (allocated) |*record| record.deinit(allocator);
    allocator.free(allocated);
    slice.* = &.{};
}

/// 把一个已拥有元素的切片从尾部逐个移入目标；成功转移的元素从源长度中裁掉，
/// 因此源切片只保留未转移的记录供调用方释放。
fn moveChannels(allocator: Allocator, snapshot: *assembly.Snapshot, slice: *[]assembly.ChannelRecord) !void {
    const allocated = slice.*;
    errdefer {
        for (slice.*) |*record| record.deinit(allocator);
        allocator.free(allocated);
        slice.* = &.{};
    }

    while (slice.len > 0) {
        const record = slice.*[slice.len - 1];
        try snapshot.setChannel(record);
        slice.len -= 1;
    }

    allocator.free(allocated);
    slice.* = &.{};
}

fn moveUnits(allocator: Allocator, snapshot: *assembly.Snapshot, slice: *[]assembly.RouteUnitRecord) !void {
    const allocated = slice.*;
    errdefer {
        for (slice.*) |*unit| unit.deinit(allocator);
        allocator.free(allocated);
        slice.* = &.{};
    }

    while (slice.len > 0) {
        const unit = slice.*[slice.len - 1];
        try snapshot.addUnit(unit);
        slice.len -= 1;
    }

    allocator.free(allocated);
    slice.* = &.{};
}

fn moveGroups(
    allocator: Allocator,
    out: *assembly.GroupSnapshot,
    slice: *[]control_wire.GroupWire,
) !void {
    const allocated = slice.*;
    errdefer {
        for (slice.*) |*group| group.deinit(allocator);
        allocator.free(allocated);
        slice.* = &.{};
    }

    while (slice.len > 0) {
        const group = slice.*[slice.len - 1];
        const entry = assembly.GroupEntry{
            .allowed_models = group.allowed_models,
            .multiplier = group.multiplier,
            .enabled = group.enabled,
        };
        try out.upsert(group.name, entry);
        slice.len -= 1;
    }

    allocator.free(allocated);
    slice.* = &.{};
}

fn moveUsers(allocator: Allocator, out: *assembly.UserSnapshot, slice: *[]assembly.UserRecord) !void {
    const allocated = slice.*;
    errdefer {
        for (slice.*) |*user| user.deinit(allocator);
        allocator.free(allocated);
        slice.* = &.{};
    }

    while (slice.len > 0) {
        const user = slice.*[slice.len - 1];
        try out.upsert(user);
        slice.len -= 1;
    }

    allocator.free(allocated);
    slice.* = &.{};
}

fn moveTokens(allocator: Allocator, out: *assembly.TokenSnapshot, slice: *[]control_wire.TokenWire) !void {
    const allocated = slice.*;
    errdefer {
        for (slice.*) |*token| token.deinit(allocator);
        allocator.free(allocated);
        slice.* = &.{};
    }

    while (slice.len > 0) {
        const token = slice.*[slice.len - 1];
        const hash = try parseSha256Hex(token.hash);
        const entry = assembly.TokenEntry{
            .record = token.record,
            .allowed_models = token.allowed_models,
        };
        try out.upsert(hash, entry);
        allocator.free(token.hash);
        slice.len -= 1;
    }

    allocator.free(allocated);
    slice.* = &.{};
}

fn moveQuotas(allocator: Allocator, out: *assembly.QuotaSnapshot, slice: *[]control_wire.QuotaWire) !void {
    const allocated = slice.*;
    errdefer {
        for (slice.*) |*quota| quota.deinit(allocator);
        allocator.free(allocated);
        slice.* = &.{};
    }

    while (slice.len > 0) {
        const quota = slice.*[slice.len - 1];
        try out.upsert(quota.token_key, quota.remaining);
        slice.len -= 1;
    }

    allocator.free(allocated);
    slice.* = &.{};
}

/// 把目录 JSON 解析成可发布的快照集合。格式错误返回 `error.InvalidControlCatalog`，
/// 原始解析原因记录到日志；调用方据此保留旧目录而不是发布半套快照。
pub fn parseCatalog(allocator: Allocator, text: []const u8) !Catalog {
    const outcome = try control_wire.CatalogWire.fromJson(allocator, text);
    switch (outcome) {
        .value => |wire| {
            var owned = wire;
            defer owned.deinit(allocator);
            return Catalog.fromWire(allocator, &owned);
        },
        .failure => |failure| {
            var failed = failure;
            std.log.scoped(.gateway_control).warn("invalid gateway catalog: {s}", .{failed.text()});
            failed.deinit(allocator);
            return error.InvalidControlCatalog;
        },
    }
}

/// 控制面 HTTP 客户端。`std.http.Client` 的 allocator 必须是线程安全的；调用方
/// 使用进程级 `smp_allocator`，因此 reload 线程与结算工作线程可以共用一个实例。
pub const Client = struct {
    allocator: Allocator,
    token: []const u8,
    catalog_url: []const u8,
    usage_url: []const u8,
    http: std.http.Client,

    pub fn init(allocator: Allocator, io: std.Io, base_url: []const u8, token: []const u8) !Client {
        const trimmed = std.mem.trimEnd(u8, base_url, "/");
        if (trimmed.len == 0) return error.ControlUrlRequired;
        if (token.len == 0) return error.ControlTokenRequired;

        const token_copy = try allocator.dupe(u8, token);
        errdefer allocator.free(token_copy);
        const catalog_url = try std.fmt.allocPrint(allocator, "{s}/api/gateway/catalog", .{trimmed});
        errdefer allocator.free(catalog_url);
        const usage_url = try std.fmt.allocPrint(allocator, "{s}/api/gateway/usage", .{trimmed});
        errdefer allocator.free(usage_url);

        return .{
            .allocator = allocator,
            .token = token_copy,
            .catalog_url = catalog_url,
            .usage_url = usage_url,
            .http = .{ .allocator = allocator, .io = io },
        };
    }

    pub fn deinit(self: *Client) void {
        self.http.deinit();
        self.allocator.free(self.catalog_url);
        self.allocator.free(self.usage_url);
        self.allocator.free(self.token);
    }

    pub fn fetchCatalog(self: *Client, allocator: Allocator) !Catalog {
        const body = try self.get(allocator, self.catalog_url, max_catalog_bytes);
        defer allocator.free(body);
        return parseCatalog(allocator, body);
    }

    /// 序列化并提交一个结算事件。成功状态为任意 2xx（管理面可返回 200 或 204）。
    /// 该函数是同步阻塞的；只能从结算工作线程调用，不能从转发热路径调用。
    pub fn postUsage(self: *Client, event: *const assembly.UsageEvent) !void {
        const payload = try event.toJson(self.allocator);
        defer self.allocator.free(payload);

        const uri = try std.Uri.parse(self.usage_url);
        var headers = [_]std.http.Header{
            .{ .name = "x-gateway-control-token", .value = self.token },
            .{ .name = "accept", .value = "application/json" },
        };
        var request = try self.http.request(.POST, uri, .{
            .redirect_behavior = .not_allowed,
            .extra_headers = &headers,
        });
        defer request.deinit();
        request.headers.accept_encoding = .omit;
        request.headers.content_type = .{ .override = "application/json" };

        request.transfer_encoding = .{ .content_length = payload.len };
        var body_writer = try request.sendBodyUnflushed(&.{});
        try body_writer.writer.writeAll(payload);
        try body_writer.end();
        try request.connection.?.flush();

        var redirect_buffer: [4096]u8 = undefined;
        var response = try request.receiveHead(&redirect_buffer);
        const status: u16 = @backingInt(response.head.status);
        if (status < 200 or status >= 300) return error.UsageRejected;

        var transfer_buffer: [4096]u8 = undefined;
        const reader = response.reader(&transfer_buffer);
        _ = reader.discardRemaining() catch {};
    }

    fn get(self: *Client, allocator: Allocator, url: []const u8, max_bytes: usize) ![]u8 {
        const uri = try std.Uri.parse(url);
        var headers = [_]std.http.Header{
            .{ .name = "x-gateway-control-token", .value = self.token },
            .{ .name = "accept", .value = "application/json" },
        };
        var request = try self.http.request(.GET, uri, .{
            .redirect_behavior = .not_allowed,
            .extra_headers = &headers,
        });
        defer request.deinit();
        request.headers.accept_encoding = .omit;

        try request.sendBodiless();

        var redirect_buffer: [4096]u8 = undefined;
        var response = try request.receiveHead(&redirect_buffer);
        const status: u16 = @backingInt(response.head.status);
        if (status != 200) return error.ControlCatalogStatus;

        var transfer_buffer: [8192]u8 = undefined;
        const reader = response.reader(&transfer_buffer);

        var body: std.ArrayListUnmanaged(u8) = .empty;
        errdefer body.deinit(allocator);

        var chunk: [8192]u8 = undefined;
        while (true) {
            var buffers = [_][]u8{&chunk};
            const count = reader.readVec(&buffers) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return error.ControlCatalogReadFailed,
            };
            if (count == 0) break;
            if (body.items.len + count > max_bytes) return error.ControlCatalogTooLarge;
            try body.appendSlice(allocator, chunk[0..count]);
        }

        return body.toOwnedSlice(allocator);
    }
};
/// 描述性别名：进程宿主按“控制面客户端”命名它，而不是泛化的 `Client`。
pub const ControlClient = Client;

const SinkNode = struct {
    event: assembly.UsageEvent,
};

/// 有界异步结算 sink。`submit` 只做一次深拷贝入队，立即返回；工作线程按顺序
/// POST；队列满或事件拷贝失败时丢弃并计数。
pub const UsageSink = struct {
    allocator: Allocator,
    io: std.Io,
    client: *Client,
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    slots: []?*SinkNode = &.{},
    head: usize = 0,
    tail: usize = 0,
    count: usize = 0,
    busy: bool = false,
    stopping: bool = false,
    dropped: u64 = 0,
    thread: ?std.Thread = null,

    pub fn init(self: *UsageSink, allocator: Allocator, io: std.Io, client: *Client, capacity: usize) !void {
        self.* = .{ .allocator = allocator, .io = io, .client = client };
        self.slots = try allocator.alloc(?*SinkNode, capacity);
        @memset(self.slots, null);
        errdefer allocator.free(self.slots);

        self.thread = try std.Thread.spawn(.{}, workerLoop, .{self});
    }

    pub fn deinit(self: *UsageSink) void {
        self.mutex.lockUncancelable(self.io);
        self.stopping = true;
        self.changed.broadcast(self.io);
        self.mutex.unlock(self.io);

        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }

        self.allocator.free(self.slots);
        self.slots = &.{};
    }

    pub fn sink(self: *UsageSink) assembly.SettleSink {
        return assembly.SettleSink.from(UsageSink, self);
    }

    pub fn submit(self: *UsageSink, event: *const assembly.UsageEvent) void {
        self.mutex.lockUncancelable(self.io);

        var failure: ?[]const u8 = null;
        if (self.stopping or self.slots.len == 0 or self.count == self.slots.len) {
            self.dropped +%= 1;
            failure = "usage settlement queue full; event dropped";
        } else if (self.allocator.create(SinkNode)) |node| {
            if (event.dupe(self.allocator)) |copy| {
                node.event = copy;
                self.slots[self.tail] = node;
                self.tail = (self.tail + 1) % self.slots.len;
                self.count += 1;
                self.changed.broadcast(self.io);
            } else |_| {
                self.allocator.destroy(node);
                self.dropped +%= 1;
                failure = "usage settlement event copy failed; event dropped";
            }
        } else |_| {
            self.dropped +%= 1;
            failure = "usage settlement queue allocation failed; event dropped";
        }

        self.mutex.unlock(self.io);
        if (failure) |reason| std.log.scoped(.gateway_control).warn("{s}", .{reason});
    }

    pub fn flush(self: *UsageSink) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.count > 0 or self.busy) self.changed.waitUncancelable(self.io, &self.mutex);
    }

    pub fn droppedCount(self: *UsageSink) u64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.dropped;
    }

    fn workerLoop(self: *UsageSink) void {
        while (true) {
            self.mutex.lockUncancelable(self.io);
            while (self.count == 0 and !self.stopping) {
                self.changed.waitUncancelable(self.io, &self.mutex);
            }
            if (self.count == 0) {
                self.busy = false;
                self.changed.broadcast(self.io);
                self.mutex.unlock(self.io);
                return;
            }

            const node = self.slots[self.head].?;
            self.slots[self.head] = null;
            self.head = (self.head + 1) % self.slots.len;
            self.count -= 1;
            self.busy = true;
            self.mutex.unlock(self.io);

            self.post(&node.event);
            node.event.deinit(self.allocator);
            self.allocator.destroy(node);

            self.mutex.lockUncancelable(self.io);
            self.busy = false;
            self.changed.broadcast(self.io);
            self.mutex.unlock(self.io);
        }
    }

    fn post(self: *UsageSink, event: *const assembly.UsageEvent) void {
        var attempt: u8 = 0;
        while (attempt < max_post_attempts) : (attempt += 1) {
            if (self.client.postUsage(event)) |_| return else |err| {
                if (attempt + 1 < max_post_attempts) {
                    std.Io.sleep(self.io, .fromNanoseconds(200 * std.time.ns_per_ms), .awake) catch {};
                    continue;
                }
                std.log.scoped(.gateway_control).warn(
                    "usage settlement POST failed: {s}",
                    .{@errorName(err)},
                );
            }
        }
    }
};

fn dupeStringList(allocator: Allocator, items: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try allocator.alloc([]const u8, items.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |item| allocator.free(item);
        allocator.free(out);
    }

    for (items, 0..) |item, index| {
        out[index] = try allocator.dupe(u8, item);
        filled = index + 1;
    }
    return out;
}

fn parseSha256Hex(text: []const u8) ![32]u8 {
    if (text.len != 64) return error.InvalidTokenHash;
    var out: [32]u8 = undefined;
    for (0..32) |index| {
        out[index] = std.fmt.parseInt(u8, text[index * 2 .. index * 2 + 2], 16) catch
            return error.InvalidTokenHash;
    }
    return out;
}

test "目录 json 解析为快照并可发布" {
    const allocator = std.testing.allocator;
    const hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const text =
        \\{"channels":[{"meta":{"key":"ch-1","schemaVersion":1,"logicalVersion":1,"origin":"center","updatedAt":"2024-01-01T00:00:00Z"},
        \\"name":"main","providerType":"openai","baseUrl":"https://api.example.com",
        \\"keys":[{"index":0,"secret":"sk-x","rpmLimit":0}],"maxConcurrency":8,"status":1,"groups":["default"],"settings":{}}],
        \\"units":[{"meta":{"key":"unit-1","schemaVersion":1,"logicalVersion":1,"origin":"center","updatedAt":"2024-01-01T00:00:00Z"},
        \\"group":"default","publicModel":"gpt-4o","channelKey":"ch-1","keyIndex":0,"upstreamModel":"gpt-4o","weight":1,"status":1}],
        \\"groups":[{"name":"default","enabled":true,"multiplier":1.25,"allowedModels":["gpt-4o"]}],
        \\"users":[{"meta":{"key":"user-1","schemaVersion":1,"logicalVersion":1,"origin":"center","updatedAt":"2024-01-01T00:00:00Z"},
        \\"username":"u","displayName":"U","email":"u@example.com","quota":1000,"usedQuota":0,"requestCount":0,"group":"default","status":1,"role":1,"createdAt":"2024-01-01T00:00:00Z"}],
        \\"tokens":[{"hash":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
        \\"record":{"meta":{"key":"token-1","schemaVersion":1,"logicalVersion":1,"origin":"center","updatedAt":"2024-01-01T00:00:00Z"},
        \\"userKey":"user-1","name":"t","keyHash":"hash","keyPreview":"sk-...","group":null,"quota":1000,"unlimitedQuota":false,"usedQuota":0,"expiresAt":null,"status":1},
        \\"allowedModels":null}],
        \\"quotas":[{"tokenKey":"token-1","remaining":1000}],
        \\"prices":[{"model":"gpt-4o","group":"","input_per_m":750000,"output_per_m":1500000,"cache_per_m":0}]}
    ;

    var catalog = try parseCatalog(allocator, text);
    defer catalog.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 1), catalog.dispatch.channelCount());
    try std.testing.expectEqual(@as(usize, 1), catalog.dispatch.unitCount());
    try std.testing.expectEqual(@as(usize, 1), catalog.tokens.count());
    try std.testing.expectEqual(@as(usize, 1), catalog.users.count());
    try std.testing.expectEqual(@as(usize, 1), catalog.groups.count());
    try std.testing.expectEqual(@as(f64, 1.25), catalog.groups.multiplier("default"));
    try std.testing.expectEqual(@as(i64, 1000), catalog.quotas.remaining("token-1"));
    try std.testing.expectEqual(@as(usize, 1), catalog.pricing.count());
    try std.testing.expectEqual(@as(f64, 1_500_000.0), catalog.pricing.lookup("gpt-4o", "default").?.output_per_m);

    // hash 必须能被 token 闸门查出。
    var parsed_hash: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&parsed_hash, hash);
    try std.testing.expect(catalog.tokens.lookup(&parsed_hash) != null);
}
