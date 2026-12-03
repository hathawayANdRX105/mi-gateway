//! `gateway_proxy` —— 出站代理层（Rust `gateway-proxy` 的 Zig 移植）。
//!
//! 三个子职责：
//!
//! | 模块 | 职责 |
//! |---|---|
//! | [`node`] | 节点解析（URL / 分享链接）与出站 HTTP 客户端：直连、HTTP CONNECT、SOCKS5 |
//! | [`pool`] | 节点池：`channel_key → 节点列表` 的原子快照，按优先级分层随机选择 |
//! | [`ssrf`] | 出站地址校验（内网 / 回环 / 保留段拒绝） |
//!
//! ## 与 Rust 侧的差异
//!
//! Rust 用 `reqwest` + `meow-rs` 承担拨号与协议组装；Zig 侧 `node.HttpClient`
//! 手写 CONNECT / SOCKS5 隧道，所以没有 `adapter_for` 这一层（reqwest 的代理
//! 注入点是 Rust 独有的）。`manager.rs`（租约 + 指纹缓存 + 探测）尚未移植：
//! 当前池只做「选节点」，连接复用与健康探测在 forward 落地时补齐。
//!
//! ## 依赖纪律
//!
//! 只依赖 `gateway_core`（节点 / 快照词汇住在那里）。绝不依赖 forward 或
//! pipeline——代理池是被 forward 消费的基础设施，不是它的下游。

const std = @import("std");

pub const node = @import("node.zig");
pub const pool = @import("pool.zig");
pub const ssrf = @import("ssrf.zig");

pub const BasicAuth = node.BasicAuth;
pub const NodeOpts = node.NodeOpts;
pub const ParseError = node.ParseError;
pub const ProxyNode = node.ProxyNode;
pub const ProxyScheme = node.ProxyScheme;
pub const ProxySpec = node.ProxySpec;
pub const HttpClient = node.HttpClient;
pub const connect_timeout_ns = node.connect_timeout_ns;

pub const NodeRef = pool.NodeRef;
pub const ProxyPool = pool.ProxyPool;

pub const ProxySnapshot = @import("gateway_core").proxy.pool.ProxySnapshot;
pub const NodeStats = @import("gateway_core").proxy.pool.NodeStats;

pub const SsrfError = ssrf.SsrfError;
pub const validateUrl = ssrf.validateUrl;
pub const checkIp = ssrf.checkIp;
pub const validateResolved = ssrf.validateResolved;

test {
    std.testing.refAllDecls(@This());
}
