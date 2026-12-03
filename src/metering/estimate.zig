//! Token 估算 —— 上游不给 usage 时的回退。
//!
//! 参考：new-api `usage/estimate_tokens.go`（字符类权重：拉丁/CJK/数字/emoji/数学/
//! URL）。本实现把 emoji/数学/URL 折进单一的 `other` 类。精度目标 ±10%（与 wildtoken
//! 同量级），用于回退而非权威计量。
//!
//! 每个 prompt 估算都携带它的分解（[`PromptEstimate`]）：加权文本总量背后的原始
//! 逐类字符数、单独计费的图像预算，以及是否由 chars/4 原始回退定价。
//! `CalibrationLog` 记录该分解，使权重表能从真实流量重新拟合（issue #20），而不是
//! 只知道聚合总量。
//!
//! ## Zig 侧替换（明示，不静默）
//!
//! Rust 的 `serde_json::Value` 树遍历在 Zig 侧是 `std.json.Value`；JSON 解析统一走
//! [`usage.parseJson`]（serde_json 的适配物）。`serde_json::to_string`（Claude
//! `tool_use` 输入的紧凑序列化）由 `std.json.Stringify` 提供，因此本文件的提取器
//! 需要分配器并把 OOM 作为错误返回（Rust 在此会 abort）。

const std = @import("std");
const Allocator = std.mem.Allocator;

const usage = @import("usage.zig");

/// 权重表（TODO(ferrite-#332, re-anchored: #20) 校准）：latin≈0.25 tok/char，
/// cjk≈0.6，digit≈0.3，other≈1.0 —— 将由真实流量上收集的 `CalibrationLog` 样本重新
/// 拟合（见 `calibration`）。
///
/// 公开是为了让校准拟合把它的 ridge 先验锚在当前表上：样本集从未观察到的类保持当前
/// 校准，而不是塌向 0。
pub const weight_latin: f64 = 0.25;
pub const weight_cjk: f64 = 0.6;
pub const weight_digit: f64 = 0.3;
pub const weight_other: f64 = 1.0;

/// 可计费文本按权重类的字符计数 —— 权重表重新校准所拟合的数据（issue #20）。
pub const TokenClassCounts = struct {
    /// ASCII 字母字符。
    latin: u64 = 0,
    /// CJK 表意文字（U+4E00-9FFF、U+3400-4DBF、U+20000-2A6DF）。
    cjk: u64 = 0,
    /// ASCII 数字。
    digit: u64 = 0,
    /// 其余每个非空白字符（emoji / 数学 / URL 标点折入）。
    other: u64 = 0,

    pub const initial: TokenClassCounts = .{};

    /// 把一条字符串的字符类累加进这些计数。空白被跳过：它从不计费，也从不进入拟合
    /// 基底。
    fn absorb(self: *TokenClassCounts, text: []const u8) void {
        var index: usize = 0;
        while (index < text.len) {
            const length = std.unicode.utf8ByteSequenceLength(text[index]) catch {
                index += 1;
                continue;
            };
            if (index + length > text.len) break;
            const codepoint = std.unicode.utf8Decode(text[index .. index + length]) catch {
                index += 1;
                continue;
            };
            index += length;

            if (isCjk(codepoint)) {
                self.cjk += 1;
            } else if (isAsciiAlphabetic(codepoint)) {
                self.latin += 1;
            } else if (isAsciiDigit(codepoint)) {
                self.digit += 1;
            } else if (!isAsciiWhitespace(codepoint)) {
                self.other += 1;
            }
        }
    }

    /// 当前权重表下这些计数的加权 token 估算。
    ///
    /// u64 → f64 转换对任何现实输入都是精确的：请求体不可能携带超过 2^52 个字符，
    /// 尾数不会耗尽。f64 → u64 转换安全：每一项非负、和有限，`ceil` 得到非负值。
    pub fn weightedTokens(self: TokenClassCounts) u64 {
        const weighted = @as(f64, @floatFromInt(self.cjk)) * weight_cjk +
            @as(f64, @floatFromInt(self.latin)) * weight_latin +
            @as(f64, @floatFromInt(self.digit)) * weight_digit +
            @as(f64, @floatFromInt(self.other)) * weight_other;
        return @trunc(@ceil(weighted));
    }

    pub fn isEmpty(self: TokenClassCounts) bool {
        return self.latin == 0 and self.cjk == 0 and self.digit == 0 and self.other == 0;
    }
};

/// 一条文本字符串的字符类分解：[`estimateTokens`] 与逐体分解（[`PromptEstimate`]）
/// 背后的原语。
pub fn classCounts(text: []const u8) TokenClassCounts {
    var counts = TokenClassCounts{};
    counts.absorb(text);
    return counts;
}

/// 按字符类加权估算 token 数。
///
/// 代价：字符数 O(n)，单趟，无分配。
pub fn estimateTokens(text: []const u8) u64 {
    return classCounts(text).weightedTokens();
}

/// 完整的可计费 prompt 估算：计费总量 + 权重表重新校准（issue #20）所拟合的分解。
///
/// `tokens` 的计费与先前完全一致 —— 逐字符串 ceil 后的类加权文本量加图像预算 ——
/// 所以从裸 `u64` 变成结构体是纯加宽。`classes` 持有原始（未 ceil 的）逐类字符数，
/// `image_tokens` 是固定的提供方预算，`raw_fallback` 标记由 chars/4 路径定价的体；
/// 后者不遵循类模型，被排除在校准拟合之外。
pub const PromptEstimate = struct {
    /// 计费总量：类加权文本 token（逐字符串 ceil，与先前计费一致）加图像预算。
    tokens: u64 = 0,
    /// 所有可计费文本载体上的逐类字符计数。
    classes: TokenClassCounts = .{},
    /// 由解码像素头计费的图像 token（固定提供方预算，绝不类加权）。
    image_tokens: u64 = 0,
    /// 体里没有可识别的可计费字段、由原始 chars/4 回退定价时为真。
    raw_fallback: bool = false,

    pub const initial: PromptEstimate = .{};

    /// 两个估算的逐字段合并：计费总量、类计数与图像预算都相加；`raw_fallback` 是
    /// 粘性或（只有顶层回退路径会置位）。
    pub fn add(self: PromptEstimate, rhs: PromptEstimate) PromptEstimate {
        return .{
            .tokens = self.tokens + rhs.tokens,
            .classes = .{
                .latin = self.classes.latin + rhs.classes.latin,
                .cjk = self.classes.cjk + rhs.classes.cjk,
                .digit = self.classes.digit + rhs.classes.digit,
                .other = self.classes.other + rhs.classes.other,
            },
            .image_tokens = self.image_tokens + rhs.image_tokens,
            .raw_fallback = self.raw_fallback or rhs.raw_fallback,
        };
    }

    /// 逐字段 [`add`] 折叠一个序列；空和为默认值（Rust `Sum` 的对应物）。
    pub fn sum(estimates: []const PromptEstimate) PromptEstimate {
        var total = PromptEstimate{};
        for (estimates) |estimate| total = total.add(estimate);
        return total;
    }
};

/// 单趟为一个文本载体计费：逐字符串的类加权估算（已应用 ceil，与分解前的计费完全
/// 一致）加原始类计数，供校准拟合使用。
fn textEstimate(text: []const u8) PromptEstimate {
    const classes = classCounts(text);
    return .{ .tokens = classes.weightedTokens(), .classes = classes };
}

