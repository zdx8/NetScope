import AppKit
import Combine

struct AppTrafficRow: Identifiable {
    let id: String
    let name: String
    let icon: NSImage?
    let down: Double
    let up: Double
    let isApplication: Bool
    /// 聚合出来的「其他 N 个应用」行，样式略有区别
    let isAggregate: Bool
    /// VPN 客户端：它显示的流量是物理链路上的加密字节，口径与总量一致但与其他应用互为副本
    var isTunnelClient: Bool = false

    var total: Double { down + up }
}

/// 把采样器、差分器、进程目录、用户偏好串起来，向界面暴露一份可直接渲染的快照。
///
/// 两条采样路径：
/// - `appChannel`（`nettop`）—— 提供**应用归属**，默认 `-t external`（系统代理开启时自动附加 `-t loopback`）
/// - `physicalProbe`（`sysctl NET_RT_IFLIST2`）—— 提供**物理网卡硬件总量**，直接读取 `en*` 64 位计数，
///   不重复计入 VPN 加密副本，且不会漏计短命连接或首包，省掉第二个 `nettop` 子进程。
@MainActor
final class MonitorEngine: ObservableObject {
    enum Status: Equatable {
        case starting
        case running
        case paused
        case failed(String)

        var label: String {
            switch self {
            case .starting: return "启动中"
            case .running: return "实时"
            case .paused: return "已暂停"
            case .failed(let reason): return "异常：\(reason)"
            }
        }
    }

    // 供界面渲染
    @Published private(set) var status: Status = .starting
    @Published private(set) var rows: [AppTrafficRow] = []
    @Published private(set) var totalDown: Double = 0
    @Published private(set) var totalUp: Double = 0
    @Published private(set) var sessionDown: UInt64 = 0
    @Published private(set) var sessionUp: UInt64 = 0
    @Published private(set) var history = RateHistory(capacity: 60)
    @Published private(set) var sampleCount = 0
    @Published private(set) var lastSampleAt: Date?
    @Published private(set) var processCount = 0
    /// 当前显示的这批应用里最大的吞吐，用于把进度条归一化
    @Published private(set) var peakRowTotal: Double = 0

    // VPN / 代理相关
    /// 系统存在带 IPv4 地址的 utun 接口
    @Published private(set) var isTunnelActive = false
    @Published private(set) var tunnelNames: [String] = []
    /// 系统代理（HTTP/HTTPS/SOCKS/PAC）是否启用
    @Published private(set) var isSystemProxyActive = false
    /// 总量是否来自物理网卡硬件计数（false 表示已退化为应用通道合计）
    @Published private(set) var isUsingPhysicalTotal = true

    // 历史（分层时间桶持久化：5 分钟 / 30 分钟 / 2 小时）
    /// 当前档位的速率曲线点（每桶累计字节，UI 换算成平均速率）
    @Published private(set) var historySeries: [HistoryStore.SamplePoint] = []
    /// 当前档位时间范围内按应用合计的排行
    @Published private(set) var historyTopApps: [HistoryStore.AppEntry] = []
    /// 当前档位范围的起始 epoch（给 UI 标注「过去 24 小时 / 7 天 / 30 天」）
    @Published private(set) var historyRangeStart: TimeInterval = 0
    /// 历史快照对应的采集时刻（用于稳定计算末桶已流逝时长，避免停留在历史页时分母每秒增长导致衰减）
    @Published private(set) var historySnapshotAt: TimeInterval = 0
    @Published private(set) var historyAvailable = false
    /// `--demo` 模式标志：历史视图用合成数据，`refreshHistory` 据此跳过真实库读取
    private var demoLoaded = false
    private var historyLoadGen: UInt64 = 0
    private var pendingRestartWork: DispatchWorkItem?

    private let appChannel = TrafficChannel(scope: .external)
    private var physicalProbe = PhysicalInterfaceProbe()
    private var physicalTimer: Timer?
    private var physicalSampleCount = 0
    private var physicalConsecutiveFailures = 0
    private let directory = ProcessDirectory()
    private let settings: Settings
    private let alertCenter = AlertCenter()
    private let historyStore: HistoryStore?
    /// CPU / 内存采样。生命周期跟随引擎：暂停时一起停，避免「暂停后曲线还在动」。
    let systemLoad = SystemLoadMonitor()
    private var cancellables: Set<AnyCancellable> = []

