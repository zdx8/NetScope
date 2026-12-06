import Foundation
import SQLite3

/// 分层时间桶持久化：按应用把流量增量写进 **5 分钟原始桶**，
/// 落盘时顺带把受影响的父桶（30 分钟、2 小时）重算覆盖，三种视图各查各的层。
///
/// - 日图表：5 分钟均值 × 288 点（过去 24 小时）
/// - 周图表：30 分钟均值 × 336 点（过去 7 天）
/// - 月图表：2 小时均值 × 360 点（过去 30 天）
///
/// 为什么分三层而不是只存 5 分钟桶再现算：月视图要扫 30 天 × 288 桶 ≈ 一万多桶，
/// 每次打开面板都聚合太重；提前把父桶算好，月视图只扫 372 个 2 小时桶。
/// 覆盖写（DELETE + INSERT SELECT）而不是累加 UPSERT，是因为同一个父桶会被
/// 反复重算，累加会把旧值越加越大。
///
/// 写入节流 30 秒：采样每秒一次，落盘每 30 秒一次，崩溃最多丢 30 秒。
/// 1.2.1 及之前的按天表 `daily_app_traffic` 就此退役：不再写入，库里的旧数据保留不动。
final class HistoryStore {
    struct AppEntry: Identifiable {
        let key: String
        let name: String
        let bytesIn: UInt64
        let bytesOut: UInt64
        var id: String { key }
        var total: UInt64 { bytesIn &+ bytesOut }
    }

    /// 一条速率曲线点：`time` 是桶起始 epoch 秒，字节量是该桶内的累计
    struct SamplePoint: Identifiable {
        let time: TimeInterval
        let bytesIn: UInt64
        let bytesOut: UInt64
        var id: TimeInterval { time }
        var total: UInt64 { bytesIn &+ bytesOut }
    }

    /// 桶宽（秒）与展示点数。三个粒度彼此整除，聚合不需要对不齐。
    enum Granularity: Int, CaseIterable {
        case fiveMinutes = 0
        case thirtyMinutes = 1
        case twoHours = 2

        var seconds: TimeInterval {
            switch self {
            case .fiveMinutes: return 300
            case .thirtyMinutes: return 1_800
            case .twoHours: return 7_200
            }
        }

        /// 图表展示的点数（过去 24h / 7 天 / 30 天）
        var displayPoints: Int {
            switch self {
            case .fiveMinutes: return 288      // 24h
            case .thirtyMinutes: return 336    // 7d
            case .twoHours: return 360         // 30d
            }
        }

        /// 这一层的数据要保留多久（多留一点余量，聚合重算需要能查到源桶）
        var retention: TimeInterval {
            switch self {
            case .fiveMinutes: return 26 * 3_600      // 26h
            case .thirtyMinutes: return 8.5 * 86_400  // 8.5 天
            case .twoHours: return 31.5 * 86_400      // 31.5 天
            }
        }
    }

    private let queue = DispatchQueue(label: "com.netscope.history", qos: .utility)
    private let lock = NSLock()
    private var pending: [String: Pending] = [:]
    private var lastFlush = Date.distantPast
    private let flushInterval: TimeInterval = 30
    private var db: OpaquePointer?
    private var isClosed = false

    private struct Pending {
        var bucket: TimeInterval
        var key: String
        var name: String
        var bytesIn: UInt64
        var bytesOut: UInt64
    }

