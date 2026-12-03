//! `ssrf` —— SSRF 防护
//!
//! 两类 IP 检查：URL 解析得到的 IP 字面量，以及实际 DNS 解析结果（在拨号前
//! 运行）。域名由调用方解析后再校验；[`validateUrl`] 只覆盖 IP 字面量。
//!
//! IPv4-mapped IPv6（`::ffff:a.b.c.d`）会绕过 loopback 检查，必须拦截。
//! CGNAT（100.64.0.0/10）是保留段，同样必须拦截。
//!
//! Rust 侧 `SsrfError` 是一个带 `Dns(String)` 变体的枚举；Zig 用错误集表达
//! 前五个变体，`Dns` 只表达"没有可校验地址"（无 host / 空地址列表）——端口
//! 搬到 Zig 后错误消息没有消费方，判定语义才是契约。

const std = @import("std");
const IpAddress = std.Io.net.IpAddress;
const Ip4Address = std.Io.net.Ip4Address;
const Ip6Address = std.Io.net.Ip6Address;

/// 保留地址被拒绝的方式。对应 Rust `enum SsrfError`（`Dns(String)` 折叠为
/// `error.Dns`：消息内容不对任何调用方可见）。
pub const SsrfError = error{
    Loopback,
    PrivateIp,
    LinkLocal,
    Multicast,
    Unspecified,
    Dns,
};

/// URL 校验：只检查 IP 字面量；域名必须由调用方做 DNS 解析，再交给
/// [`validateResolved`]。
///
/// `Dns` 表示 URL 没有 host。
pub fn validateUrl(uri: std.Uri) SsrfError!void {
    const host_component = uri.host orelse return error.Dns;
    var buffer: [std.Io.net.HostName.max_len + 2]u8 = undefined;
    const raw = host_component.toRaw(&buffer) catch return error.Dns;
    // `std.Uri` 的 host 分量对 IPv6 保留方括号；去掉后再按字面量解析。
    const text = std.mem.trim(u8, raw, "[]");
    if (text.len == 0) return error.Dns;

    // 字面量立即判定；域名留给拨号前的 DNS 结果复检。
    if (Ip4Address.parse(text, 0)) |ip4| {
        try checkIp(.{ .ip4 = ip4 });
        return;
    } else |_| {}
    if (Ip6Address.parse(text, 0)) |ip6| {
        try checkIp(.{ .ip6 = ip6 });
        return;
    } else |_| {}
    // 域名：这里不做 DNS 解析，调用方在拨号时解析并校验。
    return;
}

/// 单 IP 检查：所有保留段一律拒绝。
///
/// IPv4-mapped IPv6（`::ffff:a.b.c.d`）先还原成 IPv4 再按 IPv4 规则判定——
/// 否则 `::ffff:127.0.0.1` 的 loopback 检查会落空，绕过整套检查。
pub fn checkIp(ip: IpAddress) SsrfError!void {
    const folded = foldMapped(ip);

    if (isLoopback(folded)) return error.Loopback;
    if (isUnspecified(folded)) return error.Unspecified;
    if (isMulticast(folded)) return error.Multicast;
    if (isReserved(folded)) return error.PrivateIp;
    if (isPrivate(folded)) return error.PrivateIp;
    if (isLinkLocal(folded)) return error.LinkLocal;
}

/// 拨号时复检（DNS rebinding 防御）：接收调用方已解析出的地址，返回第一个。
///
/// 任意一个地址落在保留段即返回对应错误；调用方不得拨号。空列表返回
/// `error.Dns`。
pub fn validateResolved(addrs: []const IpAddress) SsrfError!IpAddress {
    for (addrs) |ip| try checkIp(ip);

    if (addrs.len == 0) return error.Dns;

    return addrs[0];
}

/// 把 IPv4-mapped IPv6 折叠为 IPv4；其余原样返回。
fn foldMapped(ip: IpAddress) IpAddress {
    return switch (ip) {
        .ip4 => ip,
        .ip6 => |v6| if (Ip4Address.fromIp6(v6)) |v4| .{ .ip4 = v4 } else ip,
    };
}

fn isLoopback(ip: IpAddress) bool {
    return switch (ip) {
        .ip4 => |v4| v4.bytes[0] == 127,
        .ip6 => |v6| v6.bytes[15] == 1 and std.mem.allEqual(u8, v6.bytes[0..15], 0),
    };
}

