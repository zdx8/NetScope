import Foundation

/// 一条采样通道 = 一个 nettop 子进程 + 一个差分器。
///
/// 本工具需要两条通道才能正确处理 VPN：
/// - `.external` 通道用于**应用归属**（能看到走隧道内的应用）
/// - `.physical` 通道用于**总量**（只算真实网卡字节，不重复计入加密开销）
///
/// 把这一对封装起来，是为了让上层的重启/看门狗/失败计数逻辑对两条通道完全对称，
/// 不必写两套几乎一样的代码。
@MainActor
final class TrafficChannel {
    private(set) var scope: InterfaceScope
    private let sampler = NettopPTY()
    private var aggregator = TrafficAggregator()
    private var lastBatchAt: Date?
    /// 会话代次：每次 start/stop/restart 递增，拦截旧会话异步滞留回主线程的回调。
    private var generation: UInt64 = 0

    private(set) var consecutiveFailures = 0
    private(set) var firstFailureAt: Date?
    private(set) var sampleCount = 0
    private(set) var lastProcessCount = 0
    private(set) var interval = 1
    private(set) var isRunning = false

    var onBatch: ((BatchDelta, Int) -> Void)?
    var onFailure: ((String) -> Void)?

    init(scope: InterfaceScope) {
        self.scope = scope
    }

    func start(interval: Int, scope newScope: InterfaceScope? = nil) {
        if let newScope, newScope != scope {
            // 换接口范围后旧的累计基准全部失效，必须重置，否则第一批会算出巨大的假差值
            scope = newScope
            aggregator = TrafficAggregator()
            lastBatchAt = nil
            sampleCount = 0
        }
        self.interval = interval
        generation &+= 1
        let activeGeneration = generation
        consecutiveFailures = 0
        firstFailureAt = nil
        isRunning = true
        lastBatchAt = Date()
        sampler.start(interval: interval, scope: scope) { [weak self] batch, timestamp in
            Task { @MainActor [weak self] in
                guard let self, self.generation == activeGeneration else { return }
                self.handle(batch, at: timestamp)
            }
        } onFailure: { [weak self] reason in
            Task { @MainActor [weak self] in
                guard let self, self.generation == activeGeneration else { return }
                self.handleFailure(reason)
            }
        }
    }

    func stop() {
        generation &+= 1
        sampler.stop()
        isRunning = false
    }

    /// 异步停止当前子进程（不阻塞调用线程的 80ms kill+waitpid），供暂停等非阻塞路径使用。
    func stopAsync() {
        generation &+= 1
        isRunning = false
        sampler.stopAsync()
    }

    /// 重启通道；可同时换采样间隔与接口范围。
    /// 底层 `NettopPTY.start` 会在 `ioQueue` 上异步 teardown 旧子进程并重建，不阻塞主线程。
    func restart(interval newInterval: Int? = nil, scope newScope: InterfaceScope? = nil) {
        if let newScope, newScope != scope {
            scope = newScope
            aggregator = TrafficAggregator()
            lastBatchAt = nil
            sampleCount = 0
        }
        start(interval: newInterval ?? interval)
    }

    var secondsSinceLastBatch: TimeInterval {
        guard let lastBatchAt else { return .infinity }
        return Date().timeIntervalSince(lastBatchAt)
    }

    /// 采样流沉默超过 4 个周期即视为卡死
    var isStalled: Bool {
        secondsSinceLastBatch > TimeInterval(max(6, interval * 4))
    }

    var failingDuration: TimeInterval {
        guard let firstFailureAt else { return 0 }
        return Date().timeIntervalSince(firstFailureAt)
    }

    private func handle(_ batch: [RawCounters], at timestamp: TimeInterval) {
        lastBatchAt = Date()
        consecutiveFailures = 0
        firstFailureAt = nil
        sampleCount += 1
        lastProcessCount = batch.count
        // 不重置 aggregator：nettop 重启后进程累计值仍来自系统，旧基准依然有效，
        // 重置反而会把重启期间产生的流量丢掉。
        let result = aggregator.ingest(batch, at: timestamp)
        onBatch?(result, batch.count)
    }

    private func handleFailure(_ reason: String) {
        if consecutiveFailures == 0 {
            firstFailureAt = Date()
        }
        consecutiveFailures += 1
        isRunning = false
        onFailure?(reason)
    }
}