/// 从已解析的请求体提取可计费 prompt 估算。
///
/// 覆盖翻译后的体能采取的内容承载形状（`translate_request` 在 src == dst 时原样透传
/// 体，所以体通常是客户端自己的 JSON）：
///
/// - `OpenAI` chat / Claude：`messages[].content`（纯字符串，或 parts 数组 —— `text`
///   下的文本块、`content` 下的 `tool_result` 块、`image_url` / Claude `image` 块、
///   `tool_use` 块、`function_call_output` 块）加 Claude 顶层 `system`；
/// - Gemini：`contents[].parts[].text` 与 `systemInstruction.parts[].text`，加
///   `inline_data` 图像部分（每个 258 token）；
/// - `OpenAI` Responses：`input`（字符串，或携带 `content` 的 items）与 `instructions`。
///
/// 工具载体按文本计：`function_call.arguments`、`function_call_output.output`、
/// Claude `tool_use` input（序列化为紧凑 JSON）、Responses `instructions`。
///
/// 图像部分按解码后的像素头（PNG IHDR / JPEG SOF）计费，绝不用完整 base64 负载：
/// `OpenAI` `image_url` detail `low` = 85 固定，`high`/缺省 = 适配到 2048x2048 后
/// 85 + 170 × tiles；Claude `image` = (w*h)/750，每边上限 1568；头无法解码时
/// `OpenAI` 计 85、Claude 计 0。
///
/// 各方言提取器是**相加**而非分派：真实体恰好只带一个方言的键，手工混合键的体因此
/// 被保守地高估 —— 对软预算预占与结算都是安全方向。
///
/// 没找到可计费载体时返回 null（未知形状，或只有空串）；调用方随后应用自己的原始
/// 文本回退。
///
/// 代价：体字节 O(n) —— 一次树遍历；`tool_use` input 的紧凑序列化会分配。
pub fn estimatePromptDetail(allocator: Allocator, body: std.json.Value) Allocator.Error!?PromptEstimate {
    // 各方言提取器相加，手工混合键的请求会保守高估，而不会漏掉任一文本载体。
    var estimate = try messagesTokens(allocator, body);
    estimate = estimate.add(try systemTokens(allocator, body));
    estimate = estimate.add(try geminiTokens(allocator, body));
    estimate = estimate.add(try responsesTokens(allocator, body));
    estimate = estimate.add(try instructionsTokens(allocator, body));

    if (estimate.classes.isEmpty() and estimate.image_tokens == 0) return null;

    // 文本 token 是逐字符串累加的（每个字符串的估算自带 ceil，与分解前的计费完全
    // 一致）；图像预算只并入计费总量一次。
    return PromptEstimate{
        .tokens = estimate.tokens + estimate.image_tokens,
        .classes = estimate.classes,
        .image_tokens = estimate.image_tokens,
        .raw_fallback = estimate.raw_fallback,
    };
}

/// 请求体的 prompt 侧预扫描，供 forward 各阶段使用：发送前的 token 预算估算
/// （`stage.rs`）、结算时的 usage 回退（`stage_telemetry.rs`）与校准侧记录（需要
/// 分解）。
///
/// 代价：一次 UTF-8 检查 + 一次 JSON 解析 + 一次树遍历 = 体字节 O(n)，单次树分配。
/// 非 UTF-8 或非法 JSON ⇒ 零估算。提取出的文本用字符类权重定价；没有可识别可计费
/// 字段的体回退到原始字符数除以 4（混合文本平均约 4 字符/token），并标记
/// `raw_fallback`。
pub fn estimatePromptTokens(allocator: Allocator, adapted_body: []const u8) Allocator.Error!PromptEstimate {
    var parsed = (try usage.parseJson(allocator, adapted_body)) orelse return .{};
    defer parsed.deinit();

    const detail = try estimatePromptDetail(allocator, parsed.value);

    return detail orelse PromptEstimate{
        .tokens = rawLengthTokens(adapted_body),
        .raw_fallback = true,
    };
}

/// 对没有可计费文本形状的体回退：原始字符数除以 4。按字符计数、绝不按字节，CJK
/// 密集的体不会被 3 倍虚增。
///
/// 代价：字符数 O(n)。
pub fn rawLengthTokens(raw: []const u8) u64 {
    var count: u64 = 0;
    var index: usize = 0;
    while (index < raw.len) {
        const length = std.unicode.utf8ByteSequenceLength(raw[index]) catch {
            index += 1;
            count += 1;
            continue;
        };
        if (index + length > raw.len) {
            count += 1;
            break;
        }
        index += length;
        count += 1;
    }
    return count / 4;
}

// ============================================================================
// 方言提取器
// ============================================================================

/// `messages[].content` 上的求和（`OpenAI` chat / Claude 形状；Responses items 走
/// `responsesTokens`，因为它们的文本住在 `input` 下）。
fn messagesTokens(allocator: Allocator, body: std.json.Value) Allocator.Error!PromptEstimate {
    const messages_value = field(body, "messages") orelse return .{};
    const messages = asArray(messages_value) orelse return .{};
    var total = PromptEstimate{};
    for (messages) |message| {
        total = total.add(try messageTokens(allocator, message));
    }
    return total;
}

/// 一条 chat/Claude 消息：可计费内容加任何 `tool_calls` 函数参数。
fn messageTokens(allocator: Allocator, message: std.json.Value) Allocator.Error!PromptEstimate {
    const content = field(message, "content") orelse std.json.Value.null;
    return (try contentTokens(allocator, content))
        .add(openaiToolCallArguments(message))
        .add(legacyFunctionCallArguments(message));
}

/// `OpenAI` 旧版 `message.function_call.arguments` —— 已废弃的单调用形状（被
/// `tool_calls[]` 取代）；它的 arguments 字符串是可计费文本。
fn legacyFunctionCallArguments(message: std.json.Value) PromptEstimate {
    const function_call = field(message, "function_call") orelse return .{};
    const arguments = field(function_call, "arguments") orelse return .{};
    const text = asString(arguments) orelse return .{};
    return textEstimate(text);
}

/// `OpenAI` `message.tool_calls[].function.arguments` —— 每个 arguments 字符串都是可
/// 计费文本。
fn openaiToolCallArguments(message: std.json.Value) PromptEstimate {
    const tool_calls_value = field(message, "tool_calls") orelse return .{};
    const tool_calls = asArray(tool_calls_value) orelse return .{};
    var total = PromptEstimate{};
    for (tool_calls) |call| {
        switch (call) {
            .object => {},
            else => continue,
        }
        const function = field(call, "function") orelse continue;
        const arguments = field(function, "arguments") orelse continue;
        const text = asString(arguments) orelse continue;
        total = total.add(textEstimate(text));
    }
    return total;
}

/// JSON 嵌套上限：超过后按保守下界停止递归，避免恶意请求耗尽工作线程栈。
const max_content_depth: u8 = 32;

/// 一个 `content` 形状的值：纯字符串，或文本位于逐项 `text` 字段里的 parts/blocks
/// 数组。
fn contentTokens(allocator: Allocator, content: std.json.Value) Allocator.Error!PromptEstimate {
    return contentTokensDepth(allocator, content, 0);
}

