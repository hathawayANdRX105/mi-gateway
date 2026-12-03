//! 入站协议词汇：客户端面协议种类，以及请求路径 → 识别出的 URL 形状。
//!
//! 这是入口语法 —— “客户端说的是哪家方言、URL 本身指向什么” —— 不是字节转换
//! （那住在编解码引擎里）。它放在共享面，是因为分类结果必须被每个阶段 crate
//! 读到（gate 需要在 forward 之前拿到路径携带的模型），而执行它的引擎高一层。
//!
//! 解析是纯的、基于段的：按 `/` 切分、丢弃空段、版本段决定方言族。刻意**不做**
//! 子串匹配 —— 旧的路径嗅探只要路径里 `contains("gemini")` 就判 Gemini，会把
//! 仅仅携带这个词的无关路径误分类。

const std = @import("std");
const Allocator = std.mem.Allocator;

/// 客户端请求使用的协议。
pub const ProtocolKind = enum {
    openai,
    anthropic,
    gemini,
    openai_responses,
};

/// 一个被识别的入站数据面 URL 形状。
///
/// 每个请求由 `RequestCtx.fromParts` 构建一次（经 [`RequestPath.parse`]）。
/// 每个变体是一种 URL 方言；[`RequestPath.protocol`] 是形状 → [`ProtocolKind`]
/// 的唯一映射点。四族之外的形状（以及未识别的 `/v1` 操作）折叠到
/// [`RequestPath.Unknown`]，保持 `OpenAI` 处理 —— 与长期以来的兜底行为一致。
pub const RequestPath = union(enum) {
    /// `/v1/chat/completions` —— `OpenAI` Chat Completions。
    chat_completions,
    /// `/v1/responses` —— `OpenAI` Responses。
    responses,
    /// `/v1/messages`（及其子路径，如 `count_tokens`）—— Anthropic Messages。
    messages,
    /// `/v1/models`（及子路径）—— 模型列表；在流水线之外服务，保留为形状以便
    /// 分类对被守卫的路径范围是全函数。
    models,
    /// 指向单个 Gemini 模型资源（`/v1beta/models/{model}[:verb]`，或同样形状挂在
    /// `/v1` 下）。
    ///
    /// Gemini 把模型放在 URL 而不是 body，把流式标志放在动词里
    /// （`:streamGenerateContent`）—— 唯一由路径单独决定流式的入站形状。任何
    /// 冒号动词仍会抽取模型（countTokens 之类都指向同一模型资源）；只有流式
    /// 动词把 `stream` 置真。
    gemini_generate: struct {
        /// `models/{model}` 段里的真实模型名；URL 不指向单个模型时为 null。
        model: ?[]const u8,
        /// 动词是 `:streamGenerateContent` 时为真。
        stream: bool,
    },
    /// 其他 Gemini 方言路径（模型列表、embeddings、更深或更杂的形状如
    /// `/v1beta/models/a/b:generateContent`）：方言已知，但不指向单个模型资源，
    /// 因此不抽取模型。
    gemini_other,
    /// 其他一切，包括 `/v1` 本身 —— 按 `OpenAI` 方言处理。
    unknown,

    /// 按段分类原始请求路径。
    ///
    /// 先归一化掉查询串与尾斜杠，调用方可以直接传原样 URI path。
    ///
    /// 所有权：Gemini 形状携带的模型名复制进 `allocator`；用 [`RequestPath.deinit`]
    /// 释放（Rust 侧 `Self` 拥有 `String`）。
    pub fn parse(allocator: Allocator, raw_path: []const u8) Allocator.Error!RequestPath {
        const path = if (std.mem.indexOfScalar(u8, raw_path, '?')) |index| raw_path[0..index] else raw_path;

        var segments: [4][]const u8 = undefined;
        var stored: usize = 0;
        var total: usize = 0;
        var iterator = std.mem.tokenizeScalar(u8, path, '/');

        // 只保留分类需要的前四段；total 仍统计全部段数，以识别过深的 Gemini 形状。
        while (iterator.next()) |segment| {
            if (stored < segments.len) {
                segments[stored] = segment;
                stored += 1;
            }
            total += 1;
        }

        if (total >= 2 and std.mem.eql(u8, segments[0], "v1")) {
            if (std.mem.eql(u8, segments[1], "messages")) return .messages;
            if (std.mem.eql(u8, segments[1], "responses")) return .responses;
            if (total >= 3 and std.mem.eql(u8, segments[1], "chat") and std.mem.eql(u8, segments[2], "completions")) {
                return .chat_completions;
            }
            // 恰好三段：更深的形状（模型与动词之间多一段）不指向单个模型，
            // 因此不会在 gate 开始消费后产出被污染的模型抽取。
            if (total == 3 and std.mem.eql(u8, segments[1], "models") and isGeminiVerb(segments[2])) {
                return geminiAt(allocator, segments[2]);
            }
            if (std.mem.eql(u8, segments[1], "models")) return .models;
        }

        if (total >= 2 and std.mem.eql(u8, segments[0], "v1beta")) {
            if (total == 3 and std.mem.eql(u8, segments[1], "models")) {
                return geminiAt(allocator, segments[2]);
            }
            return .gemini_other;
        }

        return .unknown;
    }

    /// 这个 URL 形状所属的协议方言。
    pub fn protocol(self: RequestPath) ProtocolKind {
        return switch (self) {
            .messages => .anthropic,
            .responses => .openai_responses,
            .gemini_generate, .gemini_other => .gemini,
            .chat_completions, .models, .unknown => .openai,
        };
    }

    /// 释放 Gemini 形状携带的模型名。
    pub fn deinit(self: *const RequestPath, allocator: Allocator) void {
        switch (self.*) {
            .gemini_generate => |payload| {
                if (payload.model) |model| allocator.free(model);
            },
            else => {},
        }
    }

    /// 结构相等（`GeminiGenerate` 的模型按文本比较）。
    pub fn eql(self: RequestPath, other: RequestPath) bool {
        if (std.meta.activeTag(self) != std.meta.activeTag(other)) return false;
        return switch (self) {
            .gemini_generate => |left| blk: {
                const right = other.gemini_generate;
                break :blk left.stream == right.stream and optionalTextEql(left.model, right.model);
            },
            else => true,
        };
    }
};

