//! 控制面目录的线上形状：管理面写出，独立数据面读入。
//!
//! 这是 `GET /api/gateway/catalog` 的契约，文件放在 `host/` 下，但独立成
//! `gateway_control_wire` 模块：管理面与数据面各自导入同一份定义，api 不因此
//! 依赖宿主实现；引擎词汇（core）也不再承载进程间协议。
//!
//! 单位约定：`PriceWire` 的三个价格已经是**内部计费单位 / 百万 token**
//! （`PriceRow.input_per_m` 等），管理面在写出前用 `PriceRow.fromDollars` 完成
//! 换算；数据面读入时不得再乘一次 `internal_units_per_dollar`。

const std = @import("std");
const records = @import("gateway_core").records;

const Allocator = std.mem.Allocator;

/// 一次目录响应。字符串、数组与记录全部由本结构拥有，`deinit` 负责释放。
///
/// `channels` 与 `units` 复用数据面记录自身的 camelCase 序列化；`groups` /
/// `tokens` / `quotas` / `prices` 只在这一层存在线上视图。
pub const CatalogWire = struct {
    channels: []records.ChannelRecord = &.{},
    units: []records.RouteUnitRecord = &.{},
    groups: []GroupWire = &.{},
    users: []records.UserRecord = &.{},
    tokens: []TokenWire = &.{},
    quotas: []QuotaWire = &.{},
    prices: []PriceWire = &.{},
    grants: []GrantWire = &.{},

    pub const empty: CatalogWire = .{};

    pub fn deinit(self: *CatalogWire, allocator: Allocator) void {
        freeRecordSlice(records.ChannelRecord, allocator, &self.channels);
        freeRecordSlice(records.RouteUnitRecord, allocator, &self.units);
        freeRecordSlice(GroupWire, allocator, &self.groups);
        freeRecordSlice(records.UserRecord, allocator, &self.users);
        freeRecordSlice(TokenWire, allocator, &self.tokens);
        freeRecordSlice(QuotaWire, allocator, &self.quotas);
        freeRecordSlice(PriceWire, allocator, &self.prices);
        freeRecordSlice(GrantWire, allocator, &self.grants);
        self.* = .empty;
    }

    pub fn fromJson(allocator: Allocator, text: []const u8) Allocator.Error!records.ParseOutcome(CatalogWire) {
        var document = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch |err| {
            return records.failOutcome(CatalogWire, allocator, "invalid gateway catalog: {s}", .{@errorName(err)});
        };
        defer document.deinit();

        return fromJsonValue(allocator, document.value);
    }

    pub fn fromJsonValue(allocator: Allocator, value: std.json.Value) Allocator.Error!records.ParseOutcome(CatalogWire) {
        const object = switch (value) {
            .object => |inner| inner,
            else => return records.failOutcome(CatalogWire, allocator, "gateway catalog: expected a JSON object", .{}),
        };

        var out = CatalogWire.empty;
        var committed = false;
        defer if (!committed) out.deinit(allocator);

        out.channels = switch (try parseRecordArray(records.ChannelRecord, allocator, object, "channels")) {
            .value => |items| items,
            .failure => |failure| return .{ .failure = failure },
        };
        out.units = switch (try parseRecordArray(records.RouteUnitRecord, allocator, object, "units")) {
            .value => |items| items,
            .failure => |failure| return .{ .failure = failure },
        };
        out.groups = switch (try parseRecordArray(GroupWire, allocator, object, "groups")) {
            .value => |items| items,
            .failure => |failure| return .{ .failure = failure },
        };
        out.users = switch (try parseRecordArray(records.UserRecord, allocator, object, "users")) {
            .value => |items| items,
            .failure => |failure| return .{ .failure = failure },
        };
        out.tokens = switch (try parseRecordArray(TokenWire, allocator, object, "tokens")) {
            .value => |items| items,
            .failure => |failure| return .{ .failure = failure },
        };
        out.quotas = switch (try parseRecordArray(QuotaWire, allocator, object, "quotas")) {
            .value => |items| items,
            .failure => |failure| return .{ .failure = failure },
        };
        out.prices = switch (try parseRecordArray(PriceWire, allocator, object, "prices")) {
            .value => |items| items,
            .failure => |failure| return .{ .failure = failure },
        };
        // grants 是后加段：缺失时按空数组处理，兼容旧管理面目录。
        if (object.get("grants") != null) {
            out.grants = switch (try parseRecordArray(GrantWire, allocator, object, "grants")) {
                .value => |items| items,
                .failure => |failure| return .{ .failure = failure },
            };
        }

        committed = true;
        return .{ .value = out };
    }

    pub fn toJson(self: *const CatalogWire, allocator: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try self.writeJson(&jw, allocator);

        return allocator.dupe(u8, out.written());
    }

    pub fn writeJson(self: *const CatalogWire, jw: *std.json.Stringify, allocator: Allocator) !void {
        try jw.beginObject();

        try jw.objectField("channels");
        try jw.beginArray();
        for (self.channels) |*record| try writeRecordRaw(jw, allocator, record);
        try jw.endArray();

        try jw.objectField("units");
        try jw.beginArray();
        for (self.units) |*record| try writeRecordRaw(jw, allocator, record);
        try jw.endArray();

        try jw.objectField("groups");
        try jw.beginArray();
        for (self.groups) |*group| try group.writeJson(jw);
        try jw.endArray();

        try jw.objectField("users");
        try jw.beginArray();
        for (self.users) |*record| try writeRecordRaw(jw, allocator, record);
        try jw.endArray();

        try jw.objectField("tokens");
        try jw.beginArray();
        for (self.tokens) |*token| try token.writeJson(jw, allocator);
        try jw.endArray();

        try jw.objectField("quotas");
        try jw.beginArray();
        for (self.quotas) |*quota| try quota.writeJson(jw);
        try jw.endArray();

        try jw.objectField("prices");
        try jw.beginArray();
        for (self.prices) |*price| try price.writeJson(jw);
        try jw.endArray();

        try jw.objectField("grants");
        try jw.beginArray();
        for (self.grants) |*grant| try grant.writeJson(jw);
        try jw.endArray();

        try jw.endObject();
    }
};

