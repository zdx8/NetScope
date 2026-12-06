import Foundation
import Darwin

/// nettop 的 `-t` 接口筛选范围。
///
/// - `external`：所有已定义非 loopback 接口 + `undefined`（macOS `nettop` 把 `utun*` 隧道接口
///   归入 `undefined` 而非 `external`）。不默认含 `loopback`，避免本机 Electron / Language Server
///   的 `127.0.0.1` IPC 产生大量 1:1 对称假流量。
/// - `externalWithLoopback`：在 `external` 基础上叠加 `loopback`。仅在检测到系统代理开启时使用，
///   此时应用经 `127.0.0.1 → 代理端口` 转发，需要回环才能把流量归属到原应用。
/// - `physical`：只有 `wifi` / `wired`（即 `en*`），只看物理链路上的进程流量。
public enum InterfaceScope: String, Sendable {
    case external
    case externalWithLoopback
    case physical

    var nettopArguments: [String] {
        switch self {
        case .external:
            // nettop 的 -t 可叠加：external 不含 utun*，必须叠加 undefined 才能采到 TUN 隧道内的应用流量
            return ["-t", "external", "-t", "undefined"]
        case .externalWithLoopback:
            return ["-t", "external", "-t", "undefined", "-t", "loopback"]
        case .physical:
            return ["-t", "wifi", "-t", "wired"]
        }
    }
}

/// 通过 pty 驱动 `/usr/bin/nettop`，实时读取 CSV 格式的按进程流量计数。
///
/// 为什么必须用 pty：
/// - `nettop -L N` 是**固定 30 秒**的采样窗口，与 N、`-s` 都无关，无法用来秒级采样；
/// - `nettop -L 0`（无限）走管道时 stdout 是全缓冲（4 KB 才刷一次），实测数秒延迟，
///   且进程被终止时缓冲区里的数据全部丢失；
/// - 把 stdout 接到伪终端后 nettop 变为行缓冲，输出即时可读，并且仍是纯文本 CSV
///   （不会切换到 curses 全屏界面）。
///
/// 数据语义：每批输出的是**进程自启动以来的累计字节**，速率由上层差分得到。
public final class NettopPTY {
    public enum Failure: Error, CustomStringConvertible {
        case ptyUnavailable(Int32)
        case spawnFailed(Int32)
        case streamEnded
        case readFailed(Int32)

        public var description: String {
            switch self {
            case .ptyUnavailable(let code): return "无法分配伪终端（errno \(code)）"
            case .spawnFailed(let code): return "无法启动 nettop（errno \(code)）"
            case .streamEnded: return "nettop 输出已结束"
            case .readFailed(let code): return "读取 nettop 输出失败（errno \(code)）"
            }
        }
    }

    private let ioQueue = DispatchQueue(label: "com.netscope.nettop.io", qos: .utility)
    private let stateLock = NSLock()
    private var masterFD: Int32 = -1
    private var childPID: pid_t = 0
    private var readSource: DispatchSourceRead?
    private var buffer = Data()
    private var currentBatch: [RawCounters] = []

    private var onBatch: (([RawCounters], TimeInterval) -> Void)?
    private var onFailure: ((String) -> Void)?

    private var _isRunning = false
    private var _batchCount = 0
    private var _lastActivityUptime: TimeInterval?

