//! 装配配置：启动值、注入组件、运行时旋钮。
//!
//! `crates/gateway-facade/src/config.rs` 的移植。拆分方式相同：
//! [`Config`] 包含构建数据面的所有*值*，[`Components`] 包含消费者注入的所有
//! *实现*，而 [`Context`] 各包含一个。
//!
//! 启动时固定与运行时可变是类型层面的区分，而非注释约定：
//! 运行时不可更改的字段只存在于 [`Config`]，可变子集通过已装配数据面的
//! [`RuntimeKnobs`] 暴露。

const std = @import("std");
const gateway_core = @import("gateway_core");
const gateway_dispatch = @import("gateway_dispatch");
const gateway_gate = @import("gateway_gate");
const gateway_forward = @import("gateway_forward");
const gateway_proxy = @import("gateway_proxy");
const gateway_security = @import("gateway_security");

const Allocator = std.mem.Allocator;

pub const Timeouts = gateway_core.Timeouts;
pub const RetryPolicy = gateway_core.RetryPolicy;
pub const HealthSetting = gateway_core.HealthSetting;
pub const SelectorKind = gateway_core.SelectorKind;
pub const FilterConfig = gateway_security.FilterConfig;
pub const Ledger = gateway_core.Ledger;
pub const PriceTable = gateway_core.PriceTable;
pub const SettleSink = gateway_core.SettleSink;

/// 响应缓存限制。启动时固定：更改后需要重建数据面。
///
/// `max_entry_bytes` 取 4 MiB。上游 Rust 实现里的同名字面量是 1 MiB，
/// 但 LLM 长回答（尤其是带工具调用的大 JSON）经常超过 1 MiB；1 MiB 会让
/// 这些响应全部落到"不缓存"路径，缓存命中率与内存上限都失去意义。
/// 这是有意的偏离，不是移植遗漏。
pub const ResponseCacheTuning = struct {
    ttl_secs: u32 = 300,
    max_total_bytes: u64 = 64 * 1024 * 1024,
    max_entry_bytes: usize = 4 * 1024 * 1024,
};

/// 构建数据面所需的全部值。
pub const Config = struct {
    /// 出站超时。`first_byte_ms` 决定上游停滞时在连接上等待多久后触发故障转移。
    timeouts: Timeouts = .initial,
    /// 分派重试预算的启动值；之后可通过 [`RuntimeKnobs`] 热更新。
    retry_policy: RetryPolicy = .initial,
    /// 渠道健康配置（冷却 / 慢启动）；可热更新。
    health: HealthSetting = .initial,
    /// 窗口化 t-digest 延迟信号。**启动时固定**：挂载该表是结构性操作，
    /// 因此切换开关需要重建数据面。
    digest_enabled: bool = false,
    /// 选择策略。**启动时固定**：选择器只构建一次。
    selector: SelectorKind = .p2c,
    /// 前缀缓存粘性路由。**启动时固定**（原因同上）。
    sticky_enabled: bool = true,
    /// 粘性路由增益。**启动时固定**：选择器在构造时接收该值。
    sticky_boost: f64 = 1.0,
    /// 每渠道 token 预算（TPM）的全局默认值；可热更新。
    /// 适用于未设置 `tpm_limit` 覆盖值的渠道。
    token_tpm_default: u64 = 0,
    /// 每 token 限流：每个窗口的最大请求数；可热更新。
    ratelimit_max_requests: u32 = 1_000,
    /// 每 token 限流：窗口长度（秒）；可热更新。
    ratelimit_window_seconds: u32 = 60,
    /// 全局转发并发闸门容量。**启动时固定**：运行中的信号量无法安全调整大小。
    global_max_concurrency: u32 = 64,
    /// 受信代理地址段（逗号分隔 CIDR）。只有来自这些地址的请求才采信
    /// `x-forwarded-for`；空 = 不信任任何代理（安全默认）。**启动时固定**。
    trusted_proxies: []const u8 = "",
    /// 响应缓存配置（`null` = 未挂载）。**启动时固定**。
    response_cache: ?ResponseCacheTuning = null,
    /// 词过滤配置；空词表使其保持休眠。
    /// **启动时固定**。
    security: FilterConfig = .initial,
};