/// 组配置。线上键名是 `name` / `enabled` / `multiplier` / `allowedModels`。
pub const GroupWire = struct {
    name: []const u8,
    enabled: bool = true,
    multiplier: f64 = 1.0,
    allowed_models: []const []const u8 = &.{},

    pub fn deinit(self: *const GroupWire, allocator: Allocator) void {
        records.free(allocator, self.name);
        records.freeList(allocator, self.allowed_models);
    }

    pub fn fromJsonValue(allocator: Allocator, value: std.json.Value) Allocator.Error!records.ParseOutcome(GroupWire) {
        const object = switch (value) {
            .object => |inner| inner,
            else => return records.failOutcome(GroupWire, allocator, "group: expected a JSON object", .{}),
        };

        const name = records.jsonGetString(object, "name") orelse
            return records.failOutcome(GroupWire, allocator, "field `name`: expected a string", .{});
        const owned_name = try records.dupe(allocator, name);

        var allowed: []const []const u8 = &.{};
        var committed = false;
        defer if (!committed) {
            records.free(allocator, owned_name);
            records.freeList(allocator, allowed);
        };

        if (object.get("allowedModels")) |allowed_value| {
            switch (allowed_value) {
                .null => {},
                .array => |array| {
                    allowed = switch (try parseStringArray(allocator, array)) {
                        .value => |items| items,
                        .failure => |failure| return .{ .failure = failure },
                    };
                },
                else => return records.failOutcome(
                    GroupWire,
                    allocator,
                    "field `allowedModels`: expected an array or null",
                    .{},
                ),
            }
        }

        const out = GroupWire{
            .name = owned_name,
            .enabled = records.jsonGetBool(object, "enabled") orelse true,
            .multiplier = records.jsonGetFloat(object, "multiplier") orelse 1.0,
            .allowed_models = allowed,
        };
        committed = true;
        return .{ .value = out };
    }

    pub fn writeJson(self: *const GroupWire, jw: *std.json.Stringify) !void {
        try jw.beginObject();
        try jw.objectField("name");
        try jw.write(self.name);
        try jw.objectField("enabled");
        try jw.write(self.enabled);
        try jw.objectField("multiplier");
        try jw.write(self.multiplier);
        try jw.objectField("allowedModels");
        try records.writeStringList(jw, self.allowed_models);
        try jw.endObject();
    }
};