    private var watchdog: Timer?
    private var isPaused = false
    private var currentInterval = 1
    /// 诊断用：headless 自检打印实际生效的采样间隔
    var effectiveInterval: Int { currentInterval }
    private var batchesSincePrune = 0

    private var lastAppRestartAt = Date.distantPast
    private var lastTunnelCheck = Date.distantPast
    private var physicalProbeAbandoned = false

    init(settings: Settings = .shared,
         requestNotificationPermission: Bool = true,
         historyPath: String? = HistoryStore.defaultPath()) {
        self.settings = settings
        self.historyStore = historyPath.flatMap { HistoryStore(path: $0) }
        self.historyAvailable = historyStore != nil
        // headless 自检不请求通知权限，避免在无人值守时弹出系统授权对话框
        if settings.alertsEnabled && requestNotificationPermission {
            alertCenter.requestAuthorizationIfNeeded()
        }
        observeSettings()
    }

    var isPausedNow: Bool { isPaused }

    // MARK: - 生命周期

    func start() {
        isPaused = false
        physicalProbeAbandoned = false
        physicalConsecutiveFailures = 0
        refreshTunnelState(force: true)
        launchChannels()
        systemLoad.start(interval: settings.sampleInterval)
        startWatchdog()
    }

    func stop() {
        // 置 isPaused：挡住 observeSettings 里挂起的防抖重启——
        // shutdown 后若恰逢间隔变更，否则会重新 spawn nettop 再退出（孤儿进程）。
        // togglePause 的恢复路径走 start()，会置回 false，语义兼容。
        isPaused = true
        pendingRestartWork?.cancel()
        pendingRestartWork = nil
        watchdog?.invalidate()
        watchdog = nil
        appChannel.stop()
        stopPhysicalTimer()
        systemLoad.stop()
        historyStore?.flush(force: true)
        status = .paused
    }

    /// 退出前调用：停采样并关闭数据库，保证 WAL 落盘。
    func shutdown() {
        stop()
        historyStore?.close()
    }

    /// 读取历史统计（面板打开 / 档位切换时调用）。
    ///
    /// 默认走后台串行队列异步落盘并查询，避免在主线程 `queue.sync` 阻塞面板弹出；
    /// 离屏渲染等同步入口可传 `synchronous: true`。
    func refreshHistory(range: HistoryStore.Granularity, synchronous: Bool = false) {
        guard !demoLoaded else {
            loadDemoHistory(range)
            return
        }
        guard let historyStore else { return }
        historyLoadGen &+= 1
        let gen = historyLoadGen
        let points = range.displayPoints

        if synchronous {
            historyStore.flush(force: true)
            let now = Date()
            let series = historyStore.series(range, points: points, now: now)
            historySeries = series
            historySnapshotAt = now.timeIntervalSince1970
            guard let start = series.first?.time else {
                historyRangeStart = 0
                historyTopApps = []
                return
            }
            historyRangeStart = start
            historyTopApps = historyStore.topApps(range, since: start, now: now)
            return
        }

        historyStore.loadSnapshotAsync(range, points: points) { [weak self] series, topApps, snapshotAt in
            Task { @MainActor [weak self] in
                guard let self, !self.demoLoaded, self.historyLoadGen == gen else { return }
                self.historySeries = series
                self.historySnapshotAt = snapshotAt
                if let start = series.first?.time {
                    self.historyRangeStart = start
                    self.historyTopApps = topApps
                } else {
                    self.historyRangeStart = 0
                    self.historyTopApps = []
                }
            }
        }
    }

    func togglePause() {
        if isPaused || status == .paused {
            start()
        } else {
            isPaused = true
            pendingRestartWork?.cancel()
            pendingRestartWork = nil
            // 清掉告警连续计数：暂停期间的计数残留会在恢复后第一拍凑满，
            // 弹出一个「暂停前就该弹」的旧告警。
            alertCenter.reset()
            watchdog?.invalidate()
            watchdog = nil
            appChannel.stopAsync()
            stopPhysicalTimer()
            systemLoad.stop()
            status = .paused
        }
    }

    /// 清空本次会话的累计与曲线，不动采样。
    func resetSession() {
        sessionDown = 0
        sessionUp = 0
        history.clear()
        systemLoad.resetHistory()
    }

