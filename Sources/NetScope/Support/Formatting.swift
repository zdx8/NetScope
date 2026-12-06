import Foundation

/// 把字节数格式化成人类可读文本。网络速率统一用 1000 进制
/// （与 macOS 网络面板、路由器、运营商口径一致）。
public enum ByteFormat {
    private static let rateUnits = ["B/s", "KB/s", "MB/s", "GB/s", "TB/s"]
    private static let sizeUnits = ["B", "KB", "MB", "GB", "TB"]

    public static func rate(_ bytesPerSecond: Double) -> String {
        scale(bytesPerSecond, units: rateUnits)
    }

    public static func size(_ bytes: UInt64) -> String {
        scale(Double(bytes), units: sizeUnits)
    }

    /// 需要格式化一个已算好的浮点字节数时用这个重载（避免整数字面量的重载歧义）。
    public static func size(double bytes: Double) -> String {
        scale(bytes, units: sizeUnits)
    }

    /// 菜单栏用的极简形式：`1.2M` / `860K` / `12B`。
    public static func compact(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond.isFinite else { return "—" }
        let value = max(0, bytesPerSecond)
        let suffixes = ["B", "K", "M", "G", "T"]
        var scaled = value
        var index = 0
        while scaled >= 1000, index < suffixes.count - 1 {
            scaled /= 1000
            index += 1
        }
        // 处理四舍五入进位边界（如 999.6 B → 1.0K、999.6 K → 1.0M、9.96 K → 10K）
        if index == 0 {
            let rounded = Int(scaled.rounded())
            if rounded >= 1000 {
                return "1.0K"
            }
            return "\(rounded)B"
        }
        if scaled >= 10 {
            let rounded = Int(scaled.rounded())
            if rounded >= 1000, index < suffixes.count - 1 {
                return "1.0\(suffixes[index + 1])"
            }
            return "\(rounded)\(suffixes[index])"
        }
        let oneDecimal = (scaled * 10).rounded() / 10
        if oneDecimal >= 10 {
            return "10\(suffixes[index])"
        }
        return String(format: "%.1f%@", oneDecimal, suffixes[index])
    }

    private static func scale(_ raw: Double, units: [String]) -> String {
        guard raw.isFinite else { return "—" }
        var scaled = max(0, raw)
        var index = 0
        while scaled >= 1000, index < units.count - 1 {
            scaled /= 1000
            index += 1
        }
        if index == 0 {
            let rounded = Int(scaled.rounded())
            if rounded >= 1000, units.count > 1 {
                return "1.00 \(units[1])"
            }
            return "\(rounded) \(units[0])"
        }
        let digits = scaled >= 100 ? 0 : (scaled >= 10 ? 1 : 2)
        let factor = pow(10.0, Double(digits))
        let rounded = (scaled * factor).rounded() / factor
        if rounded >= 1000, index < units.count - 1 {
            return "1.00 \(units[index + 1])"
        }
        let finalDigits = rounded >= 100 ? 0 : (rounded >= 10 ? 1 : 2)
        return String(format: "%.\(finalDigits)f %@", rounded, units[index])
    }
}

/// 百分比文本的唯一来源：菜单栏徽标、详情面板、提示条都从这里取，
/// 免得「菜单栏显示 100%、面板显示 99%」这种四舍五入不一致。
public enum PercentFormat {
    /// `42%` / `100%`；无数据时给占位破折号，避免徽标塌成空白。
    public static func text(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        return "\(Int(min(max(value, 0), 100).rounded()))%"
    }

    /// 只要数字，不要百分号（用于自拼文案，例如「用户 15%」里的 `15`）。
    public static func number(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        return "\(Int(min(max(value, 0), 100).rounded()))"
    }

    /// 进程占用。与系统占用不同，这里**不钳制到 100**：
    /// 按活动监视器口径，一个进程跑满 8 个核就是 800%。
    /// 低于 10% 时保留一位小数，否则后台进程会全显示成 0%。
    public static func process(_ value: Double) -> String {
        guard value.isFinite else { return "—" }
        let clamped = max(value, 0)
        if clamped < 10 { return String(format: "%.1f%%", clamped) }
        return "\(Int(clamped.rounded()))%"
    }
}