/// token 快照项：hash 索引 + 记录本体 + 闸门私有的模型白名单。
pub const TokenWire = struct {
    hash: []const u8,
    record: records.TokenRecord,
    allowed_models: ?[]const []const u8 = null,

    pub fn deinit(self: *const TokenWire, allocator: Allocator) void {
        records.free(allocator, self.hash);
        self.record.deinit(allocator);
        if (self.allowed_models) |models| records.freeList(allocator, models);
    }

    pub fn fromJsonValue(allocator: Allocator, value: std.json.Value) Allocator.Error!records.ParseOutcome(TokenWire) {
        const object = switch (value) {
            .object => |inner| inner,
            else => return records.failOutcome(TokenWire, allocator, "token: expected a JSON object", .{}),
        };

        const hash = records.jsonGetString(object, "hash") orelse
            return records.failOutcome(TokenWire, allocator, "field `hash`: expected a string", .{});
        const owned_hash = try records.dupe(allocator, hash);

        var record: ?records.TokenRecord = null;
        var allowed_models: ?[]const []const u8 = null;
        var committed = false;
        defer if (!committed) {
            records.free(allocator, owned_hash);
            if (record) |*entry| entry.deinit(allocator);
            if (allowed_models) |models| records.freeList(allocator, models);
        };

        const record_value = object.get("record") orelse
            return records.failOutcome(TokenWire, allocator, "field `record`: missing", .{});
        const record_outcome = try records.TokenRecord.fromJsonValue(allocator, record_value);
        record = switch (record_outcome) {
            .value => |inner| inner,
            .failure => |failure| return .{ .failure = failure },
        };

        if (object.get("allowedModels")) |allowed_value| {
            switch (allowed_value) {
                .null => {},
                .array => |array| {
                    allowed_models = switch (try parseStringArray(allocator, array)) {
                        .value => |items| items,
                        .failure => |failure| return .{ .failure = failure },
                    };
                },
                else => return records.failOutcome(
                    TokenWire,
                    allocator,
                    "field `allowedModels`: expected an array or null",
                    .{},
                ),
            }
        }

        const out = TokenWire{
            .hash = owned_hash,
            .record = record.?,
            .allowed_models = allowed_models,
        };
        committed = true;
        return .{ .value = out };
    }

    pub fn writeJson(self: *const TokenWire, jw: *std.json.Stringify, allocator: Allocator) !void {
        try jw.beginObject();
        try jw.objectField("hash");
        try jw.write(self.hash);
        try jw.objectField("record");
        try writeRecordRaw(jw, allocator, &self.record);
        try jw.objectField("allowedModels");
        if (self.allowed_models) |models| {
            try records.writeStringList(jw, models);
        } else {
            try jw.write(@as(?[]const u8, null));
        }
        try jw.endObject();
    }
};

/// 一条预算快照：发放时从商品限额复制，数据面据此判定预算耗尽。
pub const GrantBudgetWire = struct {
    target: []const u8,
    unit: []const u8,
    period: []const u8,
    limit_value: i64,
    used_value: i64 = 0,
    period_start: []const u8,
    window_seconds: ?i64 = null,
    reset_at: ?[]const u8 = null,

    pub fn deinit(self: *const GrantBudgetWire, allocator: Allocator) void {
        records.free(allocator, self.target);
        records.free(allocator, self.unit);
        records.free(allocator, self.period);
        records.free(allocator, self.period_start);
        if (self.reset_at) |text| records.free(allocator, text);
    }

    pub fn fromJsonValue(allocator: Allocator, value: std.json.Value) Allocator.Error!records.ParseOutcome(GrantBudgetWire) {
        const object = switch (value) {
            .object => |inner| inner,
            else => return records.failOutcome(GrantBudgetWire, allocator, "grant budget: expected a JSON object", .{}),
        };

        const target = records.jsonGetString(object, "target") orelse
            return records.failOutcome(GrantBudgetWire, allocator, "field `target`: expected a string", .{});
        const unit = records.jsonGetString(object, "unit") orelse
            return records.failOutcome(GrantBudgetWire, allocator, "field `unit`: expected a string", .{});
        const period = records.jsonGetString(object, "period") orelse
            return records.failOutcome(GrantBudgetWire, allocator, "field `period`: expected a string", .{});
        const period_start = records.jsonGetString(object, "periodStart") orelse
            return records.failOutcome(GrantBudgetWire, allocator, "field `periodStart`: expected a string", .{});

        const owned_target = try records.dupe(allocator, target);
        errdefer records.free(allocator, owned_target);
        const owned_unit = try records.dupe(allocator, unit);
        errdefer records.free(allocator, owned_unit);
        const owned_period = try records.dupe(allocator, period);
        errdefer records.free(allocator, owned_period);
        const owned_start = try records.dupe(allocator, period_start);
        errdefer records.free(allocator, owned_start);

        var reset_at: ?[]const u8 = null;
        if (records.jsonGetString(object, "resetAt")) |text| reset_at = try records.dupe(allocator, text);

        return .{ .value = .{
            .target = owned_target,
            .unit = owned_unit,
            .period = owned_period,
            .limit_value = records.jsonGetInt(i64, object, "limitValue") orelse 0,
            .used_value = records.jsonGetInt(i64, object, "usedValue") orelse 0,
            .period_start = owned_start,
            .window_seconds = records.jsonGetInt(i64, object, "windowSeconds"),
            .reset_at = reset_at,
        } };
    }

    pub fn writeJson(self: *const GrantBudgetWire, jw: *std.json.Stringify) !void {
        try jw.beginObject();
        try jw.objectField("target");
        try jw.write(self.target);
        try jw.objectField("unit");
        try jw.write(self.unit);
        try jw.objectField("period");
        try jw.write(self.period);
        try jw.objectField("limitValue");
        try jw.write(self.limit_value);
        try jw.objectField("usedValue");
        try jw.write(self.used_value);
        try jw.objectField("periodStart");
        try jw.write(self.period_start);
        try jw.objectField("windowSeconds");
        try jw.write(self.window_seconds);
        try jw.objectField("resetAt");
        try jw.write(self.reset_at);
        try jw.endObject();
    }
};