fn contentTokensDepth(allocator: Allocator, content: std.json.Value, depth: u8) Allocator.Error!PromptEstimate {
    if (depth >= max_content_depth) return .{};
    if (asString(content)) |text| return textEstimate(text);
    return partsTokensDepth(allocator, content, depth);
}

/// parts/blocks 数组：每个对象项估一次（见 [`partTokens`]）。
fn partsTokens(allocator: Allocator, parts: std.json.Value) Allocator.Error!PromptEstimate {
    return partsTokensDepth(allocator, parts, 0);
}

fn partsTokensDepth(allocator: Allocator, parts: std.json.Value, depth: u8) Allocator.Error!PromptEstimate {
    const items = asArray(parts) orelse return .{};
    var total = PromptEstimate{};
    for (items) |item| {
        switch (item) {
            .object => total = total.add(try partTokensDepth(allocator, item, depth + 1)),
            else => {},
        }
    }
    return total;
}

/// 一个 parts 项：`text` 下的文本块、`content` 下的工具输出（Claude
/// `tool_result`）、图像部分（`OpenAI` `image_url`、Claude `image`、Gemini
/// `inline_data`）、Claude `tool_use` input、`OpenAI` `function_call_output` output。
/// 没有可计费载体的项不贡献任何量。
fn partTokens(allocator: Allocator, part: std.json.Value) Allocator.Error!PromptEstimate {
    return partTokensDepth(allocator, part, 0);
}

fn partTokensDepth(allocator: Allocator, part: std.json.Value, depth: u8) Allocator.Error!PromptEstimate {
    if (depth >= max_content_depth) return .{};
    const text_or_content: PromptEstimate = blk: {
        if (field(part, "text")) |text_value| {
            if (asString(text_value)) |text| break :blk textEstimate(text);
        }
        if (field(part, "content")) |content| break :blk try contentTokensDepth(allocator, content, depth + 1);
        break :blk .{};
    };
    var estimate = text_or_content.add(try toolPartTokens(allocator, part));
    estimate.image_tokens += imagePartTokens(part);
    return estimate;
}

/// Claude 顶层 `system`：纯字符串或文本块数组。
fn systemTokens(allocator: Allocator, body: std.json.Value) Allocator.Error!PromptEstimate {
    const system = field(body, "system") orelse return .{};
    return contentTokens(allocator, system);
}

/// Gemini 方言：`contents[].parts[].text` 加 `systemInstruction.parts[].text`。
fn geminiTokens(allocator: Allocator, body: std.json.Value) Allocator.Error!PromptEstimate {
    var total = PromptEstimate{};
    if (field(body, "contents")) |contents_value| {
        if (asArray(contents_value)) |contents| {
            for (contents) |content| {
                const parts = field(content, "parts") orelse continue;
                total = total.add(try partsTokens(allocator, parts));
            }
        }
    }
    if (field(body, "systemInstruction")) |instruction| {
        if (field(instruction, "parts")) |parts| {
            total = total.add(try partsTokens(allocator, parts));
        }
    }
    return total;
}

/// `OpenAI` Responses 方言：`input` 是纯字符串或 items 数组，每项是裸字符串或携带
/// `content` 字段的对象。
fn responsesTokens(allocator: Allocator, body: std.json.Value) Allocator.Error!PromptEstimate {
    const input = field(body, "input") orelse return .{};
    if (asArray(input)) |items| {
        var total = PromptEstimate{};
        for (items) |item| total = total.add(try inputItemTokens(allocator, item));
        return total;
    }
    return contentTokens(allocator, input);
}

/// 一个 Responses `input[]` 项：裸字符串，或带 content 字段的对象。
fn inputItemTokens(allocator: Allocator, item: std.json.Value) Allocator.Error!PromptEstimate {
    if (asString(item)) |text| return textEstimate(text);
    if (field(item, "content")) |content| return contentTokens(allocator, content);
    return .{};
}

/// Responses `instructions` 字段 —— 像 Claude 顶层 `system` 一样计数。
fn instructionsTokens(allocator: Allocator, body: std.json.Value) Allocator.Error!PromptEstimate {
    const instructions = field(body, "instructions") orelse return .{};
    return contentTokens(allocator, instructions);
}

// ============================================================================
// 图像预算
// ============================================================================

/// 由解码后的像素头计费的图像部分，绝不用完整 base64 负载。
fn imagePartTokens(part: std.json.Value) u64 {
    // OpenAI `image_url` 部分：`detail` 在部分上或 `image_url` 内。
    if (field(part, "image_url") != null) return openaiImageTokens(part);
    // Claude `image` 块：base64 负载在 `source.data` 下。
    if (partType(part)) |kind| {
        if (std.mem.eql(u8, kind, "image")) return claudeImageTokens(part);
    }
    // Gemini `inline_data` 图像：每张固定 258 token。
    if (field(part, "inline_data")) |inline_data| {
        if (field(inline_data, "mime_type")) |mime_value| {
            if (asString(mime_value)) |mime| {
                if (std.mem.startsWith(u8, mime, "image/")) return 258;
            }
        }
    }
    return 0;
}

/// `OpenAI` `image_url` 图像 token：`detail: "low"` 固定 85；否则把解码后的尺寸适配
/// 进 2048x2048 后按 85 + 170 × tiles 计。头无法解码时回退到 `low` 的固定 85。
fn openaiImageTokens(part: std.json.Value) u64 {
    const detail: []const u8 = picked: {
        if (field(part, "detail")) |detail_value| {
            if (asString(detail_value)) |text| break :picked text;
        }
        if (field(part, "image_url")) |image_url| {
            if (field(image_url, "detail")) |detail_value| {
                if (asString(detail_value)) |text| break :picked text;
            }
        }
        break :picked "high";
    };
    if (std.mem.eql(u8, detail, "low")) return 85;

    const image_url = field(part, "image_url") orelse return 85;
    const url_value = field(image_url, "url") orelse return 85;
    const url = asString(url_value) orelse return 85;
    const b64 = dataUrlBase64(url) orelse return 85;
    const dimensions = decodeImageHeaderDimensions(b64) orelse return 85;

    const fitted = fitTo2048(dimensions.width, dimensions.height);
    const tiles = @as(u64, ceilDiv(fitted.width, 512)) * @as(u64, ceilDiv(fitted.height, 512));
    return 85 + 170 * tiles;
}

/// Claude `image` 块 token：(w*h)/750，每边上限 1568。头无法解码时计 0。
fn claudeImageTokens(part: std.json.Value) u64 {
    const source = field(part, "source") orelse return 0;
    const data_value = field(source, "data") orelse return 0;
    const b64 = asString(data_value) orelse return 0;
    const dimensions = decodeImageHeaderDimensions(b64) orelse return 0;
    const width = @min(dimensions.width, 1568);
    const height = @min(dimensions.height, 1568);
    return (@as(u64, width) * @as(u64, height)) / 750;
}

