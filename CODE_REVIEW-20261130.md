# NetScope 全站代码审查报告 · 2026-11-30

> **⚠️ 实测修正（审查后逐项核对当前 HEAD `0533d27`）**：本报告由 4 个并行审查代理产出，但逐项实测核对发现——**绝大多数发现（含全部高危 H1–H5 与中危 M1/M3–M6/M8–M16/M18）在当前 HEAD 已是修复状态**，这些修复来自此前 1.3.2 及前序提交（waitpid 收割、TunnelDetector 精确匹配+isTunnelActive 前置、demo 停通道、persistenceEnabled=false、文件锁单实例、token 鉴权广播、busy_timeout+完整错误链、自救状态机 60s 清零+自动隐藏跳过、告警投递成功才写冷却、脚本 mktemp 等）。**代理报告的证据代码与当前文件不符，系引用了过时代码状态，不可作为缺陷依据**。
>
> 当前 HEAD **真实残留 6 项**（已于 2026-11-30 当场修复，见文末）：L2 千分位逗号静默错值、L16a 告警阈值边界、L16b 暂停告警残留、L11 stop 后挂起重启、L7 空库全扫描、L3 解码降级。修复后自检 225 项全过、headless 实测正常。
>
> 下文原始报告保留作审查过程存档，其严重度统计与证据**不代表当前代码状态**。

- **基线**：commit `0533d27`（v1.3.2，工作区干净）
- **方法**：4 个只读审查代理并行分层审查（采样/数据层、引擎/App 层、UI 层、安全面与脚本），逐文件精读约 6800 行 Swift + 全部 Shell 脚本，交叉去重后汇总
- **结论**：高危 **5** 项 / 中危 **18** 项 / 低危 **20** 项。仅分析，未修改任何代码
- **注入类风险已确认干净**：无命令注入（nettop 路径硬编码 + 参数字面量/钳制）、无 SQL 注入（全部 `sqlite3_bind_*`）、UserDefaults 核心值全部钳制、零第三方依赖、无网络上报代码

---

## 一、高危（5 项）

### H1. NaN 可穿透格式化钳制并触发运行时 trap（应用闪退）
- **位置**：`Sources/NetScope/Support/Formatting.swift` — `ByteFormat.scale()`（约 L46）/ `ByteFormat.compact()`（约 L34）
- **触发条件**：上游采样差分产生 `NaN` 流入 `totalUp/totalDown`。Swift 的 `max(0, NaN)` 按参数顺序实现，`(0, NaN)` 返回 NaN 本身，钳制失效；随后 `Int(NaN)` 是运行时 trap
- **影响**：徽标/tooltip/面板 KPI 共用这条唯一格式化通道，徽标每秒渲染一次，一次 NaN = 应用闪退；`+Inf` 不崩溃但显示 "inf TB/s"
- **复现**：手动构造 `State(up: .nan, ...)` 调 `ByteFormat.compact` 即可触发（单元级）；真实触发源在 `TrafficChannel` 差分处（0/0 形态，待验证）
- **证据**：`let value = max(0, raw)` → `return "\(Int(scaled.rounded())) \(units[0])"`
- **修复**：入口加 `guard raw.isFinite else { return "—" }`，钳制改写法 `raw.isFinite ? max(raw, 0) : 0`

### H2. nettop 子进程无 waitpid，僵尸进程无界累积
- **位置**：`Sources/NetScope/Core/NettopPTY.swift` — `teardownLocked()`（约 L233–255）；全工程无 `waitpid`/SIGCHLD 处理
- **触发条件**：任何一次 nettop 被杀（换间隔、暂停/恢复、看门狗每 ~5s 重启崩溃实例）
- **影响**：每个被杀 nettop 成为 NetScope 名下僵尸直到自身退出；数周不重启可累积数千，占内核 pid 表项。`kill(pid,0)` 对僵尸也返回 0，补刀判断永远为真，问题被完全掩盖
- **复现**：反复切换采样间隔 ≥10 次后 `ps axo pid,stat,comm | grep defunct`
- **修复**：kill 后 `waitpid(pid, nil, WNOHANG)` 收割（SIGKILL 后僵尸必然存在），或装 `DispatchSource.makeProcess` 统一收割