/// 目录快照的共享句柄。由消费者在启动时加载；重载会将新值写入这些相同实例。
pub const State = struct {
    /// 渠道 / 路由单元分派快照。所有权在构建时转移给分派器。
    dispatch: *gateway_core.Snapshot,
    token_snapshot: gateway_gate.TokenSnapshotHandle,
    user_snapshot: gateway_gate.UserSnapshotHandle,
    group_snapshot: gateway_gate.GroupSnapshotHandle,
    /// 计价快照句柄；`null` = 本形态没有计价消费方。
    pricing_snapshot: ?gateway_gate.PricingSnapshotHandle = null,
    /// 余额快照句柄；`null` = 本形态没有配额消费方。
    quota_snapshot: ?gateway_gate.QuotaSnapshotHandle = null,
    /// 权益快照句柄；`null` = 本形态不消费 Grant。
    grant_snapshot: ?gateway_gate.GrantSnapshotHandle = null,
};

/// 计费注入点：价格表与结算接收器成对安装在转发阶段的结算提交点。
pub const Settle = struct {
    price_table: PriceTable,
    sink: SettleSink,
};

/// 由消费者注入的运行时实现。它们不是配置：一个数据面由一个 [`Config`]
/// 和一个 `Components` 构成。
pub const Components = struct {
    /// 所有需要时间的引擎共用的墙钟和 IO 句柄。
    io: std.Io,
    /// 出站代理池。管理面和数据面共享同一实例；启动行由构建器安装。
    proxies: *gateway_proxy.ProxyPool,
    /// 代理节点行的启动快照。
    proxy_snapshot: gateway_proxy.ProxySnapshot = .{},
    /// 目录快照。
    state: State,
    /// 配额门禁注入点；`null` = 未安装。
    quota_gate: ?*gateway_gate.QuotaGate = null,
    /// 权益门禁注入点；`null` = 未安装（纯组路径）。
    grant_gate: ?*gateway_gate.GrantGate = null,
    /// 结算注入点；`null` = 不收费、不写用量。
    settle: ?Settle = null,
    /// 预扣账本；在无预扣的形态中为 `null`。
    ledger: ?Ledger = null,
    /// 出站执行器。builder 用它构造唯一的 `ForwardStage`；进程只注入实现，
    /// 不注入已装配阶段。
    egress: gateway_forward.Egress,
};

/// 装配输入：一个配置和一组组件。
pub const Context = struct {
    config: Config,
    components: Components,
};

/// 运行时可变值。这些句柄与已装配阶段读取的是相同实例，因此通过这里
/// 重新调参会立即反映到运行中的数据面。
pub const RuntimeKnobs = struct {
    retry_policy: *gateway_core.gate.SharedSnapshot(RetryPolicy),
    health: *gateway_dispatch.MemoryHealthTable,
    rate_limiter: *gateway_gate.RateLimiter,
    token_budget: *gateway_dispatch.TokenBudgetState,

    pub fn retryPolicy(self: *const RuntimeKnobs) RetryPolicy {
        const lease = self.retry_policy.acquire();
        defer lease.release();
        return lease.value.*;
    }

    pub fn setRetryPolicy(self: *RuntimeKnobs, policy: RetryPolicy) Allocator.Error!void {
        const boxed = try self.retry_policy.reserve();
        boxed.* = policy;
        self.retry_policy.publish(boxed);
    }

    pub fn healthSetting(self: *const RuntimeKnobs) HealthSetting {
        return self.health.setting();
    }

    pub fn setHealth(self: *RuntimeKnobs, setting: HealthSetting) void {
        self.health.setConfig(setting);
    }

    pub fn rateLimits(self: *const RuntimeKnobs) struct { max_requests: u32, window_secs: u32 } {
        return self.rate_limiter.limits();
    }

    pub fn setRateLimits(self: *RuntimeKnobs, max_requests: u32, window_secs: u32) void {
        self.rate_limiter.setLimits(max_requests, window_secs);
    }

    pub fn tokenTpmDefault(self: *const RuntimeKnobs) u64 {
        return self.token_budget.globalDefault();
    }

    pub fn setTokenTpmDefault(self: *RuntimeKnobs, value: u64) void {
        self.token_budget.setGlobalDefault(value);
    }
};