    private func desiredAppScope() -> InterfaceScope {
        if settings.physicalOnlyList {
            return .physical
        }
        // 仅在系统代理开启时附加 loopback，避免直连/TUN 模式下把本机 IPC 记成 1:1 假流量
        return isSystemProxyActive ? .externalWithLoopback : .external
    }

    private func launchChannels() {
        currentInterval = settings.sampleInterval
        status = sampleCount == 0 ? .starting : .running

        let listScope = desiredAppScope()

        appChannel.onBatch = { [weak self] delta, processCount in
            self?.applyApps(delta: delta, processCount: processCount)
        }
        appChannel.onFailure = { [weak self] reason in
            self?.handleAppFailure(reason)
        }
        appChannel.start(interval: currentInterval, scope: listScope)

        startPhysicalTimer(interval: currentInterval)
    }

    private func startPhysicalTimer(interval: Int) {
        stopPhysicalTimer()
        guard !physicalProbeAbandoned else { return }
        physicalProbe.reset()
        // 立刻采一次建立基线，第一拍后即输出真实硬件速率
        _ = physicalProbe.sample()
        let timer = Timer(timeInterval: TimeInterval(max(1, interval)), repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.samplePhysicalInterface()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        physicalTimer = timer
    }

    private func stopPhysicalTimer() {
        physicalTimer?.invalidate()
        physicalTimer = nil
    }

    private func samplePhysicalInterface() {
        guard !isPaused else { return }
        guard let delta = physicalProbe.sample() else {
            physicalConsecutiveFailures += 1
            if physicalConsecutiveFailures >= 5 {
                abandonPhysicalProbe()
            }
            return
        }
        physicalConsecutiveFailures = 0
        physicalSampleCount += 1
        if !isUsingPhysicalTotal { isUsingPhysicalTotal = true }
        guard !delta.isBaseline else { return }
        updateTotals(down: delta.downPerSecond,
                     up: delta.upPerSecond,
                     deltaIn: delta.deltaIn,
                     deltaOut: delta.deltaOut)
    }

    // MARK: - 采样入库

    private func applyApps(delta: BatchDelta, processCount: Int) {
        guard !isPaused else { return }
        if status == .starting { status = .running }

        var keyByPID: [Int32: String] = [:]
        var identityByKey: [String: ProcessIdentity] = [:]
        for row in delta.processes {
            let identity = directory.identity(for: row.pid, rawName: row.rawName)
            keyByPID[row.pid] = identity.key
            identityByKey[identity.key] = identity
        }

        // 仅在非「仅物理网卡」模式下、且活动隧道或系统代理存在时剔除转发型代理 / VPN 客户端：
        // 在 `.physical` 模式下物理网卡上的隧道流量只归属给客户端本身，继续剔除会让列表空白并漏记历史。
        let filterTunnelClients = !settings.physicalOnlyList && (isTunnelActive || isSystemProxyActive)
        let candidates = delta.processes.filter { row in
            guard filterTunnelClients,
                  let key = keyByPID[row.pid],
                  let identity = identityByKey[key] else { return true }
            return !TunnelDetector.isTunnelClient(identity.displayName,
                                                  bundleIdentifier: identity.bundleIdentifier)
        }

        let merged = AppAggregation.merge(candidates) { keyByPID[$0.pid] ?? $0.rawName }
        // 只保留本周期真有流量的条目。nettop 会把「持着 socket 但从没传过数据」的进程
        // 一并列出（实测 32 个进程里 16 个是 0 B/s），全列出来只会把真正占带宽的应用挤下去。
        let active = merged.filter { $0.downPerSecond + $0.upPerSecond > 0 }
        let limit = settings.maxVisibleRows

        var built: [AppTrafficRow] = []
        built.reserveCapacity(min(active.count, limit) + 1)
        for total in active.prefix(limit) {
            guard let identity = identityByKey[total.id] else { continue }
            built.append(AppTrafficRow(
                id: total.id,
                name: identity.displayName,
                icon: identity.icon,
                down: total.downPerSecond,
                up: total.upPerSecond,
                isApplication: identity.isApplication,
                isAggregate: false,
                isTunnelClient: isTunnelActive && TunnelDetector.isTunnelClient(identity.displayName,
                                                                                  bundleIdentifier: identity.bundleIdentifier)
            ))
        }

        if active.count > limit {
            let remainder = active.dropFirst(limit)
            let down = remainder.reduce(0.0) { $0 + $1.downPerSecond }
            let up = remainder.reduce(0.0) { $0 + $1.upPerSecond }
            built.append(AppTrafficRow(
                id: "__aggregate__",
                name: "其他 \(remainder.count) 个进程",
                icon: nil,
                down: down,
                up: up,
                isApplication: false,
                isAggregate: true
            ))
        }

        rows = built
        peakRowTotal = built.map(\.total).max() ?? 0
        self.processCount = processCount

        // 历史：按应用累计本周期增量（无论是否开启仅物理网卡模式都持续落盘，避免静默停写）
        if let historyStore {
            var entries: [HistoryStore.AppEntry] = []
            entries.reserveCapacity(merged.count)
            for total in merged where total.deltaIn > 0 || total.deltaOut > 0 {
                let name = identityByKey[total.id]?.displayName ?? total.id
                entries.append(HistoryStore.AppEntry(key: total.id, name: name,
                                                     bytesIn: total.deltaIn, bytesOut: total.deltaOut))
            }
            if !entries.isEmpty { historyStore.record(entries) }
        }

        // 告警：只喂当前活跃的条目，避免 0 流量进程把连续计数表撑大
        if settings.alertsEnabled {
            let candidates = active.map { total in
                AlertCenter.Candidate(key: total.id,
                                      name: identityByKey[total.id]?.displayName ?? total.id,
                                      rate: total.downPerSecond + total.upPerSecond)
            }
            alertCenter.evaluate(candidates, threshold: settings.alertThresholdMBps * 1_000_000)
        } else {
            alertCenter.reset()
        }

        // 物理通道不可用时，总量退化为全接口合计（此时无法区分 VPN 加密开销；
        // 应用通道含 loopback，退化总量会掺入少量本机 IPC 字节，边缘场景可接受）
        if !isUsingPhysicalTotal {
            updateTotals(down: delta.totalInPerSecond,
                         up: delta.totalOutPerSecond,
                         deltaIn: delta.totalInDelta,
                         deltaOut: delta.totalOutDelta)
        }

        // 定期清理已退出进程的缓存，避免长跑后字典膨胀
        batchesSincePrune += 1
        if batchesSincePrune >= 30 {
            batchesSincePrune = 0
            directory.prune(keeping: Set(delta.processes.map(\.pid)))
            // 顺带按保留期清理历史桶（5 分钟层 26h / 30 分钟层 8.5 天 / 2 小时层 31.5 天）
            historyStore?.prune()
        }
    }

    private func updateTotals(down: Double, up: Double, deltaIn: UInt64, deltaOut: UInt64) {
        totalDown = down
        totalUp = up
        sessionDown &+= deltaIn
        sessionUp &+= deltaOut
        history.append(down: down, up: up)
        sampleCount += 1
        lastSampleAt = Date()
    }

    // MARK: - VPN 与系统代理状态

    private func refreshTunnelState(force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastTunnelCheck) >= 30 else { return }
        lastTunnelCheck = now

        let names = TunnelDetector.activeTunnelNames()
        if names != tunnelNames {
            tunnelNames = names
            isTunnelActive = !names.isEmpty
        }

        let proxyActive = TunnelDetector.hasActiveSystemProxy()
        if proxyActive != isSystemProxyActive {
            isSystemProxyActive = proxyActive
            // 非启动首次探测时，若代理状态改变且未锁死仅物理网卡，切换应用通道是否附带 loopback
            if !force, !isPaused, !settings.physicalOnlyList {
                let target = desiredAppScope()
                if appChannel.scope != target {
                    appChannel.restart(scope: target)
                }
            }
        }
    }