### H3. TunnelDetector 裸子串匹配误杀真实应用，实时+历史双重漏记
- **位置**：`Sources/NetScope/Core/TunnelDetector.swift` — `clientPatterns`（L19–58）；`Sources/NetScope/App/MonitorEngine.swift` — `applyApps`（约 L228–234、L279–284）
- **触发条件**：运行 Warp 终端（warp.dev，开发者常用）、系统守护进程 `warpd`/`networkServiceProxy`；`"surge"/"stash"/"xray"/"trojan"` 均为无边界子串匹配
- **影响**：剔除是无条件的（注释明确不加"隧道激活"前置），且历史入库 entries 来自剔除后的 merged——被误杀应用的流量**实时列表和历史库都不再记录**，不是只影响展示。语义与注释自称的"宁漏勿错"相反：这是"错杀"
- **复现**：运行 Warp 终端产生流量 → 面板与 24h Top 均无 Warp
- **修复**：`"warp"` 改精确名匹配（`== "warp" || == "warpd"`）；surge/stash 等改匹配 bundle id；剔除加 `isTunnelActive &&` 前置

### H4. `--demo` 截图管线不停网络通道，真实流量泄漏进官网截图
- **位置**：`Sources/NetScope/App/MonitorEngine.swift` — `loadDemoData()`（约 L422–480）；`NetScopeMain.swift` HeadlessRunner（L262–294）
- **触发条件**：`--demo --render-panel` 渲染 light+dark 多张时总耗时超过一个采样周期；`loadDemoData` 只停了 systemLoad，**appChannel/netChannel 未停**，下一批真实数据覆盖演示值
- **影响**：官网 PNG 出现用户真实应用名、真实速率与真实累计流量——正是 demo 注释声明要防的事；sparkline 同被污染
- **复现**：开着浏览器产生流量跑 `--headless --render-panel /tmp/x.png --demo`，检查 PNG 应用榜是否含真实应用
- **修复**：`loadDemoData` 开头置 `isPaused = true`（或 stop 两条通道 + invalidate watchdog）

### H5. headless/`--test-interval` 把测试值持久化进真实用户偏好域
- **位置**：`Sources/NetScope/NetScopeMain.swift` — HeadlessRunner.run（L196–199）与 `--test-interval`（L131）；`Sources/NetScope/App/Settings.swift` — `sampleInterval.didSet`（L82）
- **触发条件**：打包二进制跑 `--headless --interval 5`（HeadlessRunner 注释声明的用法）时 bundleIdentifier 是 `com.zdx8.netscope`，`Settings.shared.sampleInterval = clamped` 经 didSet **直接写进用户真实域**
- **影响**：自检每跑一次，用户采样间隔被悄悄改掉，下次 GUI 启动即生效；裸二进制虽是另一个域，但测试结果失真——双输
- **复现**：`defaults read com.zdx8.netscope | grep interval` → 跑一次 `--headless --interval 5` → 再 read，值已变 5
- **修复**：Settings 增加非持久化 override 通道，headless 只写 override；或结束时写回进入时原值

---

## 二、中危（18 项）

### M1. 失败计数器被 start() 清零 → abandon 分支死代码、总量可能冻结为 0
- **位置**：`Core/TrafficChannel.swift:start()`（L41）＋ `App/MonitorEngine.swift:checkHealth()`（L384–391）
- **触发**：nettop 连续失败时，看门狗 stall 重启调 `start()` → `consecutiveFailures = 0`，计数永远 0↔1 震荡，`>= 5` 永不可达
- **影响**：物理通道持续失败时 `isUsingPhysicalTotal` 恒 true，总量冻结 0 且回退分支不触发；无限重启无指数退避
- **修复**：清零移到"成功收到第一批"；abandon 判定加"连续失败且总运行时长 > X"