/// 商品价目行：命中 modelPattern 用商品价，否则回落 model_prices 基准价。
/// 价格同样已是内部单位/M，数据面不得再乘换算率。
pub const GrantPriceWire = struct {
    model_pattern: []const u8,
    input_per_m: f64 = 0,
    output_per_m: f64 = 0,
    cache_per_m: f64 = 0,
    multiplier: f64 = 1.0,

    pub fn deinit(self: *const GrantPriceWire, allocator: Allocator) void {
        records.free(allocator, self.model_pattern);
    }

    pub fn fromJsonValue(allocator: Allocator, value: std.json.Value) Allocator.Error!records.ParseOutcome(GrantPriceWire) {
        const object = switch (value) {
            .object => |inner| inner,
            else => return records.failOutcome(GrantPriceWire, allocator, "grant price: expected a JSON object", .{}),
        };

        const pattern = records.jsonGetString(object, "modelPattern") orelse
            return records.failOutcome(GrantPriceWire, allocator, "field `modelPattern`: expected a string", .{});

        return .{ .value = .{
            .model_pattern = try records.dupe(allocator, pattern),
            .input_per_m = records.jsonGetFloat(object, "inputPerM") orelse 0,
            .output_per_m = records.jsonGetFloat(object, "outputPerM") orelse 0,
            .cache_per_m = records.jsonGetFloat(object, "cachePerM") orelse 0,
            .multiplier = records.jsonGetFloat(object, "multiplier") orelse 1.0,
        } };
    }

    pub fn writeJson(self: *const GrantPriceWire, jw: *std.json.Stringify) !void {
        try jw.beginObject();
        try jw.objectField("modelPattern");
        try jw.write(self.model_pattern);
        try jw.objectField("inputPerM");
        try jw.write(self.input_per_m);
        try jw.objectField("outputPerM");
        try jw.write(self.output_per_m);
        try jw.objectField("cachePerM");
        try jw.write(self.cache_per_m);
        try jw.objectField("multiplier");
        try jw.write(self.multiplier);
        try jw.endObject();
    }
};