    // MARK: - 故障自愈

    private func handleAppFailure(_ reason: String) {
        if appChannel.consecutiveFailures >= 5 {
            status = .failed(reason)
            watchdog?.invalidate()
            watchdog = nil
            stopPhysicalTimer()
            systemLoad.stop()
        }
    }

    private func startWatchdog() {
        watchdog?.invalidate()
        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.checkHealth()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
    }

    private func checkHealth() {
        guard !isPaused else { return }
        refreshTunnelState()

        let now = Date()
        // 主通道沉默 → 重建子进程（5 秒节流，避免看门狗每 2 秒反复重启）
        if appChannel.isStalled, now.timeIntervalSince(lastAppRestartAt) > 5 {
            lastAppRestartAt = now
            appChannel.restart()
        }
    }

    private func abandonPhysicalProbe() {
        physicalProbeAbandoned = true
        isUsingPhysicalTotal = false
        stopPhysicalTimer()
        NSLog("NetScope: 物理网卡硬件计数不可用，总量退化为应用通道合计")
    }

    /// 供无界面自检使用：等待若干个样本。
    func waitForSamples(_ target: Int, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        let startedAt = Date()
        var lastReported = -1
        while Date() < deadline {
            // 诊断输出：批次到达时刻与双通道计数——「样本数不够」时先看这两条曲线
            if sampleCount != lastReported {
                let t = String(format: "%.1f", Date().timeIntervalSince(startedAt))
                print("  [样本] t=\(t)s count=\(sampleCount) appChannel=\(appChannel.sampleCount) physical=\(physicalSampleCount)")
                lastReported = sampleCount
            }
            if sampleCount >= target { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        return sampleCount >= target
    }

    /// 仅供界面验收（`--demo`）：注入一组确定性的合成数据，覆盖
    /// 「曲线铺满 + 列表满档 + 含聚合行 + 超长应用名 + GB 级累计」这些
    /// 只有真实运行一分钟后才会出现的状态。正常路径不会走到这里。
    func loadDemoData(tunnelActive: Bool = false) {
        // 先停掉真实采样通道与看门狗，防止渲染多张截图期间真实流量覆盖演示数据
        isPaused = true
        watchdog?.invalidate()
        watchdog = nil
        appChannel.stop()
        stopPhysicalTimer()
        systemLoad.stop()

        var demo = RateHistory(capacity: history.capacity)
        let slots = history.capacity
        for index in 0..<slots {
            let phase = Double(index) / Double(max(slots - 1, 1))
            let wave = 0.35 + 0.65 * (sin(phase * .pi * 3.1 - 1.2) + 1) / 2
            let tail = phase > 0.72 ? (phase - 0.72) / 0.28 * 0.55 : 0
            demo.append(down: (wave + tail) * 2_400_000,
                        up: (0.28 + 0.3 * (cos(phase * .pi * 2.2) + 1) / 2) * 330_000)
        }
        history = demo

        func appIcon(_ path: String) -> NSImage? {
            FileManager.default.fileExists(atPath: path)
                ? NSWorkspace.shared.icon(forFile: path)
                : nil
        }

        rows = [
            AppTrafficRow(id: "safari", name: "Safari", icon: appIcon("/Applications/Safari.app"),
                          down: 1_420_000, up: 96_400, isApplication: true, isAggregate: false),
            AppTrafficRow(id: "claude", name: "Claude", icon: appIcon("/Applications/Claude.app"),
                          down: 486_000, up: 21_600, isApplication: true, isAggregate: false),
            AppTrafficRow(id: "flclash", name: "FlClash", icon: appIcon("/Applications/FlClash.app"),
                          down: 240_000, up: 58_000, isApplication: true, isAggregate: false,
                          isTunnelClient: tunnelActive),
            AppTrafficRow(id: "baidunetdisk", name: "百度网盘", icon: appIcon("/Applications/BaiduNetdisk_mac.app"),
                          down: 128_000, up: 3_100, isApplication: true, isAggregate: false),
            AppTrafficRow(id: "wechat", name: "微信", icon: appIcon("/Applications/WeChat.app"),
                          down: 42_800, up: 88_200, isApplication: true, isAggregate: false),
            AppTrafficRow(id: "xcode", name: "Xcode", icon: appIcon("/Applications/Xcode.app"),
                          down: 12_400, up: 640, isApplication: true, isAggregate: false),
            AppTrafficRow(id: "renderer",
                          name: "com.apple.WebKit.WebContent.渲染进程",
                          icon: nil, down: 8_200, up: 1_900, isApplication: false, isAggregate: false),
            AppTrafficRow(id: "__aggregate__", name: "其他 12 个进程", icon: nil,
                          down: 6_100, up: 2_400, isApplication: false, isAggregate: true)
        ]

        totalDown = 2_106_000
        totalUp = 214_000
        sessionDown = 12_884_901_888
        sessionUp = 402_653_184
        processCount = 46
        peakRowTotal = rows.map(\.total).max() ?? 0
        status = .running

        isTunnelActive = tunnelActive
        tunnelNames = tunnelActive ? ["utun5"] : []
        isUsingPhysicalTotal = true

        // CPU / 内存同样注入合成值：真实机器的负载水平也属于不该出现在官网截图里的信息
        systemLoad.loadDemoData()

        // 历史视图也注入合成数据：离屏渲染/官网截图不应含真实使用记录
        // （哪些应用在用、每天用多少属于个人信息，一律用与实时视图同风格的演示值）。
        // 具体数据在 refreshHistory(range:) 里按档位现生成——离屏渲染一次只画一档。
        demoLoaded = true
    }

    /// demo 模式的历史数据：按档位合成一段「工作日高、周末低、日内起伏」的速率曲线
    /// 与对应范围的 Top 应用排行，让官网截图三种档位都好看。
    private func loadDemoHistory(_ range: HistoryStore.Granularity) {
        let calendar = Calendar.current
        let now = Date()
        let points = range.displayPoints
        historySeries = (0..<points).reversed().map { offset -> HistoryStore.SamplePoint in
            let time = HistoryStore.bucketStart(for: now, granularity: range)
                - range.seconds * TimeInterval(offset)
            let date = Date(timeIntervalSince1970: time)
            let hour = calendar.component(.hour, from: date)
            let weekday = calendar.component(.weekday, from: date)
            let isWeekend = weekday == 1 || weekday == 7
            // 日内节律：白天高、深夜低；工作日比周末高
            let dayWave = 0.55 + 0.45 * sin(Double(hour - 6) / 24 * 2 * .pi)
            let weekendFactor = isWeekend ? 0.45 : 1.0
            let jitter = 0.85 + Double((offset * 37) % 31) / 100.0
            let downRate = 2.6e6 * dayWave * weekendFactor * jitter   // 平均 ~2.6 MB/s 下行
            let upRate = 4.2e5 * dayWave * weekendFactor * jitter
            return HistoryStore.SamplePoint(time: time,
                                            bytesIn: UInt64(downRate * range.seconds),
                                            bytesOut: UInt64(upRate * range.seconds))
        }
        historyRangeStart = historySeries.first?.time ?? 0
        historySnapshotAt = now.timeIntervalSince1970
        // 排行 = 每应用平均速率 × 范围总秒数（Safari 24h 约 10 GB 的量级）
        let scale = range.seconds * TimeInterval(points)
        let demoApps: [(String, String, Double, Double)] = [
            ("/Applications/Safari.app", "Safari", 1.4e5, 0.82),
            ("/Applications/Claude.app", "Claude", 6.0e4, 0.90),
            ("/Applications/BaiduNetdisk_mac.app", "百度网盘", 4.0e4, 0.95),
            ("/Applications/WeChat.app", "微信", 9.0e3, 0.35),
            ("/Applications/Xcode.app", "Xcode", 4.5e3, 0.88)
        ]
        historyTopApps = demoApps.map { key, name, avgRate, inShare in
            HistoryStore.AppEntry(key: key, name: name,
                                  bytesIn: UInt64(avgRate * scale * inShare),
                                  bytesOut: UInt64(avgRate * scale * (1 - inShare)))
        }
    }

    // MARK: - 偏好联动

    private func scheduleChannelRestart() {
        pendingRestartWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.isPaused else { return }
                let interval = self.settings.sampleInterval
                let scope = self.desiredAppScope()
                self.currentInterval = interval
                self.appChannel.restart(interval: interval, scope: scope)
                if !self.physicalProbeAbandoned {
                    self.startPhysicalTimer(interval: interval)
                }
                self.systemLoad.start(interval: interval)
            }
        }
        pendingRestartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    private func observeSettings() {
        settings.$sampleInterval
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.isPaused else { return }
                    self.scheduleChannelRestart()
                }
            }
            .store(in: &cancellables)

        settings.$maxVisibleRows
            .dropFirst()
            .sink { [weak self] newValue in
                Task { @MainActor [weak self] in
                    guard let self, self.rows.count > newValue + 1 else { return }
                    // 直接裁剪，下一个采样周期会补齐「其他」行
                    self.rows = Array(self.rows.prefix(newValue))
                }
            }
            .store(in: &cancellables)

        settings.$physicalOnlyList
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.isPaused else { return }
                    self.scheduleChannelRestart()
                }
            }
            .store(in: &cancellables)

        settings.$alertsEnabled
            .dropFirst()
            .sink { [weak self] enabled in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if enabled {
                        self.alertCenter.requestAuthorizationIfNeeded()
                    } else {
                        self.alertCenter.reset()
                    }
                }
            }
            .store(in: &cancellables)
    }
}