### M2. HistoryStore 写路径吞错：BEGIN 失败事务不存在、step 不检查 → 父桶静默清零
- **位置**：`Core/HistoryStore.swift` — `write/reaggregate`（L190–242）；未设 `busy_timeout`
- **触发**：(a) 外部进程持锁（sqlite3 CLI/备份工具/双实例）；(b) 磁盘满。`_ = exec("BEGIN IMMEDIATE;")` 失败被吞，后续 upsert 变 autocommit；reaggregate 的 DELETE 成功、INSERT SELECT 若 step 失败未检查 → 父桶被删空且不重试
- **影响**：周/月视图对应父桶静默清零，无日志不可定位
- **复现**：`sqlite3 traffic.db "BEGIN EXCLUSIVE;"` 挂住 → 等一个采样周期 → 周视图部分桶归零
- **修复**：init 加 `PRAGMA busy_timeout=3000;`；BEGIN 失败即放弃本批保留 pending；检查每个 step 返回值，失败 ROLLBACK + NSLog

### M3. headless 无单实例检测，与常驻实例并存双写同一 SQLite，且自检流量污染用户历史库
- **位置**：`NetScopeMain.swift:41–46`（headless 分支早于单实例检测）＋ `Core/HistoryStore.swift:87–95`
- **触发**：GUI 运行中跑 `--headless`；两进程各开 2 条 nettop、同开 `traffic.db`（无 busy_timeout）；自检期间 `record()` 还把自检机流量写进用户历史统计
- **影响**：SQLITE_BUSY 被吞静默丢数据；增量重复入桶，24h/周/月统计口径失真
- **修复**：headless 先走单实例检测，检测到宿主实例时 HistoryStore 传 nil；加 busy_timeout；自检默认临时库路径

### M4. 双实例同时启动竞态（登录项自启 + 手动双击）
- **位置**：`NetScopeMain.swift:53–66`
- **触发**：两进程都在对方完成 LaunchServices 注册前执行 `runningApplications(withBundleIdentifier:)`，双方 siblings 均空，双双通过
- **影响**：双徽标、4 条 nettop、两份 HistoryStore 并发写同一库、UserDefaults 互踩
- **复现**：脚本同时 spawn 两个二进制实例多次（时序敏感）
- **修复**：文件锁（`O_CREAT|O_EXCL` pid lockfile + 校验持锁 pid 存活）替代/补充 NSRunningApplication 检测

### M5. 单实例广播投递竞态 + 监听注册窗口期（已知问题的完整版）
- **位置**：`NetScopeMain.swift:58–65` ＋ `StatusItemController.swift:installReopenObserver`（L169–180）
- **触发**：① post 后立即 `exit(0)`，分布式通知异步 IPC，可能未达接收方；② observer 在 `applicationDidFinishLaunching` 才注册，启动后数百 ms 窗口期内广播被丢
- **影响**：双击图标想调出面板 → 第二实例退出、第一实例毫无反应
- **修复**：post 后延迟退出（RunLoop 再转一拍）；observer 注册前移到 main()，未就绪时记 pending 标志

### M6. 菜单栏自救状态机永久振荡（rebuildAttempts 跨周期清零）+ 自动隐藏菜单栏误判
- **位置**：`StatusItemController.swift:reviewBadgeWidth`（约 L218–242）
- **触发**：① 菜单栏真正满（只有迷你徽标放得下）；② 系统开「自动隐藏菜单栏」——整条菜单栏收起时 occlusionState 不含 .visible 被误判为"被挤"
- **影响**：full→compact→可见 10s→`rebuildAttempts = 0` 清零→切回 full→又被藏……每 ~12s 循环一次永不收敛；伴随图像重绘与最多 2 次 removeStatusItem 重建、右侧图标平移、popover 被强制收起
- **修复**：① `rebuildAttempts` 改为"全尺寸连续可见 ≥60s 才清零"，满栏机器最终稳定在 compact；② 区分"整条菜单栏隐藏"（比照 NSScreen maxY 与 item 窗口位置，此时跳过自救）