fn optionalTextEql(left: ?[]const u8, right: ?[]const u8) bool {
    if (left == null or right == null) return left == null and right == null;

    return std.mem.eql(u8, left.?, right.?);
}

/// 拆分 `models/{model}[:verb]` 段：没有冒号时整段就是模型名；动词决定流式。
fn geminiAt(allocator: Allocator, marker: []const u8) Allocator.Error!RequestPath {
    const colon = std.mem.indexOfScalar(u8, marker, ':');
    const model_part = if (colon) |index| marker[0..index] else marker;
    const verb = if (colon) |index| marker[index + 1 ..] else "";

    return .{ .gemini_generate = .{
        .model = if (model_part.len != 0) try allocator.dupe(u8, model_part) else null,
        .stream = std.mem.eql(u8, verb, "streamGenerateContent"),
    } };
}

/// `models/{model}[:verb]` 段是否指向 generateContent 目标。
/// （`:streamGenerateContent` 不以 `:generateContent` 结尾 —— `:` 锚定版本前缀边界。）
fn isGeminiVerb(marker: []const u8) bool {
    return std.mem.endsWith(u8, marker, ":generateContent") or
        std.mem.endsWith(u8, marker, ":streamGenerateContent");
}

test "解析各类协议族" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { path: []const u8, shape: RequestPath, protocol: ProtocolKind }{
        .{ .path = "/v1/chat/completions", .shape = .chat_completions, .protocol = .openai },
        .{ .path = "/v1/messages", .shape = .messages, .protocol = .anthropic },
        .{ .path = "/v1/messages/count_tokens", .shape = .messages, .protocol = .anthropic },
        .{ .path = "/v1/models", .shape = .models, .protocol = .openai },
        .{ .path = "/v1beta/models", .shape = .gemini_other, .protocol = .gemini },
    };
    for (cases) |case| {
        const parsed = try RequestPath.parse(allocator, case.path);
        defer parsed.deinit(allocator);
        try std.testing.expect(parsed.eql(case.shape));
        try std.testing.expectEqual(case.protocol, parsed.protocol());
    }
}

