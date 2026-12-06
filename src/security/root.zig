//! `gateway-security` —— 过滤词扫描
//!
//! 纯过滤逻辑，不包含管线阶段：根据配置中的词表，扫描并替换模型请求
//! 上下文（输入）与响应（输出，包括流式响应）。
//!
//! ## 核心类型
//!
//! - [`scan.WordFilter`]：在真正的 Aho-Corasick 自动机上执行一次性文本过滤，
//!   未匹配时不分配响应体（返回不负责释放的结果）。
//! - [`scan.StreamFilter`]：跨块流式过滤；保留尾部以捕获跨越块边界的词。
//!
//! ## 接线
//!
//! 接线属于 `forward` 域；本 crate 只提供逻辑：
//! - 请求侧：`gateway_forward::stage::ForwardStage::handle` 在读取请求体后
//!   通过 `WordFilter.filter` 传递。
//! - 响应侧（尚未接线；等待后续增强 PR）：
//!   `gateway_forward.stream.pipeChunk` 会将每个块通过
//!   `StreamFilter.push` 传递，并在流结束时调用 `StreamFilter.flush`。
//!
//! ## 配置
//!
//! [`wordlist.FilterConfig`] 是门面 `Config` 上的启动值
//! （`Config::security`）：消费者从自己的配置源构建它，并在装配时交出。
//! 空词表使过滤器保持休眠。

const std = @import("std");

pub const scan = @import("scan.zig");
pub const wordlist = @import("wordlist.zig");

pub const StreamFilter = scan.StreamFilter;
pub const WordFilter = scan.WordFilter;
pub const FilterConfig = wordlist.FilterConfig;

test {
    std.testing.refAllDecls(@This());

    // 就地测试容器（嵌套 struct 内的 test 声明只有引用容器才会运行）：
    std.testing.refAllDecls(scan.test_security_tests_filter);
    std.testing.refAllDecls(wordlist.test_security_tests_filter);
}