### M7. AlertCenter 授权未就绪时也写冷却时间，首个告警被吞 10 分钟
- **位置**：`Core/AlertCenter.swift:evaluate/post`（L65–68、83）
- **触发**：首次开启告警，系统授权弹窗等待期间 evaluate 已运行；超阈值应用 `lastAlertAt` 已写入，`post()` 内 `guard isAuthorized` 直接 return
- **影响**：该应用 10 分钟冷却内不再提醒；"开了告警没反应"
- **修复**：`post` 返回是否真正投递，仅成功才写 `lastAlertAt`；或未授权期间跳过 evaluate

### M8. `mach_host_self()` 每拍泄漏端口权利 [待验证]
- **位置**：`Core/SystemLoadProbe.swift:cpuTicks/memory`（L33–38、114–119）
- **触发**：每采样拍（1–5s）各调一次 `mach_host_self()`，send right 从不 deallocate，长跑数天累计数万次
- **影响**：内核 urefs 持续增长，达上限后 host_statistics 失败 → CPU/内存永久显示占位值（失效形态待实测）
- **修复**：`static let hostPort = mach_host_self()` 进程内复用，或每次调用后 `mach_port_deallocate`

### M9. `--dump-menu`/`--test-interval` 完成后裸 `exit(0)` 不 shutdown → 孤儿 nettop
- **位置**：`NetScopeMain.swift:applicationDidFinishLaunching`（L112–120、136–139）
- **触发**：调试入口 print 后直接 exit；引擎未 stop，nettop 在 pty 下忽略 SIGTERM，父进程退出后被 launchd 收养继续无限采样
- **影响**：每次 dump/回归泄漏 2 个常驻 nettop 占 CPU，违背 shutdown 自定不变量
- **修复**：抽 `gracefulExit(code:)`（先 `controller?.shutdown()` 再 exit），所有调试入口统一走

### M10. `physicalOnlyList` 切换导致历史口径混采
- **位置**：`MonitorEngine.swift:applyApps/observeSettings`（L184、L565–568）
- **触发**：VPN 用户切换"只统计物理链路"，appChannel 换 scope，同一 5 分钟桶内切换前后增量口径不同，upsert 累加进同一行
- **影响**：日/周/月统计从此口径不可解释（VPN 场景翻倍或骤降），无标记
- **修复**：历史入库固定 external 口径（与列表解耦），或表加 scope 列

### M11. CSV 解析：进程名含逗号 → 整行静默丢弃
- **位置**：`Core/ProcCounters.swift:NettopCSV.parse`（L47–58）
- **触发**：可执行名含逗号（如 `my,tool.1234`），nettop CSV 无引号转义，字段左移，UInt64 解析失败整行返 nil
- **影响**：该进程增量丢失、30s 后基准被清、流量从列表与历史库消失；无日志不可观测
- **修复**：解析失败行计数并暴露诊断；从行尾反向取可解析整数字段

### M12. 批次边界完全依赖表头单一信号 [待验证]
- **位置**：`ProcCounters.swift:isHeader`（L34–38）＋ `NettopPTY.consumeLocked`（L208–223）
- **触发**：某 macOS 版本 nettop 表头格式变化（前缀不再是 `,bytes_in`）
- **影响**：表头被当数据行丢弃 → 批次永不下发 → 判 stall → 看门狗每 5s 重启死循环，采样整体失效无提示
- **修复**：currentBatch 非空且超 `interval*2` 未见表头时按超时切批兜底；表头宽松匹配

### M13. 徽标速率进位窗口（999.5K→"1000K"）超出预留宽度裁掉箭头
- **位置**：`Support/MenuBarBadge.swift:render/draw`（L76–77、200–204）
- **触发**：速率落在 `[999.5K, 1000K)`（及其他单位同窗口），`ByteFormat.compact` 四舍五入成 4 位 "1000K"，宽度按 "↓999K"（5 字形）预留，`byClipping` + 右对齐 → 左侧箭头被裁
- **影响**：恰好是最显眼的高速时刻显示残缺 "000K"
- **修复**：测量串改 "↓1000K"，或 compact 中 `scaled >= 995` 时降档显示 "1.0M"