/// 一条未过期的发放权益：Access 白名单 + 价格覆盖 + 预算快照。
pub const GrantWire = struct {
    key: []const u8,
    user_key: []const u8,
    product_key: []const u8,
    /// 商品优先级：数值大者优先，平级取最近发放。
    priority: i64 = 0,
    granted_at: []const u8,
    expires_at: ?[]const u8 = null,
    access: []const []const u8 = &.{},
    prices: []GrantPriceWire = &.{},
    budgets: []GrantBudgetWire = &.{},

    pub fn deinit(self: *const GrantWire, allocator: Allocator) void {
        records.free(allocator, self.key);
        records.free(allocator, self.user_key);
        records.free(allocator, self.product_key);
        records.free(allocator, self.granted_at);
        if (self.expires_at) |text| records.free(allocator, text);
        records.freeList(allocator, self.access);
        for (self.prices) |*price| price.deinit(allocator);
        if (self.prices.len != 0) allocator.free(self.prices);
        for (self.budgets) |*budget| budget.deinit(allocator);
        if (self.budgets.len != 0) allocator.free(self.budgets);
    }

    pub fn fromJsonValue(allocator: Allocator, value: std.json.Value) Allocator.Error!records.ParseOutcome(GrantWire) {
        const object = switch (value) {
            .object => |inner| inner,
            else => return records.failOutcome(GrantWire, allocator, "grant: expected a JSON object", .{}),
        };

        const key = records.jsonGetString(object, "key") orelse
            return records.failOutcome(GrantWire, allocator, "field `key`: expected a string", .{});
        const user_key = records.jsonGetString(object, "userKey") orelse
            return records.failOutcome(GrantWire, allocator, "field `userKey`: expected a string", .{});
        const product_key = records.jsonGetString(object, "productKey") orelse
            return records.failOutcome(GrantWire, allocator, "field `productKey`: expected a string", .{});
        const granted_at = records.jsonGetString(object, "grantedAt") orelse
            return records.failOutcome(GrantWire, allocator, "field `grantedAt`: expected a string", .{});

        const owned_key = try records.dupe(allocator, key);
        errdefer records.free(allocator, owned_key);
        const owned_user = try records.dupe(allocator, user_key);
        errdefer records.free(allocator, owned_user);
        const owned_product = try records.dupe(allocator, product_key);
        errdefer records.free(allocator, owned_product);
        const owned_granted = try records.dupe(allocator, granted_at);
        errdefer records.free(allocator, owned_granted);

        var expires_at: ?[]const u8 = null;
        if (records.jsonGetString(object, "expiresAt")) |text| expires_at = try records.dupe(allocator, text);

        var access: []const []const u8 = &.{};
        if (object.get("access")) |access_value| {
            switch (access_value) {
                .null => {},
                .array => |array| {
                    access = switch (try parseStringArray(allocator, array)) {
                        .value => |items| items,
                        .failure => |failure| return .{ .failure = failure },
                    };
                },
                else => return records.failOutcome(GrantWire, allocator, "field `access`: expected an array or null", .{}),
            }
        }

        var prices: []GrantPriceWire = &.{};
        if (object.get("prices")) |prices_value| {
            switch (prices_value) {
                .null => {},
                .array => {
                    prices = switch (try parseRecordArray(GrantPriceWire, allocator, object, "prices")) {
                        .value => |items| items,
                        .failure => |failure| return .{ .failure = failure },
                    };
                },
                else => return records.failOutcome(GrantWire, allocator, "field `prices`: expected an array or null", .{}),
            }
        }

        var budgets: []GrantBudgetWire = &.{};
        if (object.get("budgets")) |budgets_value| {
            switch (budgets_value) {
                .null => {},
                .array => {
                    budgets = switch (try parseRecordArray(GrantBudgetWire, allocator, object, "budgets")) {
                        .value => |items| items,
                        .failure => |failure| return .{ .failure = failure },
                    };
                },
                else => return records.failOutcome(GrantWire, allocator, "field `budgets`: expected an array or null", .{}),
            }
        }

        return .{ .value = .{
            .key = owned_key,
            .user_key = owned_user,
            .product_key = owned_product,
            .priority = records.jsonGetInt(i64, object, "priority") orelse 0,
            .granted_at = owned_granted,
            .expires_at = expires_at,
            .access = access,
            .prices = prices,
            .budgets = budgets,
        } };
    }

    pub fn writeJson(self: *const GrantWire, jw: *std.json.Stringify) !void {
        try jw.beginObject();
        try jw.objectField("key");
        try jw.write(self.key);
        try jw.objectField("userKey");
        try jw.write(self.user_key);
        try jw.objectField("productKey");
        try jw.write(self.product_key);
        try jw.objectField("priority");
        try jw.write(self.priority);
        try jw.objectField("grantedAt");
        try jw.write(self.granted_at);
        try jw.objectField("expiresAt");
        try jw.write(self.expires_at);
        try jw.objectField("access");
        try records.writeStringList(jw, self.access);

        try jw.objectField("prices");
        try jw.beginArray();
        for (self.prices) |*price| try price.writeJson(jw);
        try jw.endArray();

        try jw.objectField("budgets");
        try jw.beginArray();
        for (self.budgets) |*budget| try budget.writeJson(jw);
        try jw.endArray();

        try jw.endObject();
    }
};

