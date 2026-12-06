//! `gateway-cache` —— 网关数据面的缓存基础设施
//!
//! 一个有界并发存储原语（[`ttl.TtlCache`]），外加响应缓存
//! （[`response.ResponseCache`]，即数据面中“跳过重复 LLM 调用”的那一层）。
//!
//! ## 模块映射
//!
//! | 模块 | 职责 |
//! |---|---|
//! | [`ttl`] | 有界存储原语：容量（条目数或加权大小）、TTL / 空闲超时、命中/未命中计数器。每个网关缓存都基于它。 |
//! | [`response`] | 响应缓存：按隔离范围派生的键、缓存条目、存储/查询，以及单条目和总字节数防护。 |
//!
//! ## 归属规则
//!
//! - 存储原语本身不持有策略：过期语义、值
//!   形状和键派生归各自的功能所有（`gateway-dispatch` 中的粘性绑定、
//!   `gateway-proxy` 中的客户端池，以及这里的响应缓存）。
//! - 响应缓存的查询 / 存储调用点位于 `gateway-forward`；本
//!   crate 从不引用流水线或路由类型。
//! - 消费方横向依赖本 crate（`gateway-*` → `gateway-*`），方向与
//!   `gateway-forward` → `gateway-dispatch` 相同。

const std = @import("std");

pub const ttl = @import("ttl.zig");
pub const response = @import("response.zig");

pub const TtlCache = ttl.TtlCache;
pub const CacheStats = ttl.CacheStats;

pub const cache_key_version = response.cache_key_version;
pub const CacheKey = response.CacheKey;
pub const CacheScope = response.CacheScope;
pub const CachedResponse = response.CachedResponse;
pub const CachedUsage = response.CachedUsage;
pub const ResponseCache = response.ResponseCache;
pub const responseKey = response.responseKey;
pub const responseKeyVersioned = response.responseKeyVersioned;

test {
    std.testing.refAllDecls(@This());

    // 就地测试容器（嵌套 struct 内的 test 声明只有引用容器才会运行）：
    std.testing.refAllDecls(ttl.test_cache_tests_cache);
    std.testing.refAllDecls(response.test_cache_tests_cache);
    std.testing.refAllDecls(response.test_cache_tests_hash_consistency);
}
