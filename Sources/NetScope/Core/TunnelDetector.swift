import Foundation
import Darwin
import CFNetwork

/// 判断系统当前是否处于「TUN 型 VPN」状态，以及某个进程是不是 VPN 客户端。
///
/// 为什么需要它：nettop 的 per-process 统计是**按 socket 所在接口**归因的。
/// 开着 TUN 型 VPN 时，同一份数据会出现两次——应用在 `utun*` 上的明文（计给应用），
/// 以及客户端加密后在 `en*` 上的密文（计给客户端）。
///
/// 本工具**不删这些行**：VPN 应用显示的是它在物理链路上的真实字节，删掉就是漏统计。
/// 重复计数的根子由总量侧解决——总量只取 `.physical` 通道。这里负责识别状态，
/// 供界面标注「这行的口径和总量不同」。
///
/// 隧道的判据是 `utun*` 上存在 **IPv4 地址**。macOS 会给每个 utun 都发 `fe80::`
/// 链路本地地址（utun0–4 这类系统内部接口就是这样），用 IPv4 能干净地区分。
enum TunnelDetector {
    /// 已知 VPN / 代理客户端。
    /// 宁漏勿错：精确匹配进程名或 bundle identifier（仅对无歧义的厂商名保留子串），
    /// 避免误伤同名开发者工具（如 Warp 终端）。
    private static let exactClientNames: Set<String> = [
        "flclash", "flclashcore", "clash", "clashx", "clash verge", "mihomo", "stash", "surge",
        "shadowrocket", "quantumult", "quantumult x", "tailscale", "wireguard",
        "openvpn", "sing-box", "singbox", "v2ray", "xray", "trojan", "hysteria",
        "cloudflare warp", "cloudflarewarp", "warp-svc", "warpd", "networkserviceproxy"
    ]

    private static let safeSubstringPatterns: [String] = [
        "flclash", "shadowrocket", "quantumult", "tailscale", "wireguard",
        "openvpn", "sing-box", "singbox", "cloudflarewarp", "cloudflare warp",
        "networkserviceproxy", "mihomo", "hysteria"
    ]

    private static let clientBundlePrefixes: [String] = [
        "com.nssurge.", "ws.stash.", "com.stash.", "com.follow.clash",
        "com.metacubex.", "io.tailscale.", "com.wireguard.", "net.openvpn.",
        "com.shadowrocket.", "com.quantumult.", "com.cloudflare.1dot1dot1dot1",
        "com.apple.networkserviceproxy"
    ]

    private static let excludedBundlePrefixes: [String] = [
        "dev.warp."
    ]

    /// 返回带 IPv4 地址的 `utun*` 接口名。
    static func activeTunnelNames() -> [String] {
        var result: [String] = []
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return [] }
        defer { freeifaddrs(first) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }

            let name = String(cString: current.pointee.ifa_name)
            guard name.hasPrefix("utun") else { continue }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_RUNNING) != 0 else { continue }
            guard let address = current.pointee.ifa_addr else { continue }
            guard address.pointee.sa_family == UInt8(AF_INET) else { continue }

            let ipv4 = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            // 0.0.0.0 表示未分配，不算活动隧道
            guard ipv4.sin_addr.s_addr != 0 else { continue }
            if !result.contains(name) { result.append(name) }
        }
        return result
    }

    static func hasActiveTunnel() -> Bool {
        !activeTunnelNames().isEmpty
    }

    /// 系统是否启用了 HTTP / HTTPS / SOCKS / PAC 系统代理。
    /// 仅在系统代理开启时，应用流量才需要经 `127.0.0.1` 回环转发到本机代理端口；
    /// TUN 模式或直连模式下无需采集 `loopback`，否则本机 IPC 会产生大量 1:1 对称假流量。
    static func hasActiveSystemProxy() -> Bool {
        guard let unmanaged = CFNetworkCopySystemProxySettings(),
              let settings = unmanaged.takeRetainedValue() as? [String: Any] else {
            return false
        }
        let flagKeys = [
            kCFNetworkProxiesHTTPEnable as String,
            kCFNetworkProxiesHTTPSEnable as String,
            kCFNetworkProxiesSOCKSEnable as String,
            kCFNetworkProxiesProxyAutoConfigEnable as String
        ]
        for key in flagKeys {
            if let value = settings[key] as? NSNumber, value.intValue != 0 {
                return true
            }
        }
        return false
    }

    /// 进程是否属于已知 VPN 客户端（优先匹配 bundleIdentifier，回退精确进程名及无歧义厂商名匹配）。
    static func isTunnelClient(_ processName: String, bundleIdentifier: String? = nil) -> Bool {
        if let bundleID = bundleIdentifier?.lowercased(), !bundleID.isEmpty {
            if excludedBundlePrefixes.contains(where: { bundleID.hasPrefix($0) }) {
                return false
            }
            if clientBundlePrefixes.contains(where: { bundleID.hasPrefix($0) }) {
                return true
            }
        }
        let lowered = processName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lowered.isEmpty else { return false }
        if exactClientNames.contains(lowered) { return true }
        return safeSubstringPatterns.contains { lowered.contains($0) }
    }
}