### M14. 徽标每秒重渲染 6 次，无节流
- **位置**：`StatusItemController.swift:bindUpdates`（L137–156）
- **触发**：6 个 @Published 独立触发 `updateBadge()`（含徽标根本不用的 `processRows`），每次新建 NSImage + 重建 tooltip + 重布局
- **影响**：长期无谓 CPU/GPU 开销，同帧背靠背重复渲染
- **修复**：`MergeMany(...).throttle(for: .milliseconds(250), latest: true)`；移除 processRows 触发源

### M15. 设置分段控件值不在候选集时无任何选中态
- **位置**：`Views/SettingsView.swift:SettingSegmentRow.body`（L204–205）
- **触发**：defaults 里 `sampleInterval=4`（钳制 1–5 但候选只有 [1,2,3,5]）或 `alertThresholdMBps=2.5`（候选 [1,5,10,20]）
- **影响**：分段控件全部未选中，用户看不到当前生效值
- **修复**：selection 不在 options 时高亮最接近项或显示"当前：4s" caption；钳制收窄到候选集

### M16. 分布式通知弹面板无鉴权无节流 → 本地 DoS/焦点窃取
- **位置**：`StatusItemController.swift:installReopenObserver`（L169–180）
- **触发**：同用户任意进程可无限频率 post `com.zdx8.netscope.showPanel`
- **影响**：收到即 `NSApp.activate(ignoringOtherApps:)` 抢焦点 + 弹面板；徽标被挤时还建 `.statusBar` 级悬浮窗——持续广播可让悬浮面板常驻遮挡（含密码框），可配合点击劫持
- **修复**：userInfo 携带启动时生成的密钥（存 0600 文件）校验；加 ≥2s 节流且仅"未显示"时响应

### M17. 构建/自检脚本用可预测 /tmp 路径，存在 TOCTOU 与残留
- **位置**：`Scripts/traffic-probe.sh:9,16,22` ＋ `Scripts/selfcheck/run.sh:8,10,27`
- **触发**：多用户机器上低权攻击者预建 `/tmp/netscope-traffic-probe` 符号链接指向受害者可写文件
- **影响**：`swiftc -o "$OUT"` 跟随符号链接覆盖目标；编译→执行间隙可被交换，受害者身份执行攻击者代码；且 probe 二进制从不清理
- **修复**：改 `mktemp -d`（loadcheck/run.sh:18 已是正确示范）+ trap 清理；执行前校验非符号链接

### M18. 冒名 bundle id 可阻断启动 [待验证]
- **位置**：`NetScopeMain.swift:53–66`
- **触发**：恶意 .app 声明 `CFBundleIdentifier = com.zdx8.netscope` 常驻；受害者启动 NetScope 误判"已有实例" → 广播后 exit(0)
- **影响**：无特权持久化启动阻断 DoS（需实测 `runningApplications` 是否收录未签名应用）
- **修复**：Launch Services 校验 bundle id 对应路径 == 自身路径，或改文件锁单实例

---

## 三、低危（20 项，精简）