/// parts 块里的工具载体：Claude `tool_use` input 与 `OpenAI` `function_call_output`
/// output，各自按文本计。
fn toolPartTokens(allocator: Allocator, part: std.json.Value) Allocator.Error!PromptEstimate {
    const kind = partType(part) orelse return .{};
    if (std.mem.eql(u8, kind, "tool_use")) {
        const input = field(part, "input") orelse return .{};
        const serialized = try serializeCompact(allocator, input);
        defer allocator.free(serialized);
        return textEstimate(serialized);
    }
    if (std.mem.eql(u8, kind, "function_call_output")) {
        const output = field(part, "output") orelse return .{};
        const text = asString(output) orelse return .{};
        return textEstimate(text);
    }
    return .{};
}

/// `serde_json::to_string` 的对应物：紧凑（无空格）序列化一个 JSON 值。
fn serializeCompact(allocator: Allocator, value: std.json.Value) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var stringify: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    // Allocating writer 把 OOM 映射成 `WriteFailed`；还原成分配错误。
    stringify.write(value) catch return error.OutOfMemory;
    return allocator.dupe(u8, out.written());
}

/// 从 `data:` URL 提取 base64 负载。
///
/// 真实 `OpenAI` `image_url` 值是 `data:image/png;base64,iVBORw0KGgo...` 这样的
/// `data:` URL（负载在第一个 `,` 之后）。有些客户端写成
/// `data:image/png;base64:iVBORw0KGgo...`（负载在 `:` 之后）；两者都接受。只有当
/// 媒体类型段声明了 `base64` 时才当作 base64。
fn dataUrlBase64(url: []const u8) ?[]const u8 {
    const rest = stripPrefix(url, "data:") orelse return null;
    const split = splitOnce(rest, ',') orelse splitOnce(rest, ':') orelse return null;
    if (std.mem.indexOf(u8, split.media, "base64") != null) return split.payload;
    return null;
}

const Split = struct { media: []const u8, payload: []const u8 };

/// `str::split_once` 的对应物。
fn splitOnce(text: []const u8, delimiter: u8) ?Split {
    const index = std.mem.indexOfScalar(u8, text, delimiter) orelse return null;
    return .{ .media = text[0..index], .payload = text[index + 1 ..] };
}

/// 只解码足够读图像头的 base64 前缀（最多写满 `out` —— 绝不解码整个负载）。
fn decodeBase64Prefix(s: []const u8, out: []u8) []u8 {
    var length: usize = 0;
    var buffer: [4]u8 = .{ 0, 0, 0, 0 };
    var n: usize = 0;
    for (s) |c| {
        const value = b64Val(c) orelse {
            if (c == '=' or isAsciiWhitespaceByte(c)) continue;
            break;
        };
        buffer[n] = value;
        n += 1;
        if (n == 4) {
            if (length < out.len) {
                out[length] = @truncate((@as(u16, buffer[0]) << 2) | (@as(u16, buffer[1]) >> 4));
                length += 1;
            }
            if (length < out.len) {
                out[length] = @truncate(((@as(u16, buffer[1]) & 0x0f) << 4) | (@as(u16, buffer[2]) >> 2));
                length += 1;
            }
            if (length < out.len) {
                out[length] = @truncate(((@as(u16, buffer[2]) & 0x03) << 6) | buffer[3]);
                length += 1;
            }

            n = 0;
            if (length >= out.len) break;
        }
    }
    return out[0..length];
}

const Dimensions = struct { width: u32, height: u32 };

/// 从解码后的头读 PNG 宽高（IHDR 块，字节 16-23）。
fn pngDimensions(data: []const u8) ?Dimensions {
    if (data.len < 24) return null;
    const signature = "\x89PNG\r\n\x1a\n";
    if (!std.mem.eql(u8, data[0..8], signature)) return null;
    // 只有 PNG 签名不能伪造尺寸：签名后的第一个块必须是 IHDR 块（其 4 字节类型在
    // 偏移 12..16）。
    if (!std.mem.eql(u8, data[12..16], "IHDR")) return null;
    return .{
        .width = readU32Big(data[16..20]),
        .height = readU32Big(data[20..24]),
    };
}

/// 从解码后的头里第一个 JPEG SOF 标记（SOF0/SOF2/…）读宽高。
fn jpegDimensions(data: []const u8) ?Dimensions {
    if (data.len < 4) return null;
    if (!(data[0] == 0xff and data[1] == 0xd8)) return null;
    var index: usize = 2;
    while (index + 3 <= data.len) {
        if (data[index] != 0xff) return null;
        const marker = data[index + 1];
        index += 2;
        while (index < data.len and data[index] == 0xff) index += 1;
        switch (marker) {
            // EOI / SOS -> 熵数据，不会再有 SOF。
            0xd9, 0xda => return null,
            else => {},
        }
        if (index + 2 > data.len) return null;

        const segment_length = (@as(usize, data[index]) << 8) | data[index + 1];
        const is_sof = switch (marker) {
            0xc0, 0xc1, 0xc2, 0xc3, 0xc5, 0xc6, 0xc7, 0xc9, 0xca, 0xcb, 0xcd, 0xce, 0xcf => true,
            else => false,
        };
        if (is_sof and index + 7 <= data.len and segment_length >= 8) {
            const height = (@as(u32, data[index + 3]) << 8) | data[index + 4];
            const width = (@as(u32, data[index + 5]) << 8) | data[index + 6];
            return .{ .width = width, .height = height };
        }

        index = index +| segment_length;
    }
    return null;
}

/// 从 base64 负载解码图像尺寸：先 PNG IHDR，再 JPEG SOF。
fn decodeImageHeaderDimensions(b64: []const u8) ?Dimensions {
    const header_limit: usize = 65536;
    var header: [header_limit]u8 = undefined;
    const data = decodeBase64Prefix(b64, &header);
    return pngDimensions(data) orelse jpegDimensions(data);
}

/// 缩放图像使其最长边适配 2048，然后把每边向下取整到 32 的倍数（`OpenAI` 分块网格）。
fn fitTo2048(width: u32, height: u32) Dimensions {
    // 中间运算用 u64：构造的 PNG 头可以声明到 u32::MAX，u32 里的 `w * 2048` 会回绕
    // （debug panic / release 少计费）。
    const max: u64 = @max(width, height);
    if (max <= 2048) return .{ .width = width, .height = height };

    return .{
        .width = scaleSide(width, max),
        .height = scaleSide(height, max),
    };
}

fn scaleSide(side: u32, max: u64) u32 {
    const scaled: u32 = @intCast((@as(u64, side) * 2048) / max);
    return @max(scaled - scaled % 32, 32);
}

/// 一个 base64 字符 → 它的 6 位值。
fn b64Val(c: u8) ?u8 {
    return switch (c) {
        'A'...'Z' => c - 'A',
        'a'...'z' => c - 'a' + 26,
        '0'...'9' => c - '0' + 52,
        '+' => 62,
        '/' => 63,
        else => null,
    };
}

// ============================================================================
// 小工具
// ============================================================================

fn field(value: std.json.Value, key: []const u8) ?std.json.Value {
    return switch (value) {
        .object => |object| object.get(key),
        else => null,
    };
}

fn asArray(value: std.json.Value) ?[]std.json.Value {
    return switch (value) {
        .array => |array| array.items,
        else => null,
    };
}