fn isUnspecified(ip: IpAddress) bool {
    return switch (ip) {
        // 0.0.0.0/8：全零之外，0/8 的其余地址同样属于 "this network"，不可路由。
        .ip4 => |v4| v4.bytes[0] == 0,
        // :: 与已废弃的 IPv4-compatible `::/96`（`::a.b.c.d`）。
        .ip6 => |v6| blk: {
            const bytes = v6.bytes;
            break :blk std.mem.allEqual(u8, &bytes, 0) or
                std.mem.allEqual(u8, bytes[0..12], 0);
        },
    };
}

fn isMulticast(ip: IpAddress) bool {
    return switch (ip) {
        // 224.0.0.0/4
        .ip4 => |v4| (v4.bytes[0] & 0xf0) == 0xe0,
        // ff00::/8
        .ip6 => |v6| v6.bytes[0] == 0xff,
    };
}

/// 是否私有地址（含 CGNAT 100.64.0.0/10）。
fn isPrivate(ip: IpAddress) bool {
    return switch (ip) {
        .ip4 => |v4| blk: {
            const bytes = v4.bytes;
            const cgnat = bytes[0] == 100 and (bytes[1] & 0xc0) == 64;
            const private = bytes[0] == 10 or
                (bytes[0] == 172 and (bytes[1] & 0xf0) == 16) or
                (bytes[0] == 192 and bytes[1] == 168);
            break :blk cgnat or private;
        },
        // fc00::/7
        .ip6 => |v6| (v6.bytes[0] & 0xfe) == 0xfc,
    };
}

/// 是否链路本地地址。
fn isLinkLocal(ip: IpAddress) bool {
    return switch (ip) {
        .ip4 => |v4| v4.bytes[0] == 169 and v4.bytes[1] == 254,
        // fe80::/10
        .ip6 => |v6| v6.bytes[0] == 0xfe and (v6.bytes[1] & 0xc0) == 0x80,
    };
}

/// 是否其他保留 / 文档 / 基准测试段。
///
/// 这些段不能路由到公网；错误集里没有独立的 `Reserved` 变体，调用方也只需要
/// 「拒绝」，因此按非公网地址归入 `PrivateIp`。
fn isReserved(ip: IpAddress) bool {
    return switch (ip) {
        .ip4 => |v4| blk: {
            const bytes = v4.bytes;
            // 192.0.0.0/24（IETF 协议分配）
            if (bytes[0] == 192 and bytes[1] == 0 and bytes[2] == 0) break :blk true;
            // 192.0.2.0/24（TEST-NET-1）
            if (bytes[0] == 192 and bytes[1] == 0 and bytes[2] == 2) break :blk true;
            // 198.18.0.0/15（基准测试）
            if (bytes[0] == 198 and (bytes[1] & 0xfe) == 18) break :blk true;
            // 198.51.100.0/24（TEST-NET-2）
            if (bytes[0] == 198 and bytes[1] == 51 and bytes[2] == 100) break :blk true;
            // 203.0.113.0/24（TEST-NET-3）
            if (bytes[0] == 203 and bytes[1] == 0 and bytes[2] == 113) break :blk true;
            // 240.0.0.0/4（保留），含 255.255.255.255 受限广播。
            if ((bytes[0] & 0xf0) == 0xf0) break :blk true;
            break :blk false;
        },
        .ip6 => |v6| blk: {
            const bytes = v6.bytes;
            // 64:ff9b::/96（NAT64）
            if (std.mem.eql(u8, bytes[0..12], &.{ 0x00, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0 })) {
                break :blk true;
            }
            // 2002::/16（6to4）
            if (bytes[0] == 0x20 and bytes[1] == 0x02) break :blk true;
            // 100::/64（discard-only）
            if (bytes[0] == 0x01 and bytes[1] == 0x00 and std.mem.allEqual(u8, bytes[2..8], 0)) {
                break :blk true;
            }
            break :blk false;
        },
    };
}