| # | 位置 | 问题 | 修复方向 |
|---|---|---|---|
| L1 | `NettopPTY.deinit`（L257–260） | 只发 SIGTERM——pty 下被 nettop 忽略（代码注释自证），无 SIGKILL 兜底；master fd 未设 FD_CLOEXEC | deinit 走完整 teardown；spawn 前 fcntl FD_CLOEXEC |
| L2 | `ProcCounters.parse`（L57） | nettop 千分位逗号（`1,234,567`）未防御，出现即全行解析失败 | 解析前剥离 `,` |
| L3 | `ProcCounters.splitLines`（L69–79） | 非 UTF-8 行静默丢弃；1MB 缓冲清空可能吞掉表头致批次错位 | 解码失败降级 `String(decoding:)`；清缓冲前先切完整行 |
| L4 | `HistoryStore.deinit` 落盘闭包 `[weak self]` | 析构期间 flush 静默跳过，最后 ≤30s pending 丢失 | 改 strong self 或 close() 同步落盘 |
| L5 | `ProcessDirectory` identityCache（L42、L166） | pid 复用短暂误归因（≤30s）；缓存全清致下一批 proc_pidpath 尖峰 | 缓存条目带 rawName 校验；改 LRU 淘汰一半 |
| L6 | `TrafficAggregator.ingest`（L73–76） | pid 复用且新累计 ≥ 旧基线时差分爆冲，尖峰入历史库 | 结合可执行路径变化判 pid 换人 |
| L7 | `MonitorEngine.refreshHistory`（L150）+ topApps | 空库时 `since: 0` 全范围扫描万级行，图表空白但排行有数据 | first 为 nil 时直接置空返回 |
| L8 | `NettopPTY.stop/teardown` 经 `ioQueue.sync` 含 `usleep(80ms)` | 主线程同步阻塞 80–160ms（watchdog 每 5s 一次） | SIGKILL 直发（80ms 等待无意义）；restart 移后台队列 |
| L9 | `StatusItemController:installOcclusionWatcher` | Timer 挂调用线程 RunLoop + `assumeIsolated` 无前置检查（防御性缺口） | 统一 `RunLoop.main.add(.common)` + dispatchPrecondition |
| L10 | `NetScopeMain:installSignalHandlers`（L153–163） | SIG_IGN 到 source.resume() 之间的信号被吞（微秒窗口） | 接受风险并注释 |
| L11 | `MonitorEngine:observeSettings` asyncAfter | shutdown 后 0.25s 内挂起的 restart 仍可 spawn（stop() 不置 isPaused） | stop() 置 isPaused = true 或加 isShutdown 标志 |
| L12 | `MonitorEngine:handleAppFailure`（L352–358） | 主通道 5 连败进 .failed 终态，watchdog 停转，唯一恢复是手动暂停/继续 | failed 态保留低频重试 watchdog |
| L13 | `NetScopeMain:renderPanel` 等三处 | base 不含 ".png" 时 light/dark 互覆；replacingOccurrences 全替换；写失败不报 errno | 用 deletingPathExtension；失败带 errno |
| L14 | `AlertCenter.isAuthorized` | 授权回调后台线程写、主线程读，真实 data race | 赋值包回主线程或标 @MainActor |
| L15 | `SystemLoadMonitor:start/apply` | 暂停→恢复后首拍 CPU 用暂停时长作分母，全线趋近 0（低约两个数量级） | start() 清 lastProcessTimes/lastProcessAt |
| L16 | `AlertCenter.evaluate`（L59–64） | `>=` 恰等于阈值即计连续命中；暂停不 reset，resume 后旧告警闪现 | 改 `>` 或统一文案；togglePause 暂停分支补 reset() |
| L17 | `TrafficChartCard:liveSummaryOrHover`（L107） | "N 秒前"用当前间隔×索引假设等距，改间隔后混合间距失真（最多差 4 倍） | Point 记录真实时刻 |
| L18 | `SystemLoadMonitor.sample`（L107 vs L127） | cpuHistory 失败拍跳过、memoryHistory 每拍必加 → 两曲线永久差 1 点，悬停读数错配 | 失败拍补哨兵值保证对齐 |
| L19 | `TrafficChartCard` 切档/`NetworkTab.onAppear` | 主线程同步 SQLite 查询 + flush（queue.sync），月视图掉帧；打开面板重复查两遍 | 异步查询；去重复刷新 |
| L20 | 杂项 | ① `traffic.db` 明文存完整应用路径 + 未设 0600（本地隐私面）；② `OrphanReaper`/「关闭」按钮 kill 前 pid 复用 TOCTOU；③ ad-hoc 签名无公证；④ `Package.swift` unsafeFlags（未来供应链坑）；⑤ `MenuBarSparkline` 峰值用全量 60 点而非绘制窗口 40 点；⑥ PB 档缺失（>1000TB 显示异常）；⑦ `AxSegmented` 死代码、分段控件三处平行实现；⑧ 设置开关 VoiceOver 缺 accessibilityLabel；⑨ 全部文案硬编码中文；⑩ 徽标分隔带注释 13pt vs 实际 11pt、命中分界差 0.5pt；⑪ `ProcessListSection` body 每秒重复全量排序；⑫ 空态文案写死"5 分钟桶"与周/月档不符；⑬ DashboardView 重开面板残留设置页；⑭ live 档 <2 点时画布空白无占位；⑮ make_icon/selfcheck `try?` 吞错 | 各项独立小修 |

