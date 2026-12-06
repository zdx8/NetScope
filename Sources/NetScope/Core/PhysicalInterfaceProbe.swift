import Foundation
import Darwin

/// 单个物理网卡（`en*`）的 64 位累计字节快照。
public struct PhysicalInterfaceCounters: Equatable, Sendable {
    public let inBytes: UInt64
    public let outBytes: UInt64

    public init(inBytes: UInt64, outBytes: UInt64) {
        self.inBytes = inBytes
        self.outBytes = outBytes
    }
}

/// 物理网卡硬件计数在一个采样周期内的增量与速率。
public struct PhysicalTrafficDelta: Equatable, Sendable {
    public let downPerSecond: Double
    public let upPerSecond: Double
    public let deltaIn: UInt64
    public let deltaOut: UInt64
    public let interval: Double
    public let interfaceCount: Int
    public let isBaseline: Bool
}

/// 直接通过内核路由表 `sysctl(NET_RT_IFLIST2)` 读取物理网卡（`en*`）的 64 位硬件字节计数。
///
/// 相比用第二个 `nettop -t wifi -t wired` 子进程统计总量：
/// 1. 不会漏计短命连接、刚关闭 socket 或首包基线归零的字节（与活动监视器 / `netstat -ibn` 同源）；
/// 2. 采用 `if_data64`（64 位无符号计数），不会像 `getifaddrs` 的 32 位 `if_data` 那样在 4 GB 处回绕；
/// 3. 纯微秒级 syscall，省掉一个常驻 `nettop` 子进程，无 pty 卡死或僵尸进程风险。
public struct PhysicalInterfaceProbe {
    private var baselines: [String: PhysicalInterfaceCounters] = [:]
    private var lastTimestamp: TimeInterval?

    public init() {}

    /// 读取当前所有处于 `IFF_UP | IFF_RUNNING` 状态的物理网卡（`en*`）累计字节。
    /// 返回 nil 表示系统调用失败。
    public static func readSnapshot() -> [String: PhysicalInterfaceCounters]? {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var length: Int = 0
        guard sysctl(&mib, 6, nil, &length, nil, 0) == 0, length > 0 else {
            return nil
        }

        // 预留少量余量，避免两次 sysctl 之间接口列表微增导致 ENOMEM
        var buffer = [UInt8](repeating: 0, count: length + 512)
        var actualLength = buffer.count
        guard sysctl(&mib, 6, &buffer, &actualLength, nil, 0) == 0, actualLength > 0 else {
            return nil
        }

        var result: [String: PhysicalInterfaceCounters] = [:]
        let hdr2Size = MemoryLayout<if_msghdr2>.size
        guard let nlenOffset = MemoryLayout<sockaddr_dl>.offset(of: \sockaddr_dl.sdl_nlen),
              let dataOffset = MemoryLayout<sockaddr_dl>.offset(of: \sockaddr_dl.sdl_data) else {
            return nil
        }

        buffer.withUnsafeBytes { raw in
            var offset = 0
            while offset + 4 <= actualLength {
                let msglen = Int(raw.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
                let msgtype = Int32(raw.loadUnaligned(fromByteOffset: offset + 3, as: UInt8.self))
                guard msglen > 0, offset + msglen <= actualLength else { break }

                if msgtype == RTM_IFINFO2, msglen >= hdr2Size {
                    let hdr2 = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                    let flags = Int32(hdr2.ifm_flags)
                    let isUpRunning = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0
                    let isLoopback = (flags & IFF_LOOPBACK) != 0

                    if isUpRunning && !isLoopback {
                        let dlOffset = offset + hdr2Size
                        if dlOffset + dataOffset <= offset + msglen {
                            let nlen = Int(raw.loadUnaligned(fromByteOffset: dlOffset + nlenOffset, as: UInt8.self))
                            if nlen > 0, dlOffset + dataOffset + nlen <= offset + msglen {
                                let nameBytes = raw[(dlOffset + dataOffset)..<(dlOffset + dataOffset + nlen)]
                                let name = String(decoding: nameBytes, as: UTF8.self)
                                if name.hasPrefix("en") {
                                    result[name] = PhysicalInterfaceCounters(
                                        inBytes: hdr2.ifm_data.ifi_ibytes,
                                        outBytes: hdr2.ifm_data.ifi_obytes
                                    )
                                }
                            }
                        }
                    }
                }
                offset += msglen
            }
        }
        return result
    }

    /// 采样一次并与上次基准做差分（使用单调时钟，免疫墙钟回拨）。系统调用失败返回 nil。
    public mutating func sample(at timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime) -> PhysicalTrafficDelta? {
        guard let snapshot = Self.readSnapshot() else { return nil }
        return ingest(snapshot, at: timestamp)
    }

    /// 注入外部快照做差分（便于离线单测覆盖插拔网卡、计数器回退等边界场景）。
    public mutating func ingest(_ snapshot: [String: PhysicalInterfaceCounters],
                                at timestamp: TimeInterval) -> PhysicalTrafficDelta {
        guard let last = lastTimestamp else {
            baselines = snapshot
            lastTimestamp = timestamp
            return PhysicalTrafficDelta(
                downPerSecond: 0,
                upPerSecond: 0,
                deltaIn: 0,
                deltaOut: 0,
                interval: 1.0,
                interfaceCount: snapshot.count,
                isBaseline: true
            )
        }

        let elapsed = max(timestamp - last, 0.1)
        var totalDeltaIn: UInt64 = 0
        var totalDeltaOut: UInt64 = 0

        for (name, current) in snapshot {
            if let prev = baselines[name],
               current.inBytes >= prev.inBytes,
               current.outBytes >= prev.outBytes {
                totalDeltaIn &+= current.inBytes - prev.inBytes
                totalDeltaOut &+= current.outBytes - prev.outBytes
            }
            // 新出现的网卡或计数回退（接口复位）只建新基准，避免把历史累计当成本周期突发
        }

        baselines = snapshot
        lastTimestamp = timestamp

        return PhysicalTrafficDelta(
            downPerSecond: Double(totalDeltaIn) / elapsed,
            upPerSecond: Double(totalDeltaOut) / elapsed,
            deltaIn: totalDeltaIn,
            deltaOut: totalDeltaOut,
            interval: elapsed,
            interfaceCount: snapshot.count,
            isBaseline: false
        )
    }

    public mutating func reset() {
        baselines.removeAll(keepingCapacity: true)
        lastTimestamp = nil
    }
}