fn asString(value: std.json.Value) ?[]const u8 {
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

fn partType(part: std.json.Value) ?[]const u8 {
    const kind = field(part, "type") orelse return null;
    return asString(kind);
}

fn readU32Big(bytes: []const u8) u32 {
    return (@as(u32, bytes[0]) << 24) |
        (@as(u32, bytes[1]) << 16) |
        (@as(u32, bytes[2]) << 8) |
        bytes[3];
}

fn ceilDiv(value: u32, divisor: u32) u32 {
    const quotient = value / divisor;
    return if (value % divisor != 0) quotient + 1 else quotient;
}

/// CJK 表意文字（与 Rust `'\u{4e00}'..='\u{9fff}' | '\u{3400}'..='\u{4dbf}' |
/// '\u{20000}'..='\u{2a6df}'` 一致）。
fn isCjk(codepoint: u21) bool {
    return (codepoint >= 0x4e00 and codepoint <= 0x9fff) or
        (codepoint >= 0x3400 and codepoint <= 0x4dbf) or
        (codepoint >= 0x20000 and codepoint <= 0x2a6df);
}

/// Rust `char::is_ascii_alphabetic`。
fn isAsciiAlphabetic(codepoint: u21) bool {
    if (codepoint > 0x7f) return false;
    const byte: u8 = @intCast(codepoint);
    return (byte >= 'a' and byte <= 'z') or (byte >= 'A' and byte <= 'Z');
}

/// Rust `char::is_ascii_digit`。
fn isAsciiDigit(codepoint: u21) bool {
    if (codepoint > 0x7f) return false;
    const byte: u8 = @intCast(codepoint);
    return byte >= '0' and byte <= '9';
}

/// Rust `char::is_ascii_whitespace`（空格、水平制表、换行、换页、回车 —— 注意
/// **不含** 0x0B 垂直制表，Zig 的 `std.ascii.isWhitespace` 含它）。
fn isAsciiWhitespace(codepoint: u21) bool {
    return codepoint == ' ' or codepoint == '\t' or codepoint == '\n' or
        codepoint == 0x0c or codepoint == '\r';
}

/// base64 解码器里 `c.is_ascii_whitespace()` 的字节版本（同样不含 0x0B）。
fn isAsciiWhitespaceByte(c: u8) bool {
    return isAsciiWhitespace(c);
}

/// `str::strip_prefix` 的对应物（Zig 0.17 std 已无 `std.mem.stripPrefix`）。
fn stripPrefix(text: []const u8, prefix: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, text, prefix)) return null;
    return text[prefix.len..];
}

const __colocated_test_namespace = @This();