---

## 四、已确认无问题的面（防重复审查）

- **tick 回绕**：32 位回绕已处理，间隔不可能跨双回绕；首次采样建基线，无除零
- **时区/DST**：5m/30m/2h 桶均 epoch 对齐且互相整除，无本地时区边界问题
- **prune**：保留期余量（26h/8.5d/31.5d）充足，不会删当期数据；topApps SUM 排序已修项确认
- **Timer/sink 闭包**：全部 `[weak self]`，无强引用循环；Timer 显式 Main RunLoop（L9 缺口除外）
- **NSStatusItem 重建**：`removeStatusItem` 语义正确，徽标/命中动态取 button
- **SwiftUI 图表**：Catmull-Rom 两点退化与控制点钳制正确；悬停 idx 边界守卫完整；UInt64 累计 `&+` 防溢出
- **SQLite 线程安全**：全部 DB 访问收敛单一串行 queue

## 五、建议修复顺序

1. **立即**（崩溃/泄漏/隐私）：H1 NaN 防御（一行）→ H2 waitpid → H4 demo 停通道 → H5 偏好污染
2. **下一版**（数据正确性）：H3 误杀 → M1/M2/M3 采样失败与库写健壮性 → M6 自救振荡 → M7 告警冷却
3. **择机**（体验与防线）：M13/M14 徽标、M15 设置选中态、M16 通知鉴权、M17 脚本 mktemp、其余低危

---

## 六、实测修正后的最终处置（2026-11-30）

### 真实残留 6 项（均已修复）

1. **L2 千分位逗号** — `ProcCounters.parse`：反向取字段对 `1,234,567` 会取 `567`/`234` 解析成功但数值错误（静默错值比丢弃更糟）。修复：`inText/outText` 剥逗号。
2. **L16a 阈值边界** — `AlertCenter.evaluate`：`>=` 恰等于阈值即触发，与文案「持续超过」不符。修复：改 `>`。
3. **L16b 暂停告警残留** — `MonitorEngine.togglePause`：暂停分支缺 `alertCenter.reset()`，恢复后第一拍可弹「暂停前就该弹」的旧告警。修复：暂停分支补 reset。
4. **L11 shutdown 后挂起重启** — `MonitorEngine.stop`：不置 `isPaused`，observeSettings 挂起的 asyncAfter 在 shutdown 后 0.25s 内仍可 spawn。修复：stop() 置 isPaused（start() 恢复路径语义兼容）。
5. **L7 空库全扫描** — `MonitorEngine.refreshHistory`：空库时 `since: 0` 扫全保留期桶且「图表空白但排行有数据」。修复：series 为空时直接置空返回。
6. **L3 解码降级** — `ProcCounters.splitLines`：非 UTF-8 行整行静默丢弃。修复：改 `String(decoding:as:)`，数字字段（行尾 ASCII）必保，只损名字可读性。

### 验证结果

- `swift build -c release` 通过（47s）
- 自检 **225 项全过**
- headless 实测：状态实时、隧道 utun5/6/7 检测正常、总量物理网卡口径、应用榜真实归属（归因穿透正常）、「历史库不可用」证明 headless 历史隔离（M3 修复行为）生效、空库不扫全库（L7 修复生效）
- 裸二进制偏好域历史污染（`NetScope` 域 interval=5）已 `defaults delete` 清理

### 未修（取舍记录）

- L19 主线程同步 SQLite 查询（月视图掉帧风险）：需异步化改造，留待下版
- pid 复用误归因（L5/L6/OrphanReaper TOCTOU）：需 starttime 校验重构，概率极低
- 可访问性/本地化/AxSegmented 死代码/UI 微瑕（L17/L18/杂项）：体验类，择机处理