/// token 余额快照的一行。
pub const QuotaWire = struct {
    token_key: []const u8,
    remaining: i64,

    pub fn deinit(self: *const QuotaWire, allocator: Allocator) void {
        records.free(allocator, self.token_key);
    }

    pub fn fromJsonValue(allocator: Allocator, value: std.json.Value) Allocator.Error!records.ParseOutcome(QuotaWire) {
        const object = switch (value) {
            .object => |inner| inner,
            else => return records.failOutcome(QuotaWire, allocator, "quota: expected a JSON object", .{}),
        };

        const token_key = records.jsonGetString(object, "tokenKey") orelse
            return records.failOutcome(QuotaWire, allocator, "field `tokenKey`: expected a string", .{});
        const remaining = records.jsonGetInt(i64, object, "remaining") orelse
            return records.failOutcome(QuotaWire, allocator, "field `remaining`: expected an integer", .{});

        return .{ .value = .{
            .token_key = try records.dupe(allocator, token_key),
            .remaining = remaining,
        } };
    }

    pub fn writeJson(self: *const QuotaWire, jw: *std.json.Stringify) !void {
        try jw.beginObject();
        try jw.objectField("tokenKey");
        try jw.write(self.token_key);
        try jw.objectField("remaining");
        try jw.write(self.remaining);
        try jw.endObject();
    }
};

/// 一行计价。价格字段已经是内部单位/M，线上键名保持 `PriceRow` 的字段名。
pub const PriceWire = struct {
    model: []const u8,
    group: []const u8,
    input_per_m: f64,
    output_per_m: f64,
    cache_per_m: f64,

    pub fn deinit(self: *const PriceWire, allocator: Allocator) void {
        records.free(allocator, self.model);
        records.free(allocator, self.group);
    }

    pub fn fromJsonValue(allocator: Allocator, value: std.json.Value) Allocator.Error!records.ParseOutcome(PriceWire) {
        const object = switch (value) {
            .object => |inner| inner,
            else => return records.failOutcome(PriceWire, allocator, "price: expected a JSON object", .{}),
        };

        const model = records.jsonGetString(object, "model") orelse
            return records.failOutcome(PriceWire, allocator, "field `model`: expected a string", .{});
        const group = records.jsonGetString(object, "group") orelse
            return records.failOutcome(PriceWire, allocator, "field `group`: expected a string", .{});

        const owned_model = try records.dupe(allocator, model);
        var model_committed = false;
        defer if (!model_committed) records.free(allocator, owned_model);
        const owned_group = try records.dupe(allocator, group);
        var group_committed = false;
        defer if (!group_committed) records.free(allocator, owned_group);

        const input_per_m = records.jsonGetFloat(object, "input_per_m") orelse
            return records.failOutcome(PriceWire, allocator, "field `input_per_m`: expected a number", .{});
        const output_per_m = records.jsonGetFloat(object, "output_per_m") orelse
            return records.failOutcome(PriceWire, allocator, "field `output_per_m`: expected a number", .{});
        const cache_per_m = records.jsonGetFloat(object, "cache_per_m") orelse
            return records.failOutcome(PriceWire, allocator, "field `cache_per_m`: expected a number", .{});

        const out = PriceWire{
            .model = owned_model,
            .group = owned_group,
            .input_per_m = input_per_m,
            .output_per_m = output_per_m,
            .cache_per_m = cache_per_m,
        };
        model_committed = true;
        group_committed = true;
        return .{ .value = out };
    }

    pub fn writeJson(self: *const PriceWire, jw: *std.json.Stringify) !void {
        try jw.beginObject();
        try jw.objectField("model");
        try jw.write(self.model);
        try jw.objectField("group");
        try jw.write(self.group);
        try jw.objectField("input_per_m");
        try jw.write(self.input_per_m);
        try jw.objectField("output_per_m");
        try jw.write(self.output_per_m);
        try jw.objectField("cache_per_m");
        try jw.write(self.cache_per_m);
        try jw.endObject();
    }
};

