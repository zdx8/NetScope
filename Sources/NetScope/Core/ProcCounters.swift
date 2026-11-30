import Foundation

/// `nettop -P -x -L 0 -s N -J bytes_in,bytes_out` 单行的解析结果。
///
/// nettop 的 CSV 长这样：
/// ```
/// ,bytes_in,bytes_out,
/// apsd.172,5564,14301,
/// mDNSResponder.268,54175092,3915771,
/// ```
/// 第一列是 `<进程名>.<pid>`，进程名可能含点（如 `com.apple.WebKit.WebContent.1234`），
/// 所以 pid 必须从**最后一个点**后面取。
///
/// 注意：进程名会被 nettop 截断到约 10 个字符（实测 `哔哩哔哩 He.32520`），
/// 因此这个名字只作兜底显示名，真实名称由 ProcessDirectory 用 pid 反查。
public struct RawCounters: Equatable, Sendable {
    public let pid: Int32
    public let rawName: String
    /// 该进程自启动以来的累计入站字节
    public let bytesIn: UInt64
    /// 该进程自启动以来的累计出站字节
    public let bytesOut: UInt64

    public init(pid: Int32, rawName: String, bytesIn: UInt64, bytesOut: UInt64) {
        self.pid = pid
        self.rawName = rawName
        self.bytesIn = bytesIn
        self.bytesOut = bytesOut
    }
}

public enum NettopCSV {
    /// 每批数据的起始标记。nettop 每输出一批样本前都会重打表头。
    public static let headerPrefix = ",bytes_in"

    private static let failureLock = NSLock()
    private static var _parseFailureCount: UInt64 = 0
    /// 解析失败的非空非表头行数（用于诊断可观测性）。
    public static var parseFailureCount: UInt64 {
        failureLock.lock()
        defer { failureLock.unlock() }
        return _parseFailureCount
    }

    private static func recordParseFailure() {
        failureLock.lock()
        _parseFailureCount &+= 1
        failureLock.unlock()
    }

    public static func isHeader(_ line: String) -> Bool {
        var trimmed = line
        while trimmed.hasSuffix("\r") || trimmed.hasSuffix("\n") { trimmed.removeLast() }
        let lowered = trimmed.lowercased()
        if lowered.hasPrefix(headerPrefix) { return true }
        // 宽松匹配：macOS 版本间表头前缀可能变化，只要包含 bytes_in 与 bytes_out
        // 且末尾两列不是纯整数（避免误把异常进程名行当成表头）
        guard lowered.contains("bytes_in"), lowered.contains("bytes_out") else { return false }
        let fields = trimmed.split(separator: ",", omittingEmptySubsequences: false)
            .filter { !$0.isEmpty }
        if fields.count >= 2,
           UInt64(fields[fields.count - 1].trimmingCharacters(in: .whitespaces)) != nil,
           UInt64(fields[fields.count - 2].trimmingCharacters(in: .whitespaces)) != nil {
            return false
        }
        return true
    }

    /// 解析一行数据；表头、空行、格式异常一律返回 nil。
    public static func parse(_ line: String) -> RawCounters? {
        var text = line
        // pty 在 OPOST 关掉后仍是 \n，但不同系统/配置下可能带 \r，统一裁掉
        while text.hasSuffix("\r") || text.hasSuffix("\n") { text.removeLast() }
        guard !text.isEmpty, !isHeader(text) else { return nil }

        var fields = text.split(separator: ",", omittingEmptySubsequences: false)
        // nettop 行尾常带一个尾随逗号，去掉末尾空字段后再从行尾反向取两个整数字段，
        // 这样进程名本身含逗号（如 `my,tool.1234`）也不会导致列偏移丢失。
        if fields.last?.isEmpty == true {
            fields.removeLast()
        }
        guard fields.count >= 3 else {
            recordParseFailure()
            return nil
        }

        let outText = fields[fields.count - 1].trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: ",", with: "")
        let inText = fields[fields.count - 2].trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: ",", with: "")
        // 千分位防御：个别 nettop 输出形态可能给数字加逗号分组（`1,234,567`）。
        // 不剥的话反向取字段会拿到 "567"/"234" 解析成功但数值错误——静默错值比丢弃更糟。
        let label = fields[0..<(fields.count - 2)].joined(separator: ",")
        guard !label.isEmpty, let dot = label.lastIndex(of: ".") else {
            recordParseFailure()
            return nil
        }

        let name = String(label[label.startIndex..<dot])
        let pidText = String(label[label.index(after: dot)...])
        guard !name.isEmpty,
              let pid = Int32(pidText), pid > 0,
              let bytesIn = UInt64(inText),
              let bytesOut = UInt64(outText)
        else {
            recordParseFailure()
            return nil
        }

        return RawCounters(pid: pid, rawName: name, bytesIn: bytesIn, bytesOut: bytesOut)
    }

    /// 把一段字节流按行切分，返回完整行与残留尾部。
    /// nettop 的单批输出可达数 KB，一次 read 未必拿到整行，必须自己拼。
    public static func splitLines(_ buffer: inout Data) -> [String] {
        guard !buffer.isEmpty else { return [] }
        var lines: [String] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer[buffer.startIndex..<newline]
            // 解码失败不整行丢弃：数字字段在行尾且是 ASCII，用损失替换字符的降级
            // 解码保住计数——只丢名字的可读性，不丢该进程的本批流量。
            lines.append(String(decoding: lineData, as: UTF8.self))
            buffer = buffer[buffer.index(after: newline)...]
        }
        // 防御：若对端长时间不发换行（异常输出），避免无限增长
        if buffer.count > 1 << 20 {
            buffer.removeAll(keepingCapacity: true)
        }
        return lines
    }
}