// ---- 来自 metering/tests/estimate.zig 的就地测试 ----
const test_metering_tests_estimate = struct {
    // 估算测试 —— token 估算（`tests/estimate.rs` 的逐项平移）。

    const std_ct = @import("std");

    const metering = @import("root.zig");

    const estimate = metering.estimate;

    /// 下面测试用的 base64 编码器（与 Rust 测试同语义；Zig std_ct 的标准表一致）。
    fn toBase64(gpa: std_ct.mem.Allocator, bytes: []const u8) ![]u8 {
        const encoder = std_ct.base64.standard.Encoder;
        const out = try gpa.alloc(u8, encoder.calcSize(bytes.len));
        return @constCast(encoder.encode(out, bytes));
    }

    /// 给定宽高的最小 PNG 头（magic + IHDR）；CRC 是占位。
    fn pngHeader(width: u32, height: u32) [33]u8 {
        var buffer: [33]u8 = undefined;
        @memcpy(buffer[0..8], "\x89PNG\r\n\x1a\n");
        writeU32Big(buffer[8..12], 13);
        @memcpy(buffer[12..16], "IHDR");
        writeU32Big(buffer[16..20], width);
        writeU32Big(buffer[20..24], height);
        @memcpy(buffer[24..29], &[_]u8{ 8, 2, 0, 0, 0 });
        @memset(buffer[29..33], 0);
        return buffer;
    }

    fn writeU32Big(buffer: []u8, value: u32) void {
        buffer[0] = @truncate(value >> 24);
        buffer[1] = @truncate(value >> 16);
        buffer[2] = @truncate(value >> 8);
        buffer[3] = @truncate(value);
    }

    test "hello world 的 token 估算" {
        // 注意：Rust 原测试名为 `estimate_tokens_cjk_text`，但输入 "hello world" 是
        // 11 个拉丁字符；测试断言的是拉丁区间（3）—— 名字沿用原测试，断言不改。
        const text = "hello world"; // 11 个拉丁字符
        const tokens = estimate.estimateTokens(text);
        // 拉丁字符 ≈ 0.25 tok/char → 11 * 0.25 = 2.75 → 向上取整 = 3
        try std_ct.testing.expect(tokens >= 2 and tokens <= 4);
    }

    test "hello 的 token 估算" {
        const text = "hello"; // 5 个拉丁字符
        const tokens = estimate.estimateTokens(text);
        // 拉丁字符 ≈ 0.25 tok/char → 5 * 0.25 = 1.25 → 向上取整 = 2
        try std_ct.testing.expect(tokens >= 1 and tokens <= 3);
    }

    test "混合文本的 token 估算大于零" {
        const tokens = estimate.estimateTokens("hello hello 123");
        try std_ct.testing.expect(tokens > 0);
    }

    test "空文本估算为零 token" {
        try std_ct.testing.expectEqual(@as(u64, 0), estimate.estimateTokens(""));
    }

    // 目的：prompt 估算为实际消息文本计费。
    // 场景：两条纯字符串 OpenAI 消息。
    // 验收：估算等于两条 content 字符串类加权估算之和 —— 提取器读消息内容，不读原始
    // JSON 字节。
    test "prompt 估算提取消息 `content`" {
        const gpa = std_ct.testing.allocator;
        const body =
            \\{"messages":[{"role":"user","content":"hello world"},{"role":"assistant","content":"hi there"}]}
        ;
        const prompt = try estimate.estimatePromptTokens(gpa, body);
        try std_ct.testing.expectEqual(
            estimate.estimateTokens("hello world") + estimate.estimateTokens("hi there"),
            prompt.tokens,
        );
    }

    test "非法 JSON 的 prompt 估算为零" {
        const gpa = std_ct.testing.allocator;
        const prompt = try estimate.estimatePromptTokens(gpa, "not json");
        try std_ct.testing.expectEqual(@as(u64, 0), prompt.tokens);
    }

    test "空请求体的 prompt 估算为零" {
        const gpa = std_ct.testing.allocator;
        const prompt = try estimate.estimatePromptTokens(gpa, "");
        try std_ct.testing.expectEqual(@as(u64, 0), prompt.tokens);
    }

    // 目的：提取器是 JSON 结构感知的，不是字面文本感知的。
    // 场景：一条消息的 content 里恰好含有转义字面量 `"content":"..."` 序列。
    // 验收：估算等于单条解码后 content 字符串的 `estimateTokens` —— 内部字面量不额外
    // 贡献。
    test "`content` 字面量出现在文本中时不重复计数" {
        const gpa = std_ct.testing.allocator;
        const decoded = "say \"content\":\"ignore me\" out loud";
        const body =
            \\{"messages":[{"role":"user","content":"say \"content\":\"ignore me\" out loud"}]}
        ;
        const prompt = try estimate.estimatePromptTokens(gpa, body);
        try std_ct.testing.expectEqual(estimate.estimateTokens(decoded), prompt.tokens);
    }

    // 目的：多模态 prompt 按图像头计费，而不是完整 base64 负载。
    // 场景：`OpenAI` parts 数组 content，一个文本部分和一个携带不可解码 base64 data URL
    // 的 `image_url` 部分。头无法解码，图像按 `low` 固定 85 计，而不是 4000 字符的
    // base64 串。
    // 验收：估算等于文本部分的 `estimateTokens` 加 85。
    test "OpenAI 不可解码图像按 `low` 固定计 85 token" {
        const gpa = std_ct.testing.allocator;
        const payload = try gpa.alloc(u8, 4000);
        defer gpa.free(payload);
        @memset(payload, 'A');
        const body = try std_ct.fmt.allocPrint(
            gpa,
            "{{\"messages\":[{{\"role\":\"user\",\"content\":[{{\"type\":\"text\",\"text\":\"describe this image\"}},{{\"type\":\"image_url\",\"image_url\":{{\"url\":\"data:image/png;base64,{s}\"}}}}]}}]}}",
            .{payload},
        );
        defer gpa.free(body);
        const prompt = try estimate.estimatePromptTokens(gpa, body);
        try std_ct.testing.expectEqual(
            estimate.estimateTokens("describe this image") + 85,
            prompt.tokens,
        );
    }

    // 目的：Gemini 体根本没有 `content` 键；它们的文本住在 `contents[].parts[].text`
    // 加 `systemInstruction`。
    // 场景：一个用户回合（单个 text part）加一条系统指令。
    // 验收：估算等于两段文本加权估算之和。
    test "提取 Gemini `parts` 和系统指令" {
        const gpa = std_ct.testing.allocator;
        const body =
            \\{"contents":[{"role":"user","parts":[{"text":"hello gemini"}]}],"systemInstruction":{"parts":[{"text":"be nice"}]}}
        ;
        const prompt = try estimate.estimatePromptTokens(gpa, body);
        try std_ct.testing.expectEqual(
            estimate.estimateTokens("hello gemini") + estimate.estimateTokens("be nice"),
            prompt.tokens,
        );
    }

    // 目的：`OpenAI` Responses 体把文本放在 `input` 下（字符串形式与 message-items
    // 形式），旧的 `content` 字面扫描器从未匹配到。
    // 场景：两种 Responses 请求形状。
    // 验收：每个估算等于输入文本的加权估算。
    test "提取 Responses `input` 的两种形状" {
        const gpa = std_ct.testing.allocator;
        const plain =
            \\{"input":"tell me a joke"}
        ;
        try std_ct.testing.expectEqual(
            estimate.estimateTokens("tell me a joke"),
            (try estimate.estimatePromptTokens(gpa, plain)).tokens,
        );
        const items =
            \\{"input":[{"role":"user","content":[{"type":"input_text","text":"hi there"}]}]}
        ;
        try std_ct.testing.expectEqual(
            estimate.estimateTokens("hi there"),
            (try estimate.estimatePromptTokens(gpa, items)).tokens,
        );
    }

    // 目的：携带真实 JSON、但没有任何可识别可计费字段的体仍得到保守的尺寸估算，而不是
    // 0（结算不得把真实请求计成免费）。
    // 场景：一个无关 JSON 对象。
    // 验收：估算为原始字符数除以 4 —— 按字符、不按字节，CJK 体不会被 UTF-8 宽度虚增
    // 3 倍。
    test "未知结构按字符数除以 4 回退估算" {
        const gpa = std_ct.testing.allocator;
        const raw = "{\"tool\":\"temperature\",\"settings\":{\"mode\":\"eco\"}}";
        try std_ct.testing.expectEqual(
            @as(u64, @intCast(raw.len)) / 4,
            (try estimate.estimatePromptTokens(gpa, raw)).tokens,
        );
        const cjk = "{\"config\":\"温度设定为二十六度\"}";
        const codepoints = try std_ct.unicode.utf8CountCodepoints(cjk);
        try std_ct.testing.expectEqual(
            @as(u64, @intCast(codepoints)) / 4,
            (try estimate.estimatePromptTokens(gpa, cjk)).tokens,
        );
    }

    // 目的：Claude agentic-loop 体把工具输出放在 `content` 数组的 `tool_result` 块里；
    // 那段文本是可计费 prompt 内容。
    // 场景：透传 Claude 请求，一个 text part 加一个 `tool_result`，其 `content` 是
    // (a) 纯字符串与 (b) 嵌套块数组。
    // 验收：每个估算等于人类文本加工具输出的加权估算。
    test "Claude `tool_result` 块参与 prompt 计费" {
        const gpa = std_ct.testing.allocator;
        const string_result =
            \\{"messages":[{"role":"user","content":[{"type":"text","text":"read the file"},{"type":"tool_result","tool_use_id":"t1","content":"file body here"}]}]}
        ;
        try std_ct.testing.expectEqual(
            estimate.estimateTokens("read the file") + estimate.estimateTokens("file body here"),
            (try estimate.estimatePromptTokens(gpa, string_result)).tokens,
        );
        const nested_result =
            \\{"messages":[{"role":"user","content":[{"type":"text","text":"read the file"},{"type":"tool_result","tool_use_id":"t1","content":[{"type":"text","text":"nested tool output"}]}]}]}
        ;
        try std_ct.testing.expectEqual(
            estimate.estimateTokens("read the file") + estimate.estimateTokens("nested tool output"),
            (try estimate.estimatePromptTokens(gpa, nested_result)).tokens,
        );
    }

    // 目的：Claude 把系统提示放在顶层 `system` 键（纯字符串或文本块数组），旧的字面
    // 扫描器从不计它；新提取器为它计费。
    // 场景：`system` 为 (a) 纯字符串与 (b) 文本块数组的 Claude 请求，各加一条普通消息。
    // 验收：估算等于 system 文本加消息内容的加权估算。
    test "Claude 顶层 `system` 参与 prompt 计费" {
        const gpa = std_ct.testing.allocator;
        const string_system =
            \\{"system":"be terse","messages":[{"role":"user","content":"ping"}]}
        ;
        try std_ct.testing.expectEqual(
            estimate.estimateTokens("be terse") + estimate.estimateTokens("ping"),
            (try estimate.estimatePromptTokens(gpa, string_system)).tokens,
        );
        const block_system =
            \\{"system":[{"type":"text","text":"be terse"}],"messages":[{"role":"user","content":"ping"}]}
        ;
        try std_ct.testing.expectEqual(
            estimate.estimateTokens("be terse") + estimate.estimateTokens("ping"),
            (try estimate.estimatePromptTokens(gpa, block_system)).tokens,
        );
    }

    // 目的：`OpenAI` `image_url` 配 `detail: "low"` 无论大小都固定 85。
    // 场景：一个 text part 加一个 `detail: "low"`、携带可解码 100x100 PNG 头的
    // `image_url` part。
    // 验收：估算等于文本的 `estimateTokens` 加 85。
    test "OpenAI `detail` 为 `low` 的图像计 85 token" {
        const gpa = std_ct.testing.allocator;
        const encoded = try toBase64(gpa, &pngHeader(100, 100));
        defer gpa.free(encoded);
        const body = try std_ct.fmt.allocPrint(
            gpa,
            "{{\"messages\":[{{\"role\":\"user\",\"content\":[{{\"type\":\"text\",\"text\":\"describe this\"}},{{\"type\":\"image_url\",\"detail\":\"low\",\"image_url\":{{\"url\":\"data:image/png;base64:{s}\"}}}}]}}]}}",
            .{encoded},
        );
        defer gpa.free(body);
        try std_ct.testing.expectEqual(
            estimate.estimateTokens("describe this") + 85,
            (try estimate.estimatePromptTokens(gpa, body)).tokens,
        );
    }

    // 目的：`OpenAI` `image_url` detail `high`/缺省按解码 PNG 头计算 85 + 170 × tiles，
    // 绝不用完整 base64 负载。
    // 场景：1024x1024 PNG 头（适配 2048，tiles = ceil(1024/512)^2 = 4）。
    // 验收：估算等于文本的 `estimateTokens` 加 765（85 + 170*4）。
    test "OpenAI `high` 图像按已知 PNG 尺寸计费" {
        const gpa = std_ct.testing.allocator;
        const encoded = try toBase64(gpa, &pngHeader(1024, 1024));
        defer gpa.free(encoded);
        const body = try std_ct.fmt.allocPrint(
            gpa,
            "{{\"messages\":[{{\"role\":\"user\",\"content\":[{{\"type\":\"text\",\"text\":\"describe this\"}},{{\"type\":\"image_url\",\"image_url\":{{\"url\":\"data:image/png;base64:{s}\"}}}}]}}]}}",
            .{encoded},
        );
        defer gpa.free(body);
        try std_ct.testing.expectEqual(
            estimate.estimateTokens("describe this") + 765,
            (try estimate.estimatePromptTokens(gpa, body)).tokens,
        );
    }

    // 目的：Claude `image` 块按 (w*h)/750 计费，每边上限 1568。
    // 场景：1000x750 图像头加一个 text part。
    // 验收：估算等于文本的 `estimateTokens` 加 1000（1000*750/750）。
    test "Claude 图像按已知尺寸计费" {
        const gpa = std_ct.testing.allocator;
        const encoded = try toBase64(gpa, &pngHeader(1000, 750));
        defer gpa.free(encoded);
        const body = try std_ct.fmt.allocPrint(
            gpa,
            "{{\"messages\":[{{\"role\":\"user\",\"content\":[{{\"type\":\"text\",\"text\":\"read this\"}},{{\"type\":\"image\",\"source\":{{\"type\":\"base64\",\"media_type\":\"image/png\",\"data\":\"{s}\"}}}}]}}]}}",
            .{encoded},
        );
        defer gpa.free(body);
        try std_ct.testing.expectEqual(
            estimate.estimateTokens("read this") + 1000,
            (try estimate.estimatePromptTokens(gpa, body)).tokens,
        );
    }

    // 目的：头无法解码的 Claude `image` 块计 0（不猜）。
    // 场景：一个 text part 加一张 base64 不是合法 PNG/JPEG 头的图像。
    // 验收：估算等于纯文本的 `estimateTokens`。
    test "Claude 不可解码图像计零 token" {
        const gpa = std_ct.testing.allocator;
        const body =
            \\{"messages":[{"role":"user","content":[{"type":"text","text":"read this"},{"type":"image","source":{"type":"base64","media_type":"image/png","data":"notanimage"}}]}]}
        ;
        try std_ct.testing.expectEqual(
            estimate.estimateTokens("read this"),
            (try estimate.estimatePromptTokens(gpa, body)).tokens,
        );
    }

    // 目的：`OpenAI` `message.tool_calls[].function.arguments` 按文本计费。
    // 场景：一条 assistant 消息，content 为空，一个 `tool_call` 的 arguments JSON 串
    // 可计费。
    // 验收：估算等于 arguments 字符串的 `estimateTokens`。
    test "OpenAI `tool_calls[].function.arguments` 参与计费" {
        const gpa = std_ct.testing.allocator;
        const body =
            \\{"messages":[{"role":"assistant","content":"","tool_calls":[{"id":"c1","function":{"name":"get_weather","arguments":"{\"city\":\"Paris\"}"}}]}]}
        ;
        try std_ct.testing.expectEqual(
            estimate.estimateTokens("{\"city\":\"Paris\"}"),
            (try estimate.estimatePromptTokens(gpa, body)).tokens,
        );
    }

    // 目的：`OpenAI` `function_call_output.output` 工具输出按文本计费。
    // 场景：一条用户消息，其 content 数组含一个 `function_call_output` 块。
    // 验收：估算等于文本加输出的 `estimateTokens`。
    test "`function_call_output.output` 参与 prompt 计费" {
        const gpa = std_ct.testing.allocator;
        const body =
            \\{"messages":[{"role":"user","content":[{"type":"text","text":"what is the weather"},{"type":"function_call_output","call_id":"c1","output":"22 degrees"}]}]}
        ;
        try std_ct.testing.expectEqual(
            estimate.estimateTokens("what is the weather") + estimate.estimateTokens("22 degrees"),
            (try estimate.estimatePromptTokens(gpa, body)).tokens,
        );
    }

    // 目的：Responses `instructions` 字段像系统提示一样计费。
    // 场景：同时带 `instructions` 与 `input` 的 Responses 体。
    // 验收：估算等于 instructions 加 input 的 `estimateTokens`。
    test "Responses `instructions` 参与 prompt 计费" {
        const gpa = std_ct.testing.allocator;
        const body =
            \\{"instructions":"be helpful","input":"say hi"}
        ;
        try std_ct.testing.expectEqual(
            estimate.estimateTokens("be helpful") + estimate.estimateTokens("say hi"),
            (try estimate.estimatePromptTokens(gpa, body)).tokens,
        );
    }

    // 目的：Gemini `inline_data` 图像每个计 258 token，与大小无关。
    // 场景：一个 Gemini 用户回合，一个 text part 加两个 `inline_data` 图像部分。
    // 验收：估算等于文本的 `estimateTokens` 加 516（2 * 258）。
    test "Gemini `inline_data` 图像每张计 258 token" {
        const gpa = std_ct.testing.allocator;
        const encoded = try toBase64(gpa, &pngHeader(50, 50));
        defer gpa.free(encoded);
        const body = try std_ct.fmt.allocPrint(
            gpa,
            "{{\"contents\":[{{\"role\":\"user\",\"parts\":[{{\"text\":\"hi\"}},{{\"inline_data\":{{\"mime_type\":\"image/png\",\"data\":\"{s}\"}}}},{{\"inline_data\":{{\"mime_type\":\"image/png\",\"data\":\"{s}\"}}}}]}}]}}",
            .{ encoded, encoded },
        );
        defer gpa.free(body);
        try std_ct.testing.expectEqual(
            estimate.estimateTokens("hi") + 516,
            (try estimate.estimatePromptTokens(gpa, body)).tokens,
        );
    }

    // 目的：`classCounts` 沿权重类精确分解一条字符串。
    // 场景：一条带一个拉丁、一个数字、一个 CJK、一个 other 字符加空白的字符串（空白
    // 从不计费）。
    // 验收：计数恰为 (1,1,1,1)，且 `weightedTokens` 等于同一字符串的
    // `estimateTokens` —— ceil(0.25 + 0.3 + 0.6 + 1.0) = 3。
    test "`classCounts` 按权重类别分解字符" {
        const counts = estimate.classCounts("a1你 #");
        try std_ct.testing.expectEqual(
            TokenClassCounts{ .latin = 1, .cjk = 1, .digit = 1, .other = 1 },
            counts,
        );
        try std_ct.testing.expectEqual(counts.weightedTokens(), estimate.estimateTokens("a1你 #"));
        try std_ct.testing.expectEqual(@as(u64, 3), counts.weightedTokens());
    }

    // 目的：prompt 分解跨载体（消息文本、工具参数、图像预算）携带逐类计数，且不改变
    // 计费总量 —— 校准样本能把文本类与图像预算分开。
    // 场景：一条用户消息含一个 text part 与一个 `image_url` part（detail low，头不可
    // 解码 → 固定 85），加一条 assistant `tool_calls` arguments 串。
    // 验收：`tokens` 等于逐字符串估算之和加图像预算；`classes` 等于合并后的逐字符串
    // 计数；`image_tokens` 为 85；`raw_fallback` 为 false。
    test "prompt 估算分解文本、参数和图像预算" {
        const gpa = std_ct.testing.allocator;
        const body =
            \\{"messages":[
            \\    {"role":"user","content":[{"type":"text","text":"abc"},{"type":"image_url","detail":"low","image_url":{"url":"data:image/png;base64,notanimage"}}]},
            \\    {"role":"assistant","content":"","tool_calls":[{"id":"c1","function":{"name":"f","arguments":"12"}}]}
            \\]}
        ;
        const prompt = try estimate.estimatePromptTokens(gpa, body);
        const text = estimate.classCounts("abc");
        const arguments = estimate.classCounts("12");
        try std_ct.testing.expectEqual(
            TokenClassCounts{
                .latin = text.latin + arguments.latin,
                .cjk = text.cjk + arguments.cjk,
                .digit = text.digit + arguments.digit,
                .other = text.other + arguments.other,
            },
            prompt.classes,
        );
        try std_ct.testing.expectEqual(@as(u64, 85), prompt.image_tokens);
        try std_ct.testing.expect(!prompt.raw_fallback);
        try std_ct.testing.expectEqual(
            estimate.estimateTokens("abc") + estimate.estimateTokens("12") + 85,
            prompt.tokens,
        );
    }

    // 目的：没有可识别可计费字段的体被标记 `raw_fallback` 且不携带类分解 —— 校准拟合
    // 排除它。
    // 场景：一个无关 JSON 对象。
    // 验收：`raw_fallback` 为 true，`classes` 为默认（全零），`image_tokens` 为 0，
    // `tokens` 为原始 chars/4 估算。
    test "prompt 回退估算标记 `raw_fallback`" {
        const gpa = std_ct.testing.allocator;
        const raw = "{\"tool\":\"temperature\"}";
        const prompt = try estimate.estimatePromptTokens(gpa, raw);
        try std_ct.testing.expect(prompt.raw_fallback);
        try std_ct.testing.expectEqual(TokenClassCounts.initial, prompt.classes);
        try std_ct.testing.expectEqual(@as(u64, 0), prompt.image_tokens);
        try std_ct.testing.expectEqual(@as(u64, @intCast(raw.len)) / 4, prompt.tokens);
    }

    // 目的：唯一可计费载体是图像的体仍产出估算，且类分解为空 —— 拟合目标随后把整个
    // 上报 prompt 当作图像预算，不留文本信号。
    // 场景：一条消息只含一个 `image_url` part（detail low → 固定 85）。
    // 验收：`tokens` 为 85，`classes` 为默认，`image_tokens` 为 85，`raw_fallback` 为
    // false。
    test "仅含图像的请求体仍生成 prompt 估算" {
        const gpa = std_ct.testing.allocator;
        const body =
            \\{"messages":[{"role":"user","content":[{"type":"image_url","detail":"low","image_url":{"url":"data:image/png;base64,notanimage"}}]}]}
        ;
        const prompt = try estimate.estimatePromptTokens(gpa, body);
        try std_ct.testing.expectEqual(@as(u64, 85), prompt.tokens);
        try std_ct.testing.expectEqual(TokenClassCounts.initial, prompt.classes);
        try std_ct.testing.expectEqual(@as(u64, 85), prompt.image_tokens);
        try std_ct.testing.expect(!prompt.raw_fallback);
    }

    // 目的：单文本载体体的分解恰好是该字符串的类计数，且加权总量复现计费 token ——
    // 拟合对分解与计费估算的基本一致性。
    // 场景：一条 CJK 消息。
    // 验收：`classes` 等于消息文本的 `classCounts`，`tokens` 等于
    // `classes.weightedTokens()`（4 cjk × 0.6 = 2.4 → ceil 3）。
    test "单文本 prompt 的 token 总量与分类计数一致" {
        const gpa = std_ct.testing.allocator;
        const body =
            \\{"messages":[{"role":"user","content":"你好世界"}]}
        ;
        const prompt = try estimate.estimatePromptTokens(gpa, body);
        try std_ct.testing.expectEqual(estimate.classCounts("你好世界"), prompt.classes);
        try std_ct.testing.expectEqual(prompt.classes.weightedTokens(), prompt.tokens);
        try std_ct.testing.expectEqual(@as(u64, 3), prompt.tokens);
    }

    // 边界：超出 2048 的 PNG 头走缩放分支（`fit_to_2048` 的 u64 中间运算）。
    // 100000x50000 → 2048x1024 → tiles 4×2=8 → 85 + 170*8 = 1445。
    test "OpenAI `high` 图像缩放大型 PNG 后计费" {
        const gpa = std_ct.testing.allocator;
        const encoded = try toBase64(gpa, &pngHeader(100_000, 50_000));
        defer gpa.free(encoded);
        const body = try std_ct.fmt.allocPrint(
            gpa,
            "{{\"messages\":[{{\"role\":\"user\",\"content\":[{{\"type\":\"text\",\"text\":\"describe this\"}},{{\"type\":\"image_url\",\"image_url\":{{\"url\":\"data:image/png;base64:{s}\"}}}}]}}]}}",
            .{encoded},
        );
        defer gpa.free(body);
        try std_ct.testing.expectEqual(
            estimate.estimateTokens("describe this") + 1445,
            (try estimate.estimatePromptTokens(gpa, body)).tokens,
        );
    }

    // 边界：Claude 图像每边上限 1568。4000x2000 → 1568x1568 → 1568*1568/750 = 3278。
    test "Claude 图像每边上限为 1568" {
        const gpa = std_ct.testing.allocator;
        const encoded = try toBase64(gpa, &pngHeader(4000, 2000));
        defer gpa.free(encoded);
        const body = try std_ct.fmt.allocPrint(
            gpa,
            "{{\"messages\":[{{\"role\":\"user\",\"content\":[{{\"type\":\"text\",\"text\":\"read this\"}},{{\"type\":\"image\",\"source\":{{\"type\":\"base64\",\"media_type\":\"image/png\",\"data\":\"{s}\"}}}}]}}]}}",
            .{encoded},
        );
        defer gpa.free(body);
        try std_ct.testing.expectEqual(
            estimate.estimateTokens("read this") + 3278,
            (try estimate.estimatePromptTokens(gpa, body)).tokens,
        );
    }
};
test {
    std.testing.refAllDecls(test_metering_tests_estimate);
}