    public var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isRunning
    }

    public var batchCount: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _batchCount
    }

    private var currentInterval: Int = 1
    private var batchOpenedUptime: TimeInterval?

    public init() {}

    /// - Parameters:
    ///   - interval: nettop 的采样间隔（秒）。nettop 的 `-s` 只接受整数，最小 1。
    ///   - onBatch: 每收到一整批样本回调一次（附带 ioQueue 收到该批的采样时间戳，调用方自行切线程）。
    ///   - onFailure: 子进程异常结束时回调，参数是可直接展示的原因描述。
    public func start(interval: Int = 1,
                      scope: InterfaceScope = .external,
                      onBatch: @escaping ([RawCounters], TimeInterval) -> Void,
                      onFailure: @escaping (String) -> Void) {
        ioQueue.async { [weak self] in
            guard let self else { return }
            self.teardownLocked()
            self.onBatch = onBatch
            self.onFailure = onFailure
            self.stateLock.lock()
            self._batchCount = 0
            self.stateLock.unlock()
            self.currentInterval = max(1, min(interval, 10))
            self.batchOpenedUptime = nil
            self.buffer.removeAll(keepingCapacity: true)
            self.currentBatch.removeAll(keepingCapacity: true)
            do {
                try self.spawnLocked(interval: self.currentInterval, scope: scope)
                self.installReadSourceLocked()
                self.stateLock.lock()
                self._isRunning = true
                self._lastActivityUptime = ProcessInfo.processInfo.systemUptime
                self.stateLock.unlock()
            } catch {
                let message = (error as? Failure)?.description ?? "\(error)"
                self.stateLock.lock()
                self._isRunning = false
                self.stateLock.unlock()
                DispatchQueue.main.async { onFailure(message) }
            }
        }
    }

    /// 兼容旧回调签名的便捷重载（忽略时间戳）。
    public func start(interval: Int = 1,
                      scope: InterfaceScope = .external,
                      onBatch: @escaping ([RawCounters]) -> Void,
                      onFailure: @escaping (String) -> Void) {
        start(interval: interval, scope: scope, onBatch: { batch, _ in onBatch(batch) }, onFailure: onFailure)
    }

    public func stop() {
        ioQueue.sync {
            teardownLocked()
        }
    }

    /// 异步停止子进程（不阻塞主线程的 80ms kill+waitpid）。
    public func stopAsync() {
        ioQueue.async { [weak self] in
            self?.teardownLocked()
        }
    }

    /// 距离上次收到样本的秒数（单调时钟）；用于 watchdog 判定采样是否卡死。
    public var secondsSinceLastBatch: TimeInterval {
        stateLock.lock()
        let last = _lastActivityUptime
        stateLock.unlock()
        guard let last else { return 0 }
        return max(0, ProcessInfo.processInfo.systemUptime - last)
    }

    // MARK: - 内部实现

    private func spawnLocked(interval: Int, scope: InterfaceScope) throws {
        var master: Int32 = 0
        var slave: Int32 = 0
        guard openpty(&master, &slave, nil, nil, nil) == 0 else {
            throw Failure.ptyUnavailable(errno)
        }
        // 给 master / slave 设置 FD_CLOEXEC，防止子进程继承 pty master 导致父进程崩溃后无法触发 SIGHUP
        _ = fcntl(master, F_SETFD, FD_CLOEXEC)
        _ = fcntl(slave, F_SETFD, FD_CLOEXEC)

        // 关掉输出后处理与回显：否则换行会被改写成 \r\n，且 nettop 的提示会回显到流里
        var attributes = termios()
        if tcgetattr(slave, &attributes) == 0 {
            attributes.c_oflag &= ~UInt(OPOST)
            attributes.c_lflag &= ~UInt(ECHO | ECHONL)
            tcsetattr(slave, TCSANOW, &attributes)
        }

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_adddup2(&fileActions, slave, STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, slave, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, slave, STDERR_FILENO)

        var spawnAttributes: posix_spawnattr_t?
        posix_spawnattr_init(&spawnAttributes)
        defer { posix_spawnattr_destroy(&spawnAttributes) }
        // 独立会话 + 默认关闭所有未显式 dup2 的父进程 FD（防止子进程继承单实例文件锁、SQLite FD、pty master）
        posix_spawnattr_setflags(&spawnAttributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))

        var arguments = [
            "/usr/bin/nettop",
            "-P",              // 只输出按进程汇总
            "-x",              // 数字不带单位后缀
            "-L", "0",         // CSV 模式，0 = 无限
            "-s", "\(interval)",
            "-J", "bytes_in,bytes_out"
        ]
        arguments.append(contentsOf: scope.nettopArguments)

        var cArguments: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) }
        cArguments.append(nil)
        defer { for pointer in cArguments where pointer != nil { free(pointer) } }

        var pid: pid_t = 0
        let result = cArguments.withUnsafeMutableBufferPointer { buffer in
            posix_spawn(&pid, "/usr/bin/nettop", &fileActions, &spawnAttributes, buffer.baseAddress, environ)
        }
        // 父进程必须关闭 slave，否则 master 侧永远读不到 EOF
        close(slave)

        guard result == 0 else {
            close(master)
            throw Failure.spawnFailed(result)
        }

        masterFD = master
        childPID = pid
        _ = fcntl(masterFD, F_SETFL, O_NONBLOCK)
    }

    private func installReadSourceLocked() {
        let fd = masterFD
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.handleReadable()
        }
        source.setCancelHandler {
            close(fd)
        }
        readSource = source
        source.resume()
    }

    private func handleReadable() {
        guard masterFD >= 0 else { return }
        var chunk = [UInt8](repeating: 0, count: 16384)
        let count = read(masterFD, &chunk, chunk.count)
        if count > 0 {
            buffer.append(contentsOf: chunk[0..<count])
            for line in NettopCSV.splitLines(&buffer) {
                consumeLocked(line)
            }
        } else if count == 0 {
            failLocked(Failure.streamEnded.description)
        } else if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK {
            return
        } else {
            failLocked(Failure.readFailed(errno).description)
        }
    }

    private func flushCurrentBatchLocked() {
        guard !currentBatch.isEmpty else { return }
        let batch = currentBatch
        // 用本批首行到达 ioQueue 时的单调时钟作为采样时刻，避免墙钟回拨或主线程调度延迟扭曲间隔
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let timestamp = batchOpenedUptime ?? nowUptime
        currentBatch.removeAll(keepingCapacity: true)
        batchOpenedUptime = nil
        stateLock.lock()
        _batchCount += 1
        _lastActivityUptime = nowUptime
        stateLock.unlock()
        onBatch?(batch, timestamp)
    }

    private func consumeLocked(_ line: String) {
        if NettopCSV.isHeader(line) {
            // 表头出现即代表上一批已经完整下发
            flushCurrentBatchLocked()
            return
        }
        if let row = NettopCSV.parse(line) {
            let nowUptime = ProcessInfo.processInfo.systemUptime
            if currentBatch.isEmpty {
                batchOpenedUptime = nowUptime
            }
            currentBatch.append(row)
            // 兜底：若系统版本变化导致表头漏识别，超过 2 个采样周期时按超时切批
            if let opened = batchOpenedUptime,
               nowUptime - opened > Double(max(currentInterval * 2, 4)) {
                flushCurrentBatchLocked()
            }
        }
    }

    private func failLocked(_ reason: String) {
        let handler = onFailure
        teardownLocked()
        if let handler {
            DispatchQueue.main.async { handler(reason) }
        }
    }

    private func teardownLocked() {
        if let source = readSource {
            // setCancelHandler 负责 close(fd)，这里只取消
            source.cancel()
            readSource = nil
        }
        masterFD = -1
        if childPID > 0 {
            let pid = childPID
            // 实测：nettop 在 pty 下**忽略 SIGTERM**（同一命令在管道下会正常退出）。
            // kill(2) 依然返回 0，光看返回值会误判成"已经清理"。因此必须补一刀 SIGKILL，
            // 并通过 waitpid 收割子进程，避免僵尸进程累积。
            kill(pid, SIGTERM)
            var status: Int32 = 0
            if waitpid(pid, &status, WNOHANG) == 0 {
                usleep(80_000)
                if waitpid(pid, &status, WNOHANG) == 0 {
                    kill(pid, SIGKILL)
                    waitpid(pid, &status, 0)
                }
            }
            childPID = 0
        }
        stateLock.lock()
        _isRunning = false
        stateLock.unlock()
        batchOpenedUptime = nil
        currentBatch.removeAll(keepingCapacity: true)
        buffer.removeAll(keepingCapacity: true)
    }

    deinit {
        teardownLocked()
    }
}