const test_ssrf_tests_check_ip = struct {
    const Case = struct {
        text: []const u8,
        expected: ?SsrfError,
    };

    fn parseIp(text: []const u8) !IpAddress {
        if (Ip4Address.parse(text, 0)) |ip4| return .{ .ip4 = ip4 } else |_| {}
        return .{ .ip6 = try Ip6Address.parse(text, 0) };
    }

    test "checkIp 拒绝回环、未指定、私网、链路本地、组播和保留网段" {
        const cases = [_]Case{
            // loopback / unspecified 语义保持不变
            .{ .text = "127.0.0.1", .expected = error.Loopback },
            .{ .text = "127.255.255.254", .expected = error.Loopback },
            .{ .text = "0.0.0.0", .expected = error.Unspecified },
            .{ .text = "0.1.2.3", .expected = error.Unspecified },
            .{ .text = "0.255.255.255", .expected = error.Unspecified },
            // 私网 / CGNAT
            .{ .text = "10.0.0.1", .expected = error.PrivateIp },
            .{ .text = "172.16.0.1", .expected = error.PrivateIp },
            .{ .text = "192.168.1.1", .expected = error.PrivateIp },
            .{ .text = "100.64.0.1", .expected = error.PrivateIp },
            // 链路本地 / 组播
            .{ .text = "169.254.1.1", .expected = error.LinkLocal },
            .{ .text = "224.0.0.1", .expected = error.Multicast },
            .{ .text = "239.255.255.255", .expected = error.Multicast },
            // 新增 IPv4 保留 / 文档 / 基准段
            .{ .text = "192.0.0.1", .expected = error.PrivateIp },
            .{ .text = "192.0.2.1", .expected = error.PrivateIp },
            .{ .text = "198.18.0.1", .expected = error.PrivateIp },
            .{ .text = "198.19.255.255", .expected = error.PrivateIp },
            .{ .text = "198.51.100.1", .expected = error.PrivateIp },
            .{ .text = "203.0.113.1", .expected = error.PrivateIp },
            .{ .text = "240.0.0.1", .expected = error.PrivateIp },
            .{ .text = "255.255.255.255", .expected = error.PrivateIp },
            // 公网地址与边界外地址仍放行
            .{ .text = "8.8.8.8", .expected = null },
            .{ .text = "1.1.1.1", .expected = null },
            .{ .text = "192.0.1.1", .expected = null },
            .{ .text = "198.17.255.255", .expected = null },
            .{ .text = "198.20.0.1", .expected = null },
            .{ .text = "198.51.99.255", .expected = null },
            .{ .text = "198.51.101.0", .expected = null },
            .{ .text = "203.0.112.255", .expected = null },
            .{ .text = "203.0.114.0", .expected = null },
            // IPv6：loopback / unspecified / private / link-local / multicast
            .{ .text = "::1", .expected = error.Loopback },
            .{ .text = "::", .expected = error.Unspecified },
            .{ .text = "::2", .expected = error.Unspecified },
            .{ .text = "::ffff:127.0.0.1", .expected = error.Loopback },
            .{ .text = "fc00::1", .expected = error.PrivateIp },
            .{ .text = "fe80::1", .expected = error.LinkLocal },
            .{ .text = "ff02::1", .expected = error.Multicast },
            // 新增 IPv6 保留段
            .{ .text = "64:ff9b::1.2.3.4", .expected = error.PrivateIp },
            .{ .text = "2002:0102:0304::1", .expected = error.PrivateIp },
            .{ .text = "100::1", .expected = error.PrivateIp },
            // 公网 IPv6 仍放行
            .{ .text = "2606:4700:4700::1111", .expected = null },
            .{ .text = "2001:4860:4860::8888", .expected = null },
        };

        for (cases) |case| {
            const ip = try parseIp(case.text);
            if (case.expected) |expected| {
                try std.testing.expectError(expected, checkIp(ip));
            } else {
                try checkIp(ip);
            }
        }
    }

    test "validateResolved 拒绝任一保留地址和空地址列表" {
        const addrs = [_]IpAddress{
            .{ .ip4 = try Ip4Address.parse("8.8.8.8", 0) },
            .{ .ip4 = try Ip4Address.parse("192.0.2.1", 0) },
        };
        try std.testing.expectError(error.PrivateIp, validateResolved(&addrs));
        try std.testing.expectError(error.Dns, validateResolved(&[_]IpAddress{}));
    }
};