fn parseRecordArray(
    comptime T: type,
    allocator: Allocator,
    object: std.json.ObjectMap,
    comptime key: []const u8,
) Allocator.Error!records.ParseOutcome([]T) {
    const array = records.jsonGetArray(object, key) orelse
        return records.failOutcome([]T, allocator, "field `{s}`: expected an array", .{key});

    var items: std.ArrayListUnmanaged(T) = .empty;
    var committed = false;
    defer if (!committed) {
        for (items.items) |*item| item.deinit(allocator);
        items.deinit(allocator);
    };

    for (array.items) |item| {
        const outcome = try T.fromJsonValue(allocator, item);
        switch (outcome) {
            .value => |value| try items.append(allocator, value),
            .failure => |failure| return .{ .failure = failure },
        }
    }

    const slice = try items.toOwnedSlice(allocator);
    committed = true;
    return .{ .value = slice };
}

fn parseStringArray(allocator: Allocator, array: std.json.Array) Allocator.Error!records.ParseOutcome([]const []const u8) {
    var items: std.ArrayListUnmanaged([]const u8) = .empty;
    var committed = false;
    defer if (!committed) {
        for (items.items) |item| records.free(allocator, item);
        items.deinit(allocator);
    };

    for (array.items) |item| {
        const text = switch (item) {
            .string => |inner| inner,
            else => return records.failOutcome(
                []const []const u8,
                allocator,
                "expected an array of strings",
                .{},
            ),
        };
        const owned = try records.dupe(allocator, text);
        errdefer records.free(allocator, owned);
        try items.append(allocator, owned);
    }

    const slice = try items.toOwnedSlice(allocator);
    committed = true;
    return .{ .value = slice };
}

fn freeRecordSlice(comptime T: type, allocator: Allocator, slice: *[]T) void {
    for (slice.*) |*item| item.deinit(allocator);
    allocator.free(slice.*);
    slice.* = &.{};
}

/// 记录自身的 `toJson` 生成完整对象文本；这里把它原样嵌进数组。
fn writeRecordRaw(jw: *std.json.Stringify, allocator: Allocator, record: anytype) !void {
    const text = try record.toJson(allocator);
    defer allocator.free(text);

    try jw.beginWriteRaw();
    try jw.writer.writeAll(text);
    jw.endWriteRaw();
}

test "目录线上形状经 json 往返转换" {
    const allocator = std.testing.allocator;
    const text =
        \\{"channels":[{"meta":{"key":"ch-1","schemaVersion":1,"logicalVersion":1,"origin":"center","updatedAt":"2024-01-01T00:00:00Z"},
        \\"name":"main","providerType":"openai","baseUrl":"https://api.example.com",
        \\"keys":[{"index":0,"secret":"sk-x","rpmLimit":0}],"maxConcurrency":8,"status":1,"groups":["default"],"settings":{}}],
        \\"units":[],"groups":[{"name":"default","enabled":true,"multiplier":1.5,"allowedModels":["gpt-4o"]}],
        \\"users":[],"tokens":[],"quotas":[],"prices":[{"model":"gpt-4o","group":"","input_per_m":750000,"output_per_m":1500000,"cache_per_m":0}]}
    ;

    const outcome = try CatalogWire.fromJson(allocator, text);
    switch (outcome) {
        .value => |wire| {
            var owned = wire;
            defer owned.deinit(allocator);

            try std.testing.expectEqual(@as(usize, 1), owned.channels.len);
            try std.testing.expectEqual(@as(usize, 1), owned.groups.len);
            try std.testing.expectEqualStrings("default", owned.groups[0].name);
            try std.testing.expectEqual(@as(usize, 1), owned.prices.len);
            try std.testing.expectEqual(@as(f64, 750000.0), owned.prices[0].input_per_m);

            const encoded = try owned.toJson(allocator);
            defer allocator.free(encoded);
            const again = try CatalogWire.fromJson(allocator, encoded);
            switch (again) {
                .value => |round_trip| {
                    var second = round_trip;
                    defer second.deinit(allocator);
                    try std.testing.expectEqualStrings("ch-1", second.channels[0].meta.key);
                    try std.testing.expectEqual(@as(f64, 1.5), second.groups[0].multiplier);
                },
                .failure => |failure| {
                    defer failure.deinit(allocator);
                    return error.UnexpectedParseFailure;
                },
            }
        },
        .failure => |failure| {
            defer failure.deinit(allocator);
            return error.UnexpectedParseFailure;
        },
    }
}