    /// 打开（或创建）数据库。失败时返回 nil，调用方应降级为"无历史"而不是崩溃。
    init?(path: String) {
        var handle: OpaquePointer?
        guard sqlite3_open(path, &handle) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            return nil
        }
        db = handle
        // 设置 busy_timeout 避免外部持锁时瞬间失败；WAL 让读写不互相阻塞
        _ = exec("PRAGMA busy_timeout=3000;")
        _ = exec("PRAGMA journal_mode=WAL;")
        _ = exec("""
        CREATE TABLE IF NOT EXISTS traffic_samples (
            granularity INTEGER NOT NULL,
            bucket INTEGER NOT NULL,
            app_key TEXT NOT NULL,
            app_name TEXT NOT NULL,
            bytes_in INTEGER NOT NULL DEFAULT 0,
            bytes_out INTEGER NOT NULL DEFAULT 0,
            updated_at REAL NOT NULL,
            PRIMARY KEY (granularity, bucket, app_key)
        );
        """)
        _ = exec("CREATE INDEX IF NOT EXISTS idx_samples_bucket ON traffic_samples(granularity, bucket);")
        // 清理旧版本（≤1.3.3）因父桶未按粒度隔离写入的错位聚合行（会造成月视图排行虚高）
        _ = exec("DELETE FROM traffic_samples WHERE (granularity=1 AND bucket % 1800 != 0) OR (granularity=2 AND bucket % 7200 != 0);")
    }

    deinit {
        close()
    }

    /// 默认位置：`~/Library/Application Support/NetScope/traffic.db`
    static func defaultPath() -> String? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                                  in: .userDomainMask).first else { return nil }
        let directory = base.appendingPathComponent("NetScope", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("traffic.db").path
    }

    // MARK: - 写入

    /// 累积一批增量（不落盘，纯内存操作，可以在采样回调里每秒调用）。
    /// 增量先在内存里归并进当前的 5 分钟桶。
    func record(_ rows: [AppEntry], at date: Date = Date()) {
        guard !rows.isEmpty else { return }
        let bucket = Self.bucketStart(for: date, granularity: .fiveMinutes)
        lock.lock()
        for row in rows {
            let compound = "\(Int(bucket))|\(row.key)"
            if var existing = pending[compound] {
                existing.bytesIn &+= row.bytesIn
                existing.bytesOut &+= row.bytesOut
                existing.name = row.name
                pending[compound] = existing
            } else {
                pending[compound] = Pending(bucket: bucket, key: row.key, name: row.name,
                                            bytesIn: row.bytesIn, bytesOut: row.bytesOut)
            }
        }
        let due = Date().timeIntervalSince(lastFlush) >= flushInterval
        lock.unlock()

        if due { flush() }
    }

    private struct ParentTarget: Hashable {
        let granularity: Granularity
        let bucket: TimeInterval
    }

    /// 把内存里的增量写入数据库并重算受影响的父桶。`force` 为 true 时忽略节流（退出前调用）。
    func flush(force: Bool = false) {
        lock.lock()
        if !force, Date().timeIntervalSince(lastFlush) < flushInterval {
            lock.unlock()
            return
        }
        let batch = pending
        pending.removeAll(keepingCapacity: true)
        lastFlush = Date()
        lock.unlock()

        guard !batch.isEmpty else { return }
        // 受影响的父桶：按各自粒度分别对齐，避免把 30 分钟桶起点误写入 2 小时层。
        var parentTargets: Set<ParentTarget> = []
        for entry in batch.values {
            let source = Date(timeIntervalSince1970: entry.bucket)
            parentTargets.insert(ParentTarget(
                granularity: .thirtyMinutes,
                bucket: Self.bucketStart(for: source, granularity: .thirtyMinutes)
            ))
            parentTargets.insert(ParentTarget(
                granularity: .twoHours,
                bucket: Self.bucketStart(for: source, granularity: .twoHours)
            ))
        }
        let targets = Array(parentTargets)
        queue.async { [weak self] in
            self?.write(batch, parents: targets)
        }
    }

    private func write(_ batch: [String: Pending], parents: [ParentTarget]) {
        guard let db, !isClosed else { return }
        let upsert = """
        INSERT INTO traffic_samples(granularity, bucket, app_key, app_name, bytes_in, bytes_out, updated_at)
        VALUES(?,?,?,?,?,?,?)
        ON CONFLICT(granularity, bucket, app_key) DO UPDATE SET
            bytes_in = bytes_in + excluded.bytes_in,
            bytes_out = bytes_out + excluded.bytes_out,
            app_name = excluded.app_name,
            updated_at = excluded.updated_at;
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, upsert, -1, &statement, nil) == SQLITE_OK, let statement else {
            let code = sqlite3_errcode(db)
            NSLog("NetScope: HistoryStore upsert prepare 失败（code=%d），保留 pending 等待下次落盘", code)
            requeuePending(batch)
            return
        }
        defer { sqlite3_finalize(statement) }

        guard exec("BEGIN IMMEDIATE;") else {
            let code = sqlite3_errcode(db)
            NSLog("NetScope: HistoryStore BEGIN IMMEDIATE 失败（code=%d），保留 pending 等待下次落盘", code)
            requeuePending(batch)
            return
        }
        let now = Date().timeIntervalSince1970
        for entry in batch.values {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            sqlite3_bind_int64(statement, 1, Int64(Granularity.fiveMinutes.rawValue))
            sqlite3_bind_int64(statement, 2, Int64(entry.bucket))
            sqlite3_bind_text(statement, 3, entry.key, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(statement, 4, entry.name, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int64(statement, 5, Int64(clamping: entry.bytesIn))
            sqlite3_bind_int64(statement, 6, Int64(clamping: entry.bytesOut))
            sqlite3_bind_double(statement, 7, now)
            guard sqlite3_step(statement) == SQLITE_DONE else {
                let code = sqlite3_errcode(db)
                NSLog("NetScope: HistoryStore upsert step 失败（code=%d），回滚事务", code)
                _ = exec("ROLLBACK;")
                requeuePending(batch)
                return
            }
        }
        for target in parents {
            guard Self.reaggregate(granularity: target.granularity,
                                   parentBucket: target.bucket,
                                   in: self) else {
                _ = exec("ROLLBACK;")
                requeuePending(batch)
                return
            }
        }
        if !exec("COMMIT;") {
            let code = sqlite3_errcode(db)
            NSLog("NetScope: HistoryStore COMMIT 失败（code=%d），回滚事务", code)
            _ = exec("ROLLBACK;")
            requeuePending(batch)
        }
    }

    private func requeuePending(_ batch: [String: Pending]) {
        lock.lock()
        for (key, entry) in batch {
            if var existing = pending[key] {
                existing.bytesIn &+= entry.bytesIn
                existing.bytesOut &+= entry.bytesOut
                pending[key] = existing
            } else {
                pending[key] = entry
            }
        }
        lock.unlock()
    }

    /// 重算指定粒度的单个父桶：删掉旧的聚合行，从 5 分钟源桶重新 SUM。
    /// 内部强制对齐到 `granularity` 的整数倍，杜绝跨粒度写入错位桶。
    /// 必须在事务内、持有 db 的线程上调用。
    @discardableResult
    static func reaggregate(granularity parent: Granularity,
                            parentBucket: TimeInterval,
                            in store: HistoryStore) -> Bool {
        guard parent != .fiveMinutes, let db = store.db else { return false }
        let width = parent.seconds
        let aligned = (parentBucket / width).rounded(.down) * width
        let source: Granularity = .fiveMinutes

        var delete: OpaquePointer?
        let deleteSQL = "DELETE FROM traffic_samples WHERE granularity=? AND bucket=?;"
        guard sqlite3_prepare_v2(db, deleteSQL, -1, &delete, nil) == SQLITE_OK, let delete else {
            NSLog("NetScope: HistoryStore reaggregate DELETE prepare 失败（code=%d）", sqlite3_errcode(db))
            return false
        }
        sqlite3_bind_int64(delete, 1, Int64(parent.rawValue))
        sqlite3_bind_int64(delete, 2, Int64(aligned))
        let deleteStep = sqlite3_step(delete)
        sqlite3_finalize(delete)
        guard deleteStep == SQLITE_DONE else {
            NSLog("NetScope: HistoryStore reaggregate DELETE step 失败（code=%d）", sqlite3_errcode(db))
            return false
        }

        var insert: OpaquePointer?
        let insertSQL = """
        INSERT INTO traffic_samples(granularity, bucket, app_key, app_name, bytes_in, bytes_out, updated_at)
        SELECT ?, ?, app_key, app_name, SUM(bytes_in), SUM(bytes_out), MAX(updated_at)
        FROM traffic_samples WHERE granularity=? AND bucket>=? AND bucket<? GROUP BY app_key;
        """
        guard sqlite3_prepare_v2(db, insertSQL, -1, &insert, nil) == SQLITE_OK, let insert else {
            NSLog("NetScope: HistoryStore reaggregate INSERT prepare 失败（code=%d）", sqlite3_errcode(db))
            return false
        }
        sqlite3_bind_int64(insert, 1, Int64(parent.rawValue))
        sqlite3_bind_int64(insert, 2, Int64(aligned))
        sqlite3_bind_int64(insert, 3, Int64(source.rawValue))
        sqlite3_bind_int64(insert, 4, Int64(aligned))
        sqlite3_bind_int64(insert, 5, Int64(aligned + width))
        let insertStep = sqlite3_step(insert)
        sqlite3_finalize(insert)
        guard insertStep == SQLITE_DONE else {
            NSLog("NetScope: HistoryStore reaggregate INSERT step 失败（code=%d）", sqlite3_errcode(db))
            return false
        }
        return true
    }

    // MARK: - 查询

    /// 异步落盘并查询曲线 + Top 应用（不阻塞主线程）。
    /// 在串行 `queue` 上顺序执行 flush 写入、series 查询与 topApps 查询，再将结果与快照时刻回调给调用方。
    func loadSnapshotAsync(_ granularity: Granularity,
                           points: Int,
                           limit: Int = 8,
                           completion: @escaping (_ series: [SamplePoint], _ topApps: [AppEntry], _ snapshotAt: TimeInterval) -> Void) {
        let pendingBatch = drainPending(force: true)
        queue.async { [weak self] in
            guard let self, !self.isClosed else { return }
            if let (batch, targets) = pendingBatch {
                self.write(batch, parents: targets)
            }
            let now = Date()
            let series = self.seriesLocked(granularity, points: points, now: now)
            let topApps: [AppEntry]
            if let start = series.first?.time {
                topApps = self.topAppsLocked(granularity, since: start, limit: limit)
            } else {
                topApps = []
            }
            let snapshotAt = now.timeIntervalSince1970
            DispatchQueue.main.async {
                completion(series, topApps, snapshotAt)
            }
        }
    }

    private func drainPending(force: Bool) -> ([String: Pending], [ParentTarget])? {
        lock.lock()
        if !force, Date().timeIntervalSince(lastFlush) < flushInterval {
            lock.unlock()
            return nil
        }
        let batch = pending
        pending.removeAll(keepingCapacity: true)
        lastFlush = Date()
        lock.unlock()
        guard !batch.isEmpty else { return nil }
        var parentTargets: Set<ParentTarget> = []
        for entry in batch.values {
            let source = Date(timeIntervalSince1970: entry.bucket)
            parentTargets.insert(ParentTarget(
                granularity: .thirtyMinutes,
                bucket: Self.bucketStart(for: source, granularity: .thirtyMinutes)
            ))
            parentTargets.insert(ParentTarget(
                granularity: .twoHours,
                bucket: Self.bucketStart(for: source, granularity: .twoHours)
            ))
        }
        return (batch, Array(parentTargets))
    }

    /// 最近 `points` 个桶的合计（所有应用），缺桶补 0，按时间升序。
    /// `now` 只在测试里传入，生产用当前时间。
    func series(_ granularity: Granularity, points: Int, now: Date = Date()) -> [SamplePoint] {
        var result: [SamplePoint] = []
        queue.sync {
            result = seriesLocked(granularity, points: points, now: now)
        }
        return result
    }

    private func seriesLocked(_ granularity: Granularity, points: Int, now: Date) -> [SamplePoint] {
        let latest = Self.bucketStart(for: now, granularity: granularity)
        let oldest = latest - granularity.seconds * TimeInterval(points - 1)
        var byBucket: [TimeInterval: SamplePoint] = [:]
        if let db, !isClosed {
            let sql = """
            SELECT bucket, COALESCE(SUM(bytes_in),0), COALESCE(SUM(bytes_out),0)
            FROM traffic_samples WHERE granularity=? AND bucket>=? AND bucket<=?
            GROUP BY bucket;
            """
            var statement: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement {
                defer { sqlite3_finalize(statement) }
                sqlite3_bind_int64(statement, 1, Int64(granularity.rawValue))
                sqlite3_bind_int64(statement, 2, Int64(oldest))
                sqlite3_bind_int64(statement, 3, Int64(latest))
                while sqlite3_step(statement) == SQLITE_ROW {
                    let bucket = TimeInterval(sqlite3_column_int64(statement, 0))
                    let bytesIn = UInt64(max(0, sqlite3_column_int64(statement, 1)))
                    let bytesOut = UInt64(max(0, sqlite3_column_int64(statement, 2)))
                    byBucket[bucket] = SamplePoint(time: bucket, bytesIn: bytesIn, bytesOut: bytesOut)
                }
            }
        }
        return (0..<points).reversed().compactMap { offset in
            let t = latest - granularity.seconds * TimeInterval(offset)
            return byBucket[t] ?? SamplePoint(time: t, bytesIn: 0, bytesOut: 0)
        }
    }

    /// 指定粒度、从 `since`（epoch 秒）到现在，每个应用的合计，按总量降序。
    /// 周视图查 30 分钟层、月视图查 2 小时层，行数都在几千以内。
    func topApps(_ granularity: Granularity, since: TimeInterval,
                 limit: Int = 8, now: Date = Date()) -> [AppEntry] {
        var result: [AppEntry] = []
        queue.sync {
            result = topAppsLocked(granularity, since: since, limit: limit)
        }
        return result
    }

    private func topAppsLocked(_ granularity: Granularity, since: TimeInterval, limit: Int) -> [AppEntry] {
        var result: [AppEntry] = []
        guard let db, !isClosed else { return result }
        let sql = """
        SELECT app_key, app_name, COALESCE(SUM(bytes_in),0), COALESCE(SUM(bytes_out),0)
        FROM traffic_samples WHERE granularity=? AND bucket>=?
        GROUP BY app_key ORDER BY SUM(bytes_in) + SUM(bytes_out) DESC LIMIT ?;
        """
        // ORDER BY 必须用 SUM(...) 聚合表达式：裸列名 bytes_in/bytes_out 在
        // GROUP BY 查询里会解析成组内任意一行的原始值，排序结果是错的。
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return result }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, Int64(granularity.rawValue))
        sqlite3_bind_int64(statement, 2, Int64(since))
        sqlite3_bind_int(statement, 3, Int32(limit))
        while sqlite3_step(statement) == SQLITE_ROW {
            let key = String(cString: sqlite3_column_text(statement, 0))
            let name = String(cString: sqlite3_column_text(statement, 1))
            let bytesIn = UInt64(max(0, sqlite3_column_int64(statement, 2)))
            let bytesOut = UInt64(max(0, sqlite3_column_int64(statement, 3)))
            result.append(AppEntry(key: key, name: name, bytesIn: bytesIn, bytesOut: bytesOut))
        }
        return result
    }

    /// 删除超过保留期的桶。
    func prune() {
        let now = Date().timeIntervalSince1970
        queue.async { [weak self] in
            guard let self, let db = self.db, !self.isClosed else { return }
            for granularity in Granularity.allCases {
                var statement: OpaquePointer?
                let sql = "DELETE FROM traffic_samples WHERE granularity=? AND bucket<?;"
                guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { continue }
                sqlite3_bind_int64(statement, 1, Int64(granularity.rawValue))
                sqlite3_bind_int64(statement, 2, Int64(now - granularity.retention))
                sqlite3_step(statement)
                sqlite3_finalize(statement)
            }
        }
    }

    func close() {
        let pendingBatch = drainPending(force: true)
        queue.sync {
            guard let db, !isClosed else { return }
            if let (batch, targets) = pendingBatch {
                write(batch, parents: targets)
            }
            isClosed = true
            sqlite3_close(db)
            self.db = nil
        }
    }

    // MARK: - 工具

    /// 桶起始 epoch 秒：把时间向下取整到桶宽的整数倍。
    /// 5 分钟 / 30 分钟 / 2 小时彼此整除，任何时刻都只属于每层唯一一个桶。
    static func bucketStart(for date: Date, granularity: Granularity) -> TimeInterval {
        let t = date.timeIntervalSince1970
        let width = granularity.seconds
        return (t / width).rounded(.down) * width
    }

    @discardableResult
    private func exec(_ sql: String) -> Bool {
        guard let db else { return false }
        return sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
    }
}

/// sqlite3_bind_text 需要「让 SQLite 自己拷贝字符串」的析构器。
private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