test "从 url 提取 gemini 模型与 stream 标记" {
    const allocator = std.testing.allocator;
    const parsed = try RequestPath.parse(allocator, "/v1beta/models/gemini-2.5-pro:streamGenerateContent");
    defer parsed.deinit(allocator);
    try std.testing.expectEqualStrings("gemini-2.5-pro", parsed.gemini_generate.model.?);
    try std.testing.expect(parsed.gemini_generate.stream);
    try std.testing.expectEqual(ProtocolKind.gemini, parsed.protocol());
}

const __colocated_test_namespace = @This();

// ---- 从 core/tests/protocol_path.zig 迁入的就近测试 ----
const test_core_tests_protocol_path = struct {
    // `RequestPath.parse` / `protocol` —— 入站 URL 分类。
    //
    // 验收：每个被守卫的数据面路径形状映射到它说的方言；兜底保持 `OpenAI`；Gemini
    // URL 暴露路径携带的模型与流式动词；无关路径不再靠子串运气误分类。

    const std_ct = @import("std");

    const core = @import("root.zig");

    // 用途：用一张表钉住每个已识别族的 shape + dialect 对。
    // 场景：被守卫范围（`/v1*`、`/v1beta*`）的代表性路径。
    // 验收：每个路径解析为期望变体，且 `protocol()` 映射到期望 `ProtocolKind`。
    test "解析各类协议族" {
        const allocator = std_ct.testing.allocator;
        const cases = [_]struct { path: []const u8, shape: RequestPath, protocol: ProtocolKind }{
            .{ .path = "/v1/chat/completions", .shape = .chat_completions, .protocol = .openai },
            .{ .path = "/v1/messages", .shape = .messages, .protocol = .anthropic },
            .{ .path = "/v1/messages/count_tokens", .shape = .messages, .protocol = .anthropic },
            .{ .path = "/v1/models", .shape = .models, .protocol = .openai },
            .{ .path = "/v1beta/models", .shape = .gemini_other, .protocol = .gemini },
        };
        for (cases) |case| {
            const parsed = try RequestPath.parse(allocator, case.path);
            defer parsed.deinit(allocator);
            try std_ct.testing.expect(parsed.eql(case.shape));
            try std_ct.testing.expectEqual(case.protocol, parsed.protocol());
        }
    }

    // 用途：段锚定的回归锁 —— 旧的子串前缀会匹配垃圾续写
    // （`/v1/messages2xyz`、`/v1betafoo`），收紧后的规则不得匹配。
    // 场景：旧 `starts_with`/`contains` 规则会吞掉的近似路径。
    // 验收：垃圾形状走 `[OI]` 兜底；只有空段的路径（入口守卫会在解析器看到
    // 之前 404）仍按段分类。
    test "近似路径回退为兜底分类" {
        const allocator = std_ct.testing.allocator;
        const cases = [_][]const u8{
            // 旧规则：starts_with("/v1/messages") 会匹配这个垃圾。
            "/v1/messages2xyz",
            // 旧规则：starts_with("/v1/responses") 会匹配这个垃圾。
            "/v1/responses2",
            // 旧规则：contains("/v1beta") 会匹配这个垃圾。
            "/v1betafoo",
            // 只有完整的 chat/completions 操作才是那个形状。
            "/v1/chat",
        };
        for (cases) |path| {
            const parsed = try RequestPath.parse(allocator, path);
            defer parsed.deinit(allocator);
            try std_ct.testing.expectEqual(ProtocolKind.openai, parsed.protocol());
        }
        // shape 层也要钉住：放松 chat 分支会翻转这个断言而不动方言。
        const chat = try RequestPath.parse(allocator, "/v1/chat");
        defer chat.deinit(allocator);
        try std_ct.testing.expect(chat.eql(.unknown));
        // 纵深防御：解析器忽略空段；守卫在任何阶段运行前就 404 这个形状，所以分类
        // 永远不会被真正执行。
        const messages = try RequestPath.parse(allocator, "//v1//messages");
        defer messages.deinit(allocator);
        try std_ct.testing.expect(messages.eql(.messages));
    }

    // 用途：Gemini URL 在路径里指向模型，动词决定流式。
    // 场景：`models/{model}:generateContent` 与 `:streamGenerateContent`，以及
    // 没有动词的裸 `models/{model}` 形式。
    // 验收：模型逐字抽出；`stream` 只在流式动词时为真。
    test "从 url 提取 gemini 模型与 stream 标记" {
        const allocator = std_ct.testing.allocator;

        const parsed = try RequestPath.parse(allocator, "/v1beta/models/gemini-2.5-pro:generateContent");
        defer parsed.deinit(allocator);
        try std_ct.testing.expect(parsed.eql(.{ .gemini_generate = .{ .model = "gemini-2.5-pro", .stream = false } }));

        const streaming = try RequestPath.parse(allocator, "/v1beta/models/gemini-2.5-pro:streamGenerateContent");
        defer streaming.deinit(allocator);
        try std_ct.testing.expect(streaming.eql(.{ .gemini_generate = .{ .model = "gemini-2.5-pro", .stream = true } }));
        try std_ct.testing.expectEqual(ProtocolKind.gemini, streaming.protocol());

        const bare = try RequestPath.parse(allocator, "/v1beta/models/gemini-2.5-pro");
        defer bare.deinit(allocator);
        try std_ct.testing.expect(bare.eql(.{ .gemini_generate = .{ .model = "gemini-2.5-pro", .stream = false } }));
    }

    // 用途：模型抽取不得被额外段污染；非 generate 动词仍指向模型资源。
    // 场景：模型与动词之间的垃圾段；`:countTokens` 动词。
    // 验收：被污染的 shape 不抽取模型（`GeminiOther`）；冒号动词形式抽取模型且
    // `stream: false`。
    test "过深的 gemini 路径不提取模型" {
        const allocator = std_ct.testing.allocator;
        const deeper = try RequestPath.parse(allocator, "/v1beta/models/a/b:generateContent");
        defer deeper.deinit(allocator);
        try std_ct.testing.expect(deeper.eql(.gemini_other));

        const count_tokens = try RequestPath.parse(allocator, "/v1beta/models/gemini-2.5-pro:countTokens");
        defer count_tokens.deinit(allocator);
        try std_ct.testing.expect(count_tokens.eql(.{ .gemini_generate = .{ .model = "gemini-2.5-pro", .stream = false } }));
    }

    // 用途：一些中继把 Gemini 方言挂在 `/v1` 下、没有 v1beta 前缀。
    // 场景：`/v1/models/{model}:generateContent` / `:streamGenerateContent`。
    // 验收：由锚定的冒号动词（而非子串运气）判为 Gemini。
    test "v1 路径也识别 gemini 动词" {
        const allocator = std_ct.testing.allocator;
        const parsed = try RequestPath.parse(allocator, "/v1/models/gemini-2.5-pro:streamGenerateContent");
        defer parsed.deinit(allocator);
        try std_ct.testing.expect(parsed.eql(.{ .gemini_generate = .{ .model = "gemini-2.5-pro", .stream = true } }));
        try std_ct.testing.expectEqual(ProtocolKind.gemini, parsed.protocol());
    }

    // 用途：解析对调用方实际传入的 URI 装饰稳健。
    // 场景：已识别路径上的查询串与尾斜杠。
    // 验收：与干净路径相同的分类。
    test "归一化查询串和尾斜杠" {
        const allocator = std_ct.testing.allocator;
        const chat = try RequestPath.parse(allocator, "/v1/chat/completions?alt=genai");
        defer chat.deinit(allocator);
        try std_ct.testing.expect(chat.eql(.chat_completions));

        const messages = try RequestPath.parse(allocator, "/v1/messages/");
        defer messages.deinit(allocator);
        try std_ct.testing.expect(messages.eql(.messages));
    }

    // 用途：收紧规则的回归锁 —— 旧子串嗅探会把任何含 `/v1/`+`gemini` 的路径判为
    // Gemini。
    // 场景：段里带 "gemini" 一词的无关 [OI]/未知路径。
    // 验收：`[OI]` 方言；只有锚定的 Gemini 形状（v1beta 前缀或
    // `:generateContent` 动词）判为 Gemini。
    test "gemini 子串不再误判其他路径" {
        const allocator = std_ct.testing.allocator;
        const cases = [_][]const u8{ "/v1/embeddings-gemini", "/v1/chat/completions", "/v1", "" };
        for (cases) |path| {
            const parsed = try RequestPath.parse(allocator, path);
            defer parsed.deinit(allocator);
            try std_ct.testing.expectEqual(ProtocolKind.openai, parsed.protocol());
        }
    }
};
test {
    std.testing.refAllDecls(test_core_tests_protocol_path);
}
