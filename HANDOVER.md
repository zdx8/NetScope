# NetScope 交接文档

> 版本 1.4.0（build 261207.0008）· 2026-12-07 · 本机实测，非交付时回溯文档

---

## 1. 一句话结论

一个 macOS 菜单栏常驻的应用级网络流量监控小工具，**可交付、当前已在本机运行**。
面向「想知道刚才到底是谁在偷偷跑流量」的个人使用场景：点开面板 3 秒内能看出是哪个应用在下载/上传；
1.2.0 起菜单栏徽标直出 CPU / 内存 / 网络，点开是「清理释放」与「系统功能」两块面板；
1.3.0 起系统功能页带实时 / 日 / 周 / 月四档流量统计，图表与应用排行同步换档。

1.1.4 之后的版本**尚未发 Release、也未同步线上官网**（原因见第 6 节：临时签名 + 依赖 `nettop` 私有输出格式）；
2026-11-19 已随 1.3.1 发布：`docs/` 截图与 `index.html` 文案均为 1.3.1，Release 附 `NetScope-macOS-arm64.dmg`（固定命名永久链接）。

## 2. 交付物与位置

| 交付物 | 路径 | 版本 | 校验 |
|---|---|---|---|
| 应用包 | `dist/NetScope.app`（已装到 `/Applications`） | 1.4.0（发布产物，同 DMG 内一致） | SHA-256（可执行文件）`7b9d8c7e8a6f4cb0bd37efe28d03cb0728f52daf70ef98c24465b57eb72d0414`；DMG `5e9480bfb6b49db5fdfae63763d3d91aed7c3bfe5c193232a9024b33c5f2bf9c`（即附件 `.sha256` 内容） |
| 源码 | `~/AiWork/SoftwareDevelopment/NetScope` | 见 git log | — |
| 界面快照 | `docs/panel-light.png`、`panel-dark.png`、`panel-day[-light/-dark].png`、`panel-week[-light/-dark].png`、`panel-month[-light/-dark].png`、`panel-settings[-light/-dark].png`、`panel-system[-light/-dark].png`、`menubar-badge[-light/-dark].png` | — | **2026-11-30 按 1.3.3 发布版二进制 + demo 合成数据全量重渲染**（720×1120，2× 密度）：网络页四档浅 + 深两套、系统页浅 + 深、设置页浅 + 深、菜单栏徽标浅 + 深。离屏渲染 + demo 合成数据，无真实使用记录。旧命名（`panel.png`、`panel-day.png`、`panel-week.png`、`panel-month.png`、1.2.0 时代的 `panel-cpu/memory.png`）已删除——`panel-cpu/memory` 指向的系统页已由 `panel-system-*.png` 取代 |

- `.app` 整包约 3.9 MB（可执行文件 1,743,488 字节）。其余体积来自 libsqlite3 与 UserNotifications 的链接。
- **线上已是 v1.4.0**（Release + DMG 附件 + Pages 均已上线，2026-12-07）：仓库 <https://github.com/zdx8/NetScope>，官网 <https://zdx8.github.io/NetScope/>。2026-11-30 起本机代理对 `github.com` 的拦截解除，git push/fetch 已恢复正常直推（Git Data API 复刻降级为兜底，脚本模板见 `/tmp/push_132.py`）
  （Pages 源 = `main` 分支 `/docs`），Release `v1.3.3` 附 `NetScope-macOS-arm64.dmg`（固定命名永久链接）。
  仓库曾名 `NetScope-macOS`，2026-11-30 改名 `NetScope`（git/Release 旧链接 301 重定向；**Pages 旧地址 404 不重定向**，链接已同步进 docs/README/HANDOVER/使用说明）。
- 临时签名（`codesign --sign -`），仅本机可双击运行。

## 3. 怎么跑起来

实测环境：**macOS 27.2 (26B118) / Xcode 27.1 (27A9275) / Swift 6.4 / arm64**

```bash
cd "~/AiWork/SoftwareDevelopment/NetScope"

# 一条命令：编译 → 图标 → 组装 .app → 签名 → 启动
bash Scripts/build_app.sh

# 只要产物不启动
bash Scripts/build_app.sh --no-open
```

耗时实测：**首次构建 23.68 秒**（含 SwiftPM 全量编译），**增量构建 6–7 秒**。
产物落在 `dist/NetScope.app`，双击即可运行；`open dist/NetScope.app` 等价。

前置条件：
- 需要 `/usr/bin/nettop`（macOS 自带，无需安装任何东西）。
- **不需要 root**：实测普通用户即可读到全系统各进程的累计字节数（能看到 `mDNSResponder`、
  `networksession` 等系统守护进程的计数）。
- 不需要辅助功能权限、屏幕录制权限、完全磁盘访问权限。

## 4. 架构与关键设计

```
NetScopeMain (@main)
└── AppDelegate
    ├── StatusItemController        单个 NSStatusItem（内部三段 CPU｜内存｜网络）+ 三个懒建 NSPopover + 右键菜单
    │   ├── MonitorEngine (@MainActor, ObservableObject)
    │   │   ├── TrafficChannel(.external)   应用归属通道
    │   │   │   ├── NettopPTY               pty + posix_spawn，读 nettop CSV
    │   │   │   └── TrafficAggregator       累计值 → 速率差分
    │   │   ├── TrafficChannel(.physical)   总量通道（只算 en*）
    │   │   ├── TunnelDetector              识别活动 utun / VPN 客户端
    │   │   ├── ProcessDirectory            pid → 名称/图标/聚合键
    │   │   └── SystemLoadMonitor           CPU / 内存 + 进程级采样（暂停同步停）
    │   │       └── ProcessLoadProbe        libproc：cpu 时间 / phys_footprint
    │   ├── PanelView               网络面板（固定 360×520，无 CPU/内存）
    │   │   ├── Sparkline           Canvas 双线曲线
    │   │   └── AppRowView          单行：图标 / 名称 / 双速率 / 占比条
    │   ├── LoadDetailView          CPU / 内存详情（共用 LoadChart + ProcessListSection）
    │   └── MenuBarBadge            单项三段徽标：布局/绘制/命中区间
    └── Support/Astryx.swift        设计令牌（色/字号/间距/圆角/阴影）与 Card/Chip/Meter/按钮
    └── OrphanReaper                启动时清理遗留 nettop
```

数据流：`nettop stdout(pty) × 2 → 按行切分 → 按表头分批 → 差分得速率 → 按 app bundle 聚合 → 主线程刷新 UI`

### 决策 1：用 pty 驱动 nettop，而不是反复 fork

- **为什么**：`nettop -L N` 的采样窗口固定 30 秒（实测 `-L 1 -s 1` 与 `-L 3 -s 1` 都是 30.0 秒），
  没法用它做秒级采样；`-L 0` 接管道时 stdout 全缓冲（4 KB），实测延迟数秒且进程被杀会丢数据。
- **代价**：要自己 `openpty` + `posix_spawn` + 管理 fd 生命周期，比管道多约 80 行；
  并且 **nettop 在 pty 下会忽略 SIGTERM**（见决策 3）。
- **什么条件下推翻**：直接用 `NetworkStatistics` 私有框架（nettop 的底层），能省掉子进程与 pty，
  但需要 dlsym 私有符号，跨系统版本风险更高。当前选择更稳。

### 决策 2：聚合键统一取「最外层 .app 路径」

- **为什么**：初版让 `NSWorkspace.runningApplications` 用 `bundleIdentifier`、
  让 `proc_pidpath` 用可执行路径，结果同一个 FlClash 被拆成两行（实测）。
  统一到「可执行文件 → 向上第一个最外层 .app」后，Chrome 的多个 Helper 也能自动并进一条。
- **代价**：`/usr/libexec/*` 这类系统守护进程找不到 .app，只能用进程名 + 齿轮图标；
  同一 Xcode 内部的构建子进程会被算进 Xcode 名下（对本用途可以接受）。
- **什么条件下推翻**：需要区分「应用本体」与「其 XPC 服务」时，改用 `NSRunningApplication.bundleIdentifier`
  加一层父子映射表。

### 决策 3：退出时 SIGTERM 之后必须补 SIGKILL

- **为什么**：实测 nettop 在 pty 下**不响应 SIGTERM**（同一命令接管道时正常退出），
  `kill(2)` 却返回 0。只发 SIGTERM 会让 nettop 被 launchd 收养后在后台长期每秒采样。
- **代价**：退出路径多了 80 ms 等待。
- **什么条件下推翻**：如果将来发现 nettop 在 pty 下能响应 TERM（系统版本行为变化），可以省掉这一刀。

### 决策 4：速率历史 60 个点，且按 pid 真实时间差摊平

- **为什么**：nettop 只列出「当前持有 socket」的进程，一个进程可能这秒有连接、下秒没有。
  一消失就丢基准会让它再次出现时被当成新进程、速率归零，那段字节凭空消失。
  改为保留 30 秒基准，并用该 pid 的真实时间差（而非全局采样间隔）算速率。
- **代价**：进程重新出现的那一次采样，瞬时速率会略偏高（流量被摊到 1 秒里）。
- **什么条件下推翻**：需要严格瞬时速率时，改用 nettop 的 `-d`（delta 模式）直接取增量。

### 决策 5：双通道采样——列表看全接口，总量只认物理网卡

- **为什么**：nettop 按 socket 所在接口归因。`-t external` 把 utun / bridge / vmnet 全算进来，
  同一份数据在虚拟接口和物理接口各出现一次。实测一次采样里 `-t external` 合计 **23,575 B**，
  `-t wifi -t wired` 只有 **10,758 B**，差的 12,817 B 全部来自虚拟接口（limactl 6478、
  tailscale 6078、syspolicyd 4417）。虚拟机（Lima / Docker）的 bridge / vmnet 同理，
  所以这个改动不只修 VPN。
- **做法**：两条通道各司其职——`.external` 出应用列表（覆盖所有应用，含走隧道的那部分），
  `.physical` 出总量（网卡真实跑过的字节）。
- **为什么不剔除 VPN 客户端**：它在物理链路上的流量是真实发生的字节，删掉就是漏统计；
  而且用户明确要求能看到 VPN 类应用自身的流量。代价是「客户端的密文」与「隧道内应用的明文」
  互为副本，各应用之和会大于总量——用行内盾牌标记 + 悬停说明来交代，而不是把行藏起来。
- **代价**：多一个 nettop 子进程（实测 CPU 0.16%→0.27%，内存 41.3→43.4 MB）。
- **什么条件下推翻**：能拿到「进程 → 接口」的归属映射（直接调 NetworkStatistics 私有框架读
  NStatSource）时，可以精确到每条连接，进而给每个应用标注「这份流量走隧道还是物理链路」。

### 决策 6：隧道判据用「utun 上有 IPv4」

- **为什么**：只需要知道「当前有没有 TUN 型 VPN」，用来决定标题上是否打 VPN 标记、
  以及解释列表之和为什么可能大于总量；不需要知道是哪个进程建的隧道。
- **判据**：`utun*` 上分配了 IPv4 地址。macOS 会给每个 utun 都发 `fe80::` 链路本地地址
  （utun0–4 这类系统内部接口就是这样），用 IPv4 能干净地区分——实测本机 utun5
  （Tailscale，100.x.y.z（实测具体值隐去））与 utun6（FlClash，198.18.0.0）有 IPv4，utun0–4 没有。
- **代价**：只跑 IPv6 的隧道识别不到，此时不显示 VPN 标记（总量依然准确）。
- **什么条件下推翻**：需要按隧道做分流统计时，必须拿到接口与进程的映射。

### 决策 7：历史用 SQLite + 30 秒落盘节流

- **为什么用 SQLite**：系统自带 `libsqlite3`（实测 3.54.0），零第三方依赖；按天聚合的查询
  （今日合计、7 天序列、Top N）用 SQL 一句话，JSON/plist 要全量读写。
- **为什么节流 30 秒**：采样每秒一次，逐秒 UPSERT 会把磁盘写入放大 30 倍，而这份数据的粒度
  只是「天」。代价是崩溃最多丢 30 秒，可接受。
- **为什么口径用 external**：历史里的「Top 应用」要与实时面板看到的一致。代价同列表——
  走 TUN 时 VPN 客户端与隧道内应用会各记一份。
- **什么条件下推翻**：需要秒级回溯（比如画某天的流量曲线）时，得改成按分钟分桶，写入频率也要提高。

### 决策 8：告警必须连坐三次才发

- **为什么**：瞬时速率极易冲高（下载刚开始那一秒就会飙到峰值），单次超阈值就推送会把功能
  变成噪音，用户第一件事就是关掉它。
- **规则**：连续 3 次采样都超阈值 + 同应用 10 分钟冷却 + 掉出阈值立即清零计数。
- **代价**：真正持续的大流量会晚 2 秒提醒。
- **什么条件下推翻**：用户明确希望「一开始下载就提醒」时，把 `minConsecutive` 调到 1。

### 决策 9：CPU / 内存走 Mach `host_statistics`，不解析 `top` / `vm_stat`

- **为什么**：`top` / `vm_stat` 的输出格式随系统版本变化，解析文本既慢又脆；本机实测沙箱环境下
  `top` 直接返回 `operation not permitted`。`host_statistics` 是活动监视器同款接口，
  两次 syscall 在微秒级，1 秒采样对自身 CPU 占用无可测影响。
- **CPU 口径**：`HOST_CPU_LOAD_INFO` 累计节拍差分。实测每核每秒约 100 拍（10 核机器 1000 拍/秒），
  32 位计数器约 **49.7 天**回绕一次 —— 差分必须按 32 位回绕处理（`SystemLoadProbe.delta`），
  否则长开机时长的机器会算出负增长、占用率恒为 0。
- **内存口径**：`HOST_VM_INFO64`。已用 = 应用内存（internal − purgeable）+ 联动（wire）
  + 压缩（compressor），不含文件缓存 —— 与活动监视器「已使用内存」同口径。
  若把缓存算进去，macOS 拿空闲内存做缓存会让利用率长期贴近 100%，失去参考意义。
- **曲线刻度**：固定 0–100%，不做峰值归一化。5% 的 CPU 画满整高会让人误判负载；
  迷你图内加 50% 淡参考线，让固定刻度可被读出。
- **代价**：内存公式是活动监视器的近似（Apple 未公开精确权重），与内核的「内存压力」
  不是同一指标；判断是否吃紧要同时看压缩内存与 swap。

### 决策 10：菜单栏拆成三个独立 statusItem，且只为「要显示的项」创建

- **为什么**：需求是「点哪个图标看哪个详情」，一个 NSStatusItem 只能绑一个 popover；
  三项各自成项后，点击目标与内容天然一一对应，顺带得到三项独立的显示开关。
- **布局顺序**：`NSStatusBar` 把**后建**的项放在已有项左侧，所以按「内存 → CPU → 网络」创建，
  屏幕上从左到右才是「网络 · CPU · 内存」（`MenuBarSlot.creationOrder` 就是这条约定）。
- **按需创建，而不是先建再 `isVisible = false`**：隐藏的 statusItem 依然参与菜单栏布局。
  实测三项全建、只显示一项时，那一项也被推走（出现在刘海下方、与相邻项坐标重叠），
  改成「只创建可见项、切换时 remove + 重建」后恢复正常。代价是切换开关时 item 重建（低频）。
- **徽标等宽**：百分比文字区固定 32pt（`100%` 的实测宽度），数值在 `9%`/`42%`/`100%` 间跳变时
  徽标宽度不变，右侧相邻图标不会被推着左右抖。
- **什么条件下推翻**：菜单栏放不下三项时（见已知问题），可以考虑合并成一个宽徽标 + 命中区
  分区点击，但那会牺牲「点击目标 = 面板内容」的一一对应。

### 决策 11：1.1.6 把三项合并成单项三段，并用 Astryx 重做界面

- **合并的触发条件被触发了**：决策 10 写的「放不下就合并」在本机确实发生。三项共约 159pt，
  而刘海右侧可用区只有 790pt、已被 13 个其它项占满，macOS 静默把我们的项藏起来。
  合并后整块 141pt（CPU 31 + MEM 31 + 网络 47 + 两条分隔带 26 + 内边距 6），省下约 18pt；
  更重要的是只剩一个 item，不再有「隐藏项仍占布局、把可见项一起挤走」的问题。
- **一个按钮如何做到「点哪段弹哪段」**：徽标仍是一张 NSImage，`MenuBarBadge.layout(state)`
  返回每段的矩形（图像坐标系）。点击时把鼠标点换算到图像坐标（要减去按钮内居中留白），
  再按区间命中；落在分隔带上归**右边**那段，避免出现点了没反应的死区。
  popover 的锚点用该段矩形，箭头正好指在被点的那段下方。
- **Astryx 的移植方式**：Astryx 是 React/StyleX 的 Web 设计系统，原生端不可能直接依赖。
  做法是把它 `neutral` 主题的令牌逐条映射到 `Theme` / `Ax`：
  `background-body #F1F1F1/#1B1B1B`、`background-surface #FFFFFF/#262626`、
  `text-secondary #474747/#9E9E9E`、`border` 黑 8% / 白 10%、`radius 6/10/12`、
  间距 4pt 阶梯、字号 `14/12/10/17/28`。卡片、胶囊 chip、3pt 占比条、ghost/primary 按钮
  按 Astryx 的几何自己实现（`Support/Astryx.swift`）。
  **刻意偏离**：三级文字用 `#6A6A6A`（Astryx 的 disabled 色只有 3.0:1 对比度）；
  上行/下行/CPU/内存保留彩色数据色——Astryx neutral 是单色系统，全灰会让上下行只能靠位置区分。
- **固定尺寸面板**：`Ax.panelWidth/Height = 360×560`（1.2.1 从 520 加高，给流量统计卡腾位），三个面板同高；内容区自己滚动。
  列表高度取「整行整数倍」（进程 5×34+4 分隔线 = 174；网络 5×36+4+表头 = 209），
  避免最后一行被裁成半截文字。`NSHostingController.sizingOptions = []` 关掉自动尺寸，
  否则 SwiftUI 会把 popover 拉成内容高度，固定高度失效。
- **进程级采样为什么不用 `ps`**：`ps -o %cpu` 是「自进程启动以来的平均占用」，
  长时间运行的浏览器永远显示 0.3%。改用 `proc_pid_rusage` 的累计时间做差分（活动监视器同源）。
  **关键坑：`ri_user_time`/`ri_system_time` 的单位是 mach 绝对时间节拍，不是纳秒。**
  本机 timebase 是 125/3，直接除以 1e9 会让所有进程占用小 41 倍（实测忙等 1 秒只报 0.023）。
  必须 `ticks × numer / denom` 换算；自检里用「忙等 0.25 秒应接近 100%」端到端守住这条。
- **口径**：进程 CPU 按**单核**计（跑满 8 核 = 800%），与活动监视器一致，所以各项之和
  除以核心数才等于顶部系统占用；内存用 `ri_phys_footprint`，与活动监视器「内存」列同源。
  同一应用的多个 Helper 合并为一行（与网络列表的聚合键一致）。
- **什么条件下推翻**：若以后要支持「一段一条曲线」这类自定义组合，单项三段的固定布局
  需要重做成可配置的段列表；当前三段是硬编码顺序（CPU → 内存 → 网络）。

### 决策 12：1.2.0 三个面板合并成「清理释放 / 系统功能」两页，网络曲线卡移除

- **动机**：1.1.6 的三个独立详情重复太多（三个列表、三块曲线），用户点名「用选项栏切换详情，
  只做两个详情」。`PanelRouter` 持有两页状态：`tab`（cleanup / system）与 `sort`（按 CPU / 按内存），
  菜单栏槽位经 `route(to:)` 映射到「页 + 默认排序」；面板顶部用 `AxTabBar`（文字 + 2pt 下划线）切换。
- **清理释放页**：CPU 与内存双卡并排，`DualLoadChart` 把两条线叠进同一 0–100% 刻度
  （只给 CPU 填渐变，否则两团填充互相糊）；列表排序是两颗胶囊 chip，`ProcessMetric` 抽在
  `Core/ProcessMetric.swift`（自检只编译纯逻辑层，不能依赖 SwiftUI）。
- **系统功能页**：参考图要的是磁盘/温度/风扇。**温度与风扇拿不到**——AppleSMC 的
  `IOServiceOpen` 能打开（kIOReturnSuccess），但 `SMC_CMD_READ_KEYINFO` 对所有键（含 `#KEY`）
  都返回 `0x84`「键不可读」，无特权助手时 SMC 用户客户端已被封死（type=0/1 两种连接、
  两种 keyInfo 缓冲布局都试过）。宁可不显示假数据：**磁盘占用**（`statfs("/")`，f_bavail
  口径与「关于本机」一致）保留展示；**散热/开机时长 1.3.1 撤下**（`SystemStats` 仍在采样、
  自检仍覆盖，恢复展示直接接回），该格让给磁盘与速率。
- **排版坑**：三格统计用 `maxWidth: .infinity` 时 SwiftUI 的分配规则是「各自理想宽 + 剩余均分」，
  「1 天 9 小时」理想宽最大，列被撑到近半、分隔线歪斜。1.3.1 改为对齐清理释放页指标卡的
  左对齐块（`maxWidth: .infinity` 各占一半 + 中缝 1pt 分隔线），不再依赖理想宽均分。
- **网络曲线卡移除（1.3 反馈「系统功能这部分去掉」）**：徽标与应用列表已覆盖速率信息，
  曲线属于重复展示；原挤在网络行右端的「实时/历史」切换随之删除，`HistorySection.swift`
  与 `PanelRouter.SystemMode` 一并移除。**引擎的历史采集与 SQLite 落盘保留**（`--demo` 自检还在用），
  以后要恢复展示直接接回即可。曲线卡腾出的高度全部让给应用列表（`frame(maxHeight: .infinity)`）。
- **1.3 反馈「菜单栏图标紧凑一些」**：内边距 3→2、分隔带 13→11pt、网络图标 12→11、
  百分比字号 10→9.5，整块 141pt → **129pt**（按钮含系统留白 157 → 145）。字号没有再压——再小看不清。

### 决策 13：菜单栏点击命中 = 「按下当刻记录位置 + 徽标矩形校验」，收起语义单独处理

- **为什么不能在 action 里读鼠标**：状态项的 action 在 mouseUp 之后派发，且实测会被系统
  **重复派发**——其中一次是「收起面板的那一下」被重新投递，坐标按另一个窗口原点换算，
  能离谱到 `buttonX=-80`（点 1152 读到 1186、读出 1327 都出现过）。这正是用户报的
  「点 CPU 弹内存」的成因。`NSApp.currentEvent.locationInWindow` 恒等于按钮中心（归一化），
  本地监听器拿到的**事件对象**也是同一份归一化事件，都不可用。
- **现在的做法**：`NSEvent.addLocalMonitorForEvents` 在 mouseDown 当刻读 `NSEvent.mouseLocation`
  （真实用户点击时 = 按下点），立刻用 `badgeScreenRect().insetBy(dx:-2,dy:-2)` 校验：
  **不在徽标内 → pressLocation = nil，整个点击作废**（handleClick 里直接 return）。
  幽灵重放与键盘触发都走这条路被丢掉，面板不会被切走。
- **收起语义**：`.transient` popover 在鼠标按下时就先被系统按「点到面板外」收起，
  动作回调随后才到，`isShown` 已是 false——只凭它判断会把这次点击当成「打开」，
  于是再点徽标永远关不掉。`popoverDidClose`（非程序主动收起时）记录 `lastAutoCloseAt`，
  400ms 内的下一次点击按「收起」处理。面板开着时点徽标 = 收起，**不区分段**——
  换页交给面板里的选项栏，这样即使命中差 1pt 也不会「想关却换了个页」。
- **诊断**：`NETSCOPE_TRACE_CLICKS=1` 打开 stderr 追踪（DOWN/ACTION/HIT/POPOVER/CLOSE/RECT 六类，
  含事件时间戳），徽标屏幕矩形一变就打一行 RECT——别的状态项增减会整体平移徽标，
  自动化点击的固定坐标随之失效，这行就是用来重算的。
- **什么条件下推翻**：若 macOS 后续版本把状态项 action 的重放修掉，
  监听器与矩形校验可以简化；若要做到「开着面板点另一段直接换页」，
  需要先把重放点击可靠地识别出来（例如按 `event.timestamp` 去重，实测未验证）。

### 决策 14：流量统计四档 = 分层时间桶持久化，图表与应用排行同步换档

- **需求**（2026-11-19）：「流量统计改造，分为实时，日图表（5 分钟平均值）周图表（30 分钟平均值）
  月图表（2 小时平均值），程序里面也要同步统计显示」。1.2.1 的按天柱状图（14/8/6 桶）被整体替换。
- **为什么分三层**：月视图 = 30 天 × 288 个 5 分钟桶 ≈ 一万多桶，每次开面板都现算太重。
  增量先写 5 分钟桶；每次落盘（30 秒节流）把**受影响的父桶**（30 分钟、2 小时）DELETE 后
  从 5 分钟源桶重新 SUM 覆盖写。父桶从**批次实际所属的桶**推算——flush 可能横跨两个
  5 分钟桶，按「当前时间」算会漏算。父桶反复重算，所以必须覆盖写而非累加 UPSERT，
  否则旧值越加越大（自检专门断言了「flush 两次仍等于源桶之和」）。
- **查询各走各的层**：日视图查 5 分钟层（288 点）、周视图查 30 分钟层（336 点）、
  月视图查 2 小时层（360 点），行数都在几千以内；历史档应用排行同理。
  桶按 epoch 取整对齐（300/1800/7200 彼此整除），任何时刻只属于每层唯一一个桶。
- **「平均值」的实现**：库里存的是桶内累计字节，UI 显示速率 = 字节 ÷ 桶宽秒数。
  汇总行给区间累计总量，曲线 Y 轴自动定标并在右上角标峰值。
- **应用列表同步换档**：实时档是现有引擎速率排行；历史档查 `topApps(granularity, since:)`，
  行显示区间累计，图标用 `NSWorkspace.icon(forFile:)`（app_key 就是可执行路径）。
- **旧表退役**：`daily_app_traffic` 停写停清理，已存在的旧数据保留在库里不迁移——
  分层桶从 1.3.0 装上那一刻重新积累（已知问题里有冷启动平线的说明）。
- **什么条件下推翻**：若以后要「小时/分钟级下钻 Top 应用」，5 分钟层保留期（26h）需要放宽；
  若数据量涨到影响 flush 延迟，聚合重算可改成后台增量而非同步覆盖（当前实测无感）。

### 决策 15：1.3.2 面板重构——「系统 / 网络」两页 + 独立设置页

- **结构变化**：SystemTab（系统+流量混合页）与 CleanupTab（清理释放页）删除，拆成
  `ResourcesTab`（系统：磁盘占用 + 程序列表）、`NetworkTab`（网络：速率 KPI + 流量统计卡 + 应用列表）、
  `SettingsView`（独立设置页，顶部导航返回 + 四张设置卡，含 1.3.1 的外观三档与「至少保留一项」约束）；
  组件层新增 `TrafficChartCard`（四档双线曲线）、`TrafficAppList`（应用排行）、`PanelListCard`/`AxStatusBadge`。
- **路由语义漂移**：`PanelRouter.tab` 的枚举名仍是 `.cleanup/.system`（现语义 = 网络/系统页），属命名债；
  功能映射正确（CPU/内存徽标 → 系统页、网络徽标 → 网络页）。
- **已补齐**：`renderPanel` 原本固定渲染网络页，系统页无 CLI 渲染入口——2026-11-30 新增 `--panel-page network|system`，快照重渲染缺口关闭。

### 决策 16：1.3.2 流量归因穿透——转发型代理从应用榜剔除，采集补回环

- **问题**：FlClashCore 等转发型代理在物理网卡（en*）上的行是**全体走代理应用的总和**。
  TUN 模式下应用流量在 utun 上已归应用本身（nettop per-flow 实测归属正确）；系统代理模式下
  应用流量走 `127.0.0.1 → 代理端口`、接口归属 loopback，被 `-t external` 筛掉——榜上只剩代理的
  转发总和，看起来「所有流量都是 FlClash 的」。
- **修法两步**：① `InterfaceScope.external` 补采 loopback（`-t external -t loopback`，实测叠加合法、
  节奏不变）；② `applyApps` 按 `TunnelDetector`（22 个客户端名模式，宁漏勿错）剔除隧道客户端进程行，
  不加「隧道是否激活」前置——FlClash 开系统代理时 utun 无 IPv4 但行依旧是转发总和。
- **取舍**：客户端自用流量（更新检查等极小量）随之隐藏；回环上的本机 IPC（XPC、本地服务）计入
  应用口径（量级远小于外网流量）。下游（历史入库、告警、聚合行）自动对齐。
- **topApps 排序存量 bug（1.3.0 起）一并修复**：SQL `ORDER BY (bytes_in + bytes_out)` 的裸列名在
  GROUP BY 下解析为组内任意一行的原始值而非 SUM——实测 104.7GB 的 FlClash 被排到第三。
  改为 `ORDER BY SUM(bytes_in) + SUM(bytes_out) DESC`，自检新增「跨桶累计必须压过单桶大值」断言
  （旧 SQL 下确实 FAIL，有效性闭环）。
- **历史库清理**：发布时一次性删除库中隧道客户端的旧行（FlClash 104.7GB、Tailscale 8.9GB 等，
  备份在 `traffic.db.backup-20261122`）；新数据起为真实归属。

### 决策 17：1.3.2 菜单栏被挤自救——迷你徽标 + 状态项重建

- **背景**：菜单栏右侧放不下时 macOS **静默**把状态项藏起（item 仍在、窗口被弃置到
  `screenX=0 screenY=-11`，不报错不提示不恢复）——accessory 应用没有任何交互入口，用户无从挽回。
  2026-11-22 实测复现：启动那一刻菜单栏满员，徽标被藏且**永不自动恢复**。
- **实测两条关键系统行为**：① 被藏后换窄图像，系统**不会**重新排布（位置分配卡死在创建时）；
  ② 销毁重建（`removeStatusItem` + 重建）会强制系统按当前空间重新分配。
- **自救状态机**：每 2s 轮询 `occlusionState`（无系统回调只能轮询）→ 全尺寸被藏 → 切迷你徽标
  （`MenuBarBadge.State.compact`，只画 network 图标约 15pt，点击整段命中弹网络页）→ 仍被藏则重建
  状态项（最多 2 次、间隔 10s，防真满栏时无限挣扎）→ 可见 10s 后试回全尺寸。
- **headless 自检超时自适应**（顺带修复）：`--headless` 无 `--interval` 时用 settings 的采样间隔，
  固定 22s 超时在 5s 间隔下只够 4 批、稳定误判失败；改为按实际间隔动态算
  target（18/interval，min 3 max 8）与 timeout（target×interval+14s）。注意裸二进制与打包 app 的
  偏好域不同（进程名 vs bundle id），实验性 `--interval` 写入会污染裸二进制域。

## 5. 已完成 / 未完成 / 已知问题

**已完成**
- 秒级采样、按应用聚合、总速率与本次累计
- **菜单栏单项三段（1.2.0 收紧到 129pt）**：`42% CPU ｜ 79% MEM ｜ 🌐 ↑1.2M ↓8.4M`，竖线分隔；
  点哪段弹哪段（按下当刻记录 + 徽标矩形校验，重放点击丢弃），三段可单独关闭，网络段可切成 40 点趋势图
- **清理释放页**：CPU 与内存双卡并排 + 双曲线同刻度，程序列表「按 CPU / 按内存」两档排序，
  悬停行尾出现「关闭」可一键结束应用（`kill(pid, SIGTERM)`，跳过 pid ≤ 1）
- **系统功能页（1.3.1 指标卡样式）**：左「磁盘占用」（琥珀图标 + 24pt 占用率 + 可用/总量明细行）
  ｜ 右「本机速率」（蓝色图标 + 上行在上、下行在下，各自带语义色箭头，24pt）；
  下方 **流量统计卡**（实时 / 日 / 周 / 月四档双线速率曲线）+ 应用列表（实时档按速率排序，
  历史档按该时间段累计排序，列表头带范围文案）
- **流量统计四档（1.3.0）**：实时 = 引擎内存 60 点速率曲线；日 = 5 分钟均值 × 288 点；
  周 = 30 分钟均值 × 336 点；月 = 2 小时均值 × 360 点。下行蓝 / 上行橙双线自动定标，
  右上角标定标峰值，横轴标起止时间，汇总行给区间累计
- **分层时间桶持久化（1.3.0）**：增量落 5 分钟桶（保留 26h），落盘时自动聚合 30 分钟桶（8.5 天）
  与 2 小时桶（31.5 天），覆盖写不翻倍；查询按层走，月视图只扫 360 桶
- **流量告警**：连续 3 次超阈值才通知，同应用 10 分钟冷却
- **Astryx 设计系统**：颜色/字号/间距/圆角/阴影/描边全部按 meta/astryx `neutral` 令牌实现，
  卡片 + chip + 占比条 + ghost 按钮；面板统一固定 360×560，顶部选项栏切换两页
- **总量口径**：双通道采样——列表用全接口+回环（覆盖走隧道的应用与系统代理流量），总量只取物理网卡；
  转发型代理/VPN 客户端（1.3.2 起）从应用榜剔除——它的物理网卡行是全体走代理应用的总和（重复计数），
  应用真实流量在 utun（TUN 模式）或回环（系统代理模式）已各自归属（见决策 16）
- **列表口径开关**：可切成「只统计物理链路」，此时走隧道内的应用会消失（socket 在 utun 上）
- 右键菜单（三段显示开关 / 暂停 / 网络图标形态 / 退出）、面板内设置（三段开关 / 间隔 / 条数 / 口径 / 告警 / 开机启动）
- 故障自愈：看门狗按通道独立重启，连续失败 5 次转错误态；物理通道失效时自动退化为全接口合计
- 退出清理（SIGTERM 信号拦截 + SIGKILL 兜底）、启动时清理孤儿、单实例保护
- **215 项断言**的纯逻辑自检（含 SQLite 读写、告警时序、趋势图光栅化、双通道并行采样、CPU 节拍回绕与内存口径、
  系统统计与排序文案、徽标分段布局/命中/等宽、SIGTERM 真杀进程、进程采样单位换算与聚合、
  分层时间桶（桶对齐 / 同桶累加 / 跨桶独立 / 覆盖写不翻倍 / 补 0 / topApps 聚合排序 / 超期清理）、
  档位元数据与映射）、无界面 `--headless`（超时按实际采样间隔自适应）、离屏面板（含 `--range day|week|month`）/负载/徽标渲染

**未完成**
- 没有按连接/域名下钻，只有进程维度
- CPU / 内存没有历史持久化，只有面板内近 N 秒曲线；退出应用即丢失
- 隧道客户端识别靠进程/应用名匹配（宁漏勿错）；漏识别只是该客户端的转发总和又回到榜上（旧行为），不影响总量
- ~~`docs/` 界面快照仍是 1.3.1 旧 UI~~ → **已解决**（2026-11-30 全量重渲染 + 官网文案同步到 v1.3.3，含「系统/网络」新页面名、归因口径新表述、225 项自检数）
- ~~系统页（ResourcesTab）没有离屏渲染 CLI 入口~~ → **已解决**（新增 `--panel-page system`）

**已知问题（三档）**

| 严重度 | 问题 | 说明 |
|---|---|---|
| 影响体验 | 走代理时应用榜之和可能仍略大于总量 | 1.3.2 起代理客户端的转发总和行已从榜上剔除，应用流量在 utun（TUN 模式）或回环（系统代理模式）各自归属；但回环上的本机 IPC（XPC、本地服务）也计入应用口径，且加密开销（TCP 头等）只出现在总量侧，各行相加仍不严格等于总量。**总量本身准确**（取自物理网卡） |
| 边缘 | 只跑 IPv6 的隧道识别不到 | 隧道判据是 utun 上有 IPv4；此时只是不显示 VPN 标记，总量依然准确 |
| 边缘 | 改采样间隔仍有 250 ms 的空白 | 重建 nettop 必然丢一小段；期间曲线会出现一个缺口，属预期 |
| 边缘 | 面板打开时状态项有系统高亮底 | 这是 NSPopover 锚定绘制的高亮层：`button.highlight(false)`、`isBordered = false`、多次延迟清除**都无效**（实测被系统重绘覆盖）。彻底去掉要换成自绘 NSPanel，代价是材质、圆角、点外部关闭全部自己实现。当前选择保留 |
| 影响体验 | 开机自动启动在项目目录下会失败 | `SMAppService.mainApp.register()` 要求 app 位于可注册位置；注册失败会静默回滚开关，需拖进「应用程序」再用 |
| 影响体验 | 列表只显示有流量的应用 | 0 B/s 的进程被过滤（实测 32 个进程里 16 个是 0），想看完整进程表需要别的手段 |
| 边缘 | 偶发首次打开面板为空 | 冷启动第 1 个样本只是基线，速率全为 0 会被过滤掉；1 秒后自动恢复 |
| 边缘 | 系统守护进程显示齿轮图标 | `/usr/libexec/*` 没有 app bundle，无法取真实图标 |
| 边缘 | 只统计 TCP/UDP | ICMP、部分 RAW socket 不计入，与「活动监视器」的数字不完全一致 |
| 边缘 | 内存利用率与活动监视器可能差 1–3 个百分点 | 应用内存按 internal − purgeable 估算，Apple 未公开精确权重；判断是否吃紧应同时看压缩内存与 swap |
| 边缘 | CPU / 内存项首秒显示 `—` | 第一次采样只建立节拍基线，一个采样间隔后才出现百分比 |
| 边缘 | 程序列表的 CPU 是「单核百分比」 | 与活动监视器一致：跑满 8 核显示 800%。所以「顶部系统占用 40%」与「榜首程序 90%」并不矛盾（10 核机器上 90% ≈ 9% 的系统占用）。悬停标题有说明 |
| 边缘 | 程序内存之和会超过物理内存 | 每个进程的 `phys_footprint` 都计入共享页（活动监视器同样如此），榜首几项相加可超过总内存。百分比按物理内存单算，不做归一 |
| 边缘 | 进程列表最多 120 行 | 取「CPU 前 60 ∪ 内存前 60」，其余归入不可见；面板内滚动查看。这不是采样缺失，只是刻意限制 UI 规模 |
| 边缘 | 系统功能页显示不了温度/风扇转速 | AppleSMC 的键在无特权进程下全部返回 `0x84`「不可读」（详见决策 12）；该格不放拿不到的数值（现为磁盘占用与速率），宁缺毋假 |
| 边缘 | 「面板主题」切到浅色/深色只影响弹出面板 | 菜单栏徽标的深浅由菜单栏本身决定（系统属性），App 强制不了；机制是在面板宿主视图上设 `NSAppearance`（Theme 的语义色是 NSColor 动态色，SwiftUI colorScheme 环境会一起跟随） |
| 边缘 | 1.3.0 刚装上时日/周/月曲线几乎是平线 | 分层时间桶从装上那一刻才开始积累（旧的按天表已退役、不迁移），前几个小时曲线只有零星几根柱，用满一天后成型。这不是故障 |
| 边缘 | 合成点击打不进面板内的 SwiftUI 按钮 | 外部自动化（CGEventPost / AX 命中测试）都路由不到 NSPopover 内容窗口，真机交互验证只能靠人点。芯片与选项栏是同一套 Button 机制，1.2.1 已真机验证过日/周/月切换 |
| 边缘 | 面板开着时点菜单栏一律收起、不换页 | 刻意为之：重放的幽灵点击坐标不可信，按段换页可能「想关却换页」。换页走面板顶部选项栏（详见决策 13） |
| 影响体验 | **菜单栏仍然接近满员** | 1.2.0 收紧后整块 129 pt（按钮含系统留白 145 pt；1.1.6 为 141 pt），本机状态栏可用区 790 pt 已被 13 个其它项占满，余量约 32 pt。**1.3.2 起有被挤自救**：每 2s 轮询 occlusion 状态，整块被系统静默藏起（`screenX=0 screenY=-11`，不报错不恢复）时先收窄成只画网络图标的迷你徽标（约 15 pt），仍不行则销毁重建状态项逼系统重新排布（最多 2 次）；空间恢复 10s 后自动试回全尺寸。`--dump-menu` 打印徽标几何（`NETSCOPE_DUMP_LOOP=1` 每 2s 一行 ×8 观察时序） |

## 6. 外部依赖与凭据

- **第三方库：无**。只用系统框架：AppKit / SwiftUI / ServiceManagement / Combine /
  UserNotifications / Darwin(libproc) / **libsqlite3**（系统自带，实测 3.54.0，链接参数 `-lsqlite3`）。
- **外部进程**：`/usr/bin/nettop`（macOS 自带，Apple 未公开其 CSV 输出格式，属事实标准）。
- **凭据：不适用**。本应用不联网、不需要任何账号或密钥。
- 许可：本项目仅本机自用，未选择开源许可；若将来开源需先确认 `nettop` 输出格式的稳定性声明。

## 7. 数据与配置在哪

- 偏好：`~/Library/Preferences/com.zdx8.netscope.plist`
  键：`showRateInMenuBar`、`showMenuBarSparkline`、`sampleInterval`(1–5)、`maxVisibleRows`(3–15)、
  `physicalOnlyList`、`alertsEnabled`、`alertThresholdMBps`、`launchAtLogin`。
- **历史数据库**：`~/Library/Application Support/NetScope/traffic.db`（含 `-wal` / `-shm`）。
  单表 `daily_app_traffic(day, app_key, app_name, bytes_in, bytes_out, updated_at)`，
  主键 `(day, app_key)`，保留 120 天。
- 重置偏好（保留历史）：

  ```bash
  defaults delete com.zdx8.netscope
  pkill -x NetScope && open dist/NetScope.app
  ```

- 清空历史（**先退出应用**，否则 WAL 会把它写回去）：

  ```bash
  pkill -x NetScope
  rm -rf ~/Library/Application\ Support/NetScope
  ```

- 查库确认：

  ```bash
  sqlite3 ~/Library/Application\ Support/NetScope/traffic.db \
    "SELECT day, app_name, bytes_in, bytes_out FROM daily_app_traffic ORDER BY bytes_in DESC LIMIT 5;"
  ```

- 运行期除此之外不写任何文件（只有 `--render-panel` 才写你指定的 png）。

## 8. 维护手册

| 现象 | 排查步骤 | 日志位置 |
|---|---|---|
| 菜单栏看不到图标 | 菜单栏项太多会被系统挤出屏幕：先退出几个占位应用；再确认进程在跑 `pgrep -x NetScope` | 无 |
| 面板一直「正在采集…」 | `pgrep -f 'nettop -P -x'` 看子进程在不在；不在说明 spawn 失败，重启应用 | 无 |
| 面板显示「无法读取网络计数」 | 连续 5 次采样失败后的状态；点面板里的「重试」 | 无 |
| 流量数字全为 0 | 确认不是被暂停（标题右侧会写"已暂停"）；确认有真实外网流量（loopback 被排除） | 无 |
| 退出后 nettop 仍在跑 | 说明是被 SIGKILL 杀的（无法清理）。重启一次应用即可自动清扫 | 无 |
| 数字比实际偏大 | 大概率在走 VPN，见第 5 节 | 无 |

诊断用（沙箱里 `top`/`ps` 不可用时）：

```bash
swiftc -O -o /tmp/cpumeter Scripts/cpumeter.swift
/tmp/cpumeter $(pgrep -x NetScope) 10     # 输出 CPU% 与物理内存
```

## 9. 复现与验证清单

每条都给预期输出，照此可确认「在我手里是好的」。

```bash
cd "~/AiWork/SoftwareDevelopment/NetScope"

# 1) 逻辑自检：214 项断言全过
bash Scripts/selfcheck/run.sh
# 预期末行：全部通过：214 项断言
# 含「忙等 0.25 秒自身占用应接近 100%」——专门守 rusage 的 mach 节拍换算
# 其中包含隧道/客户端识别的合成数据用例（不依赖真实隧道是否有流量）

# 2) 真实二进制采样：退出码 0，且样本数 >= 3、进程数 > 0
BIN=dist/NetScope.app/Contents/MacOS/NetScope
"$BIN" --headless | tail -8
# 预期含：样本数 : 8 / 进程数 : 20~45 / CPU 占用 : 0~100% / 内存占用 : xx%  xx GB / 17.2 GB
#         进程负载 : 60~90 个应用（Top: xxx 30~100%） / 结果 : 通过
# 开着 TUN 型 VPN 时，列表里能看到 VPN 客户端本身（它不再被剔除）

# 3) 前提校验：物理接口必须是全接口的子集
bash Scripts/traffic-probe.sh 8
# 预期末行：✓ 物理接口是全接口的子集
# 「虚拟接口部分」为 0 表示当前没有隧道/虚拟机流量，属于正常；> 0 就是被物理口径排除掉的那部分

# 3) 两个页面离屏渲染（浅色+深色，固定 360×560）
"$BIN" --headless --demo --render-panel /tmp/check.png --render-load /tmp/load.png \
  --render-panel /tmp/settings.png --panel-mode settings
# 预期：check-light/dark.png（720×1040，系统功能页）、load-cpu-*/load-memory-*（清理释放页）、
#       settings-light/dark.png；最后一行是整行，不能出现半截文字
# 系统功能页额外核对：三格统计严格等宽、明细行数值右对齐、无曲线卡、列表约 7 行

# 3b) 菜单栏徽标（2× 位图合成）
"$BIN" --headless --demo --render-badges /tmp/badges.png
# 预期：badges-light/dark.png（322×52），打印「徽标宽度 : 129pt / 3 段」

# 3c) 徽标与三段的实际坐标（判断「看不见」是没画还是没地方）
"$BIN" --dump-menu
# menu: image=129x22 screenX=... w=145 ...
#   cpu/memory/network 各一行，三段的 x 递增且互不重叠
# isVisible=true / windowVisible=true / occluded=false 说明系统认为它可见；
# 此时若截图里仍看不到，多半是整块被挤到刘海下（与相邻项坐标重叠）

# 4) 启动 + 菜单栏项存在
open dist/NetScope.app && sleep 4
pgrep -x NetScope                 # 预期一个 pid
pgrep -f 'nettop -P -x'           # 预期一个 pid（子进程）
# 截图核对：screencapture -x -R"1000,0,800,40" /tmp/mb.png（本机状态栏可用区从 x≈1010 起）

# 5) 历史持久化：跑完 headless 后库里有数据（1.3.0 起为分层时间桶）
sqlite3 ~/Library/Application\ Support/NetScope/traffic.db \
  "SELECT granularity, count(*), sum(bytes_in+bytes_out) FROM traffic_samples GROUP BY granularity;"
# 预期：granularity 0/1/2 三行（5 分钟 / 30 分钟 / 2 小时层），行数 >= 1，字节数 > 0
# （旧 daily_app_traffic 表 1.3.0 起停写，不再查询）

# 6) 资源占用（10 秒平均）
swiftc -O -o /tmp/cpumeter Scripts/cpumeter.swift
/tmp/cpumeter $(pgrep -x NetScope) 10
# 实测：CPU 0.06% / 内存 34.8 MB；nettop 子进程 CPU 0.10% / 6.5 MB

# 6b) CPU / 内存读数对照（受控负载，真机数值基准；2026-11-19 新增）
bash Scripts/loadcheck/run.sh
# 预期：13 项断言全部通过（约 20 秒）。原理：自造已知负载验证探针——
#   内存逐字段对照 vm_stat（wired/compressor 偏差 < 2%）、
#   500 MB 分配子进程 footprint ≈ 500 MB、忙等 2 s 累计 ≈ 2×10⁹ ns（timebase）、
#   单核满载 ≈ 100%、4 个纯用户态满载 → 系统 busy +40 个百分点左右。
# 注意：机器被实际使用时基线漂移大（25–53%），判定以用户态增量为主；
# 结束后自动 SIGKILL 全部子进程，无残留。

# 7) 优雅退出不残留子进程
kill -TERM $(pgrep -x NetScope); sleep 2
pgrep -f 'nettop -P -x'           # 预期无输出

# 8) 孤儿清理（模拟异常退出）
open dist/NetScope.app; sleep 4
kill -9 $(pgrep -x NetScope); sleep 1.5
pgrep -f 'nettop -P -x'           # 预期仍有 1 个（孤儿）
open dist/NetScope.app; sleep 4
pgrep -f 'nettop -P -x'           # 预期只剩 1 个（旧孤儿已被清理）

# 9) 与网卡实际字节交叉校验（量级应一致，允许 20% 差异）
netstat -ib -I en0 | awk 'NR==2{print $7}'   # 读两次，与面板"本次累计"对比
```

## 10. 下一步建议

1. **CPU / 内存历史持久化**：复用 `HistoryStore` 的按天聚合，加一张系统负载表（分钟级均值），
   出 7 天 CPU / 内存曲线。注意 1.2.0 已移除历史展示 UI，做这块要先决定挂在哪一页。
2. **程序列表的筛选**：排序已有「按 CPU / 按内存」两档（面板内 chip 切换），
   可加「只看应用（隐藏守护进程）」开关。
3. **按域名下钻**：`nettop` 不加 `-P` 时能拿到每条连接，配合反查可做「哪个域名在吃流量」。
   数据量会大一个量级，需要节流。
4. **负载告警**：CPU 或内存连续 N 秒超过阈值时发通知；需要新的冷却与阈值设置，
   不能直接复用「流量告警」的 MB/s 口径。
5. **菜单栏宽度自适应**：整块已收紧到 129 pt；
   若空间更紧张，可做降级（隐藏标签只留数值 → 只留网络段），需要探测菜单栏剩余宽度，方案未验证。

## 11. 变更历史

| 日期 | 版本 | 改了什么 |
|---|---|---|
| 2026-10-25 | 1.0.0 | 首版。确认 pty 方案可行，完成采样/差分/聚合/界面/打包全链路；59 项自检通过 |
| 2026-10-25 | 1.0.0+ | 修两处实测缺陷：FlClash 因聚合键来源不一致被拆成两行；nettop 在 pty 下忽略 SIGTERM 导致退出后残留子进程（补 SIGKILL 兜底 + 启动清理孤儿） |
| 2026-10-25 | 1.0.1 | 双通道采样：`.external` 出应用列表、`.physical` 出总量，修掉 VPN / 虚拟接口（Lima、Docker）导致的重复计数；隧道判据为 utun 上有 IPv4 |
| 2026-10-25 | 1.0.2 | 按用户要求调整口径：**总量仍取物理网卡，但不再剔除 VPN 类应用**——它们在物理链路上的字节是真实流量，照常显示并加盾牌标注。移除「已排除加密开销」提示，自检 86 → 78 项 |
| 2026-10-25 | 1.1.2 | 发布：建仓 `zdx8/NetScope-macOS`、官网 Pages（`docs/` 单页）、Release v1.1.2 附 DMG |
| 2026-10-25 | 1.1.2 | 菜单栏默认形态改为**网络图标 + 双行数值**（上行在上、下行在下），趋势图降为右键可选。整块画成一张 template image：菜单栏按钮默认单行排版，塞两行文本会被压扁；文字区固定最小宽度 27pt，避免速率跳变时右侧图标左右抖动。移除 `showRateInMenuBar` 设置项 |
| 2026-10-25 | 1.1.1 | **修闪退**：点「刷新间隔」时在 segmented picker 的 action 里同步重启两条 nettop 通道（各 kill + usleep 80ms），主线程被卡在控件的事件帧里；改为延迟 250ms 再重启，并把重启挪出 UI 事件窗口。同时修掉「改间隔后 nettop 仍用旧 `-s`」的真 bug（`restart()` 没把新间隔传下去）。新增未捕获异常日志 `~/Library/Logs/NetScope-crash.log` |
| 2026-10-25 | 1.1.0 | 四项功能：**历史持久化**（SQLite 按天聚合，30 秒落盘节流，今日/7 天/Top 应用视图）、**菜单栏趋势图**（40 点下行曲线，template image）、**流量告警**（连续 3 次超阈值 + 10 分钟冷却）、**列表口径开关**（只统计物理链路）。自检 78 → 104 项 |
| 2026-11-09 | 1.1.2 | 菜单栏双行数值顺序对调：**下行在上、上行在下**（用户反馈，下行流量是主要关注对象，应放第一行）。改动仅 `MenuBarBadge.image` 的两行 y 坐标，几何推导：中线 y=11，下行矩形 y∈[11.5,21]（AppKit 非翻转坐标上半部），上行 y∈[2,11.5]。未发新 Release |
| 2026-11-09 | 1.1.2 | **可读性重做**（用户反馈「界面看不太清」）：`Theme` 全面动态色化——浅色模式取深值、深色模式取亮值；上行琥珀 #F1921A→#B25A00、下行蓝 #2D80F1→#0A63E6、新增 textSecondary(#57575C)/textTertiary(#8A8A90) 替代 `.secondary`/`.tertiary` 的文字位；0 值速率去掉透明度叠加；上行字号 10→10.5 加 medium；图表标签 9→9.5pt 升为次级灰。实测像素对比度（白底，笔画核心）：琥珀 3.40→**4.82**:1（+42%）、蓝 4.53→**5.32**:1（+17%），均达 WCAG AA（≥4.5:1）。`docs/` 官网截图未更新（待用户确认效果后同步） |
| 2026-11-09 | 1.1.2 | 面板速率总览左右对调（用户要求）：**左上行、右下行**。改动仅 `PanelView.summary` 交换两个 `rateBlock` 调用 |
| 2026-11-09 | 1.1.2 | 列表行内顺序对调（用户反馈「反了」）：**上行速率（橙）在上排、下行速率（蓝）在下排**，与总览的「先上行后下行」阅读顺序统一。改动仅 `AppRowView.body` 交换两处速率 Text 及字号层级（上排 11pt / 下排 10.5pt 保持） |
| 2026-11-09 | 1.1.2 | 菜单栏 badge **改回「上行在上、下行在下」**（用户确认）：至此全局三个位置统一「先上行后下行」——菜单栏上行在上、总览左上行右下行、列表行上橙下蓝。今日五项 UI 改动的最终态 |
| 2026-11-17 | 1.1.4 | **CPU / 内存监控**（用户需求）：新增 `SystemLoadProbe`（Mach `host_statistics`，32 位节拍回绕差分）、`SystemLoadMonitor`（随采样间隔定时、暂停同步停）、`SystemLoadSection`（双 0–100% 迷你曲线 + 50% 参考线）。菜单栏新增第三形态「负载」（`CPU 23%` / `MEM 66%`，三态 Picker 替代原趋势图复选框，旧布尔值自动迁移）。自检 104 → **127** 项。未提交、未发布 |
| 2026-11-09 | 1.1.3 | **脱敏 + 发布**：①全仓扫描个人信息——HANDOVER 含 3 处本机绝对路径（用户名）与 1 处 Tailscale 内网 IP，均已脱敏（路径泛化为 `~/`、IP 隐去）；git 历史中的同类信息因需 rewrite 强推暂保留，风险低（CGNAT 私有段 + 仅用户名）。②`--demo` 补注入合成历史数据 + `demoLoaded` 标志防止 `refreshHistory` 用真实库覆盖——官网截图不再含真实使用记录。③`--render-panel` 新增 `--panel-mode history\|settings`，官网 6 张截图全部改为离屏渲染生成。④版本 1.1.3、DMG 重打包、Release 发布 |
| 2026-11-18 | 1.1.5 | **菜单栏三项**（用户需求）：CPU、内存、网络各占一个 `NSStatusItem`，点哪项弹哪项详情。新增 `LoadDetailView`（大数值 + 用户/系统/空闲拆解 + 带 100%/50%/0 标尺的 0–100% 曲线 + 均值峰值 + 分项）+ 独立 `LoadChart`（自 `SystemLoadSection` 抽出，迷你块与详情面板共用）；`SystemLoadProbe` 新增 `cpuBreakdown`（nice 计入用户态）；`PercentFormat` 统一百分比文本。`MenuBarStyle` → `NetworkBarStyle`（速率/趋势，`.load` 迁移为「网络=速率 + CPU/内存项可见」），新增三项独立显示开关。徽标文字区固定 32 pt 保证数值跳变不抖。**按需创建 statusItem**（隐藏项仍占布局，实测会把可见项一起挤走）。自检 127 → **149** 项。发现并记录：本机菜单栏可用区 790 pt 已被占满，三项同时开时系统只显示得下一项（见已知问题）。未提交、未发布 |
| 2026-11-18 | 1.1.6 | **合并菜单栏 + 进程级采样 + Astryx 界面**：三项合并成单项三段（141 pt，决策 10 的「放不下就合并」被触发）；新增 `ProcessLoadProbe`（`proc_pid_rusage` 累计时间差分，**mach 节拍须 × numer/denom，直接除 1e9 会小 41 倍**——自检用忙等 0.25s 端到端守住）、`SystemLoadMonitor`、`ProcessListSection`（应用级聚合、单核口径、`phys_footprint` 内存）；界面全量按 meta/astryx `neutral` 令牌重做（`Theme`/`Ax`/`AxCard`/`AxSegmented`/`AxGhostButtonStyle`）。自检 149 → **173** 项。未提交、未发布 |
| 2026-11-19 | 1.2.0 | **三面板合一为两页 + 命中修复**（用户需求）：①「点 CPU 弹内存」根因是状态项 action 会被重放且重放坐标错乱——改为按下当刻记录 `NSEvent.mouseLocation` 并用徽标矩形校验，不在徽标内的点击整个作废（决策 13）；②三详情合并为「清理释放 / 系统功能」两页，`AxTabBar` 选项栏切换，`PanelRouter` 管页与排序；③CPU/内存合并页双卡 + 双曲线同刻度 + 排序 chip + 悬停「关闭」直接结束应用；④系统区块（磁盘/散热/开机时长）替代拿不到的温度/风扇（AppleSMC 无特权全键 `0x84`）；⑤一次点击双派发防抖 + `.transient` 收起时序修复（再点徽标=收起）。自检 173 → **194** 项 |
| 2026-11-19 | 1.2.0+ | **排版与紧凑**（用户反馈）：①系统区块三格统计改按 `(内宽−分隔线)/3` 严格等宽（`maxWidth:.infinity` 的「理想宽+剩余均分」规则会让「1 天 9 小时」撑歪列），明细行改左标签右数值；②网络曲线卡整体移除（决策 12），「实时/历史」切换与 `HistorySection` 删除，引擎采集保留，列表高度自适应；③菜单栏徽标收紧 141 → **129 pt**（内边距/分隔带/图标/字号各压 1–2pt）。仍未提交、未发布 |
| 2026-11-19 | 1.2.1 | **历史流量柱状图（短命版本，当轮被 1.3.0 替换）**：日/周/月按天柱状图（14/8/6 桶），面板加高 520 → 560、清理释放页程序列表 5 → 6 行（174 → 209pt）。真机验证了「芯片点击切换档位」通路。用户随后把需求升级为按时间均值的速率曲线，此版本的柱状图被 1.3.0 的流量统计取代，但面板高度与列表行数沿用 |
| 2026-11-19 | 1.3.1 | **系统区块定稿 + 面板主题**（用户三轮反馈）：①系统区块改为**指标卡样式**（对齐清理释放页 CPU/内存卡）：左「磁盘占用」琥珀图标 + 24pt 占用率 + 可用/总量明细（可用空间并入此列），右「本机速率」蓝色图标 + 上行在上/下行在下（各带语义色箭头），散热/开机时长撤下（SystemStats 仍采样，恢复展示直接接回）；②设置页新增「外观」卡：主题三档（跟随系统/浅色/深色），机制是在面板宿主视图上设 `NSAppearance`（Theme 语义色为 NSColor 动态色，SwiftUI colorScheme 随 effectiveAppearance 联动），菜单栏徽标不强制；③新增 `Scripts/loadcheck/`（CPU/内存读数受控负载对照：13 项断言全过，内存逐字段对 vm_stat、500MB footprint、timebase、单核口径、4 核满载 +40）；④修 ProcessLoadProbe 注释算术错误（44 天 → 实际约 195 年）；⑤HANDOVER 验证清单第 5 条从退役的 daily_app_traffic 改查 traffic_samples；⑥系统卡两列配比定稿：左右不再对半分（内容长短悬殊导致左空右挤），按 42/58 定宽（`diskColumnWidth` 由面板定宽算出），左列定高 77pt + 明细沉底与下行速率同底线，分隔线通高 74pt（定高框内的 Spacer 安全，外层 maxHeight 提议不会导致贪婪扩张）；⑦磁盘占比数值在标签与明细之间**上下居中**（包一层 `maxHeight: .infinity` 弹性框，列定高下只分到剩余空间）；⑧菜单栏徽标 CPU/MEM 两行在段内**居中**（原右对齐让标签歪向一侧；网络段速率保持右对齐——数字变化时右缘稳定）。发布前全量检查：自检 214 项 + loadcheck 13 项全过、脱敏扫描通过（IP 仅 loopback/0.0.0.0/198.18.0.0 基准段、无用户名/密钥/个人邮箱）、新增 MIT LICENSE 与 DMG 使用说明、DMG 改固定命名。已提交、已发布 |
| 2026-11-22 | 1.3.2 | **面板重构 + 流量归因穿透 + 菜单栏自救**（见决策 15/16/17）：①面板拆为「系统 / 网络」两页、设置独立成页；②**归因穿透**：转发型代理（FlClash 等）从应用榜剔除、采集补 `-t loopback`，解决「流量全记在 FlClash 名下」；③菜单栏被挤时自动切迷你徽标并销毁重建状态项；④`topApps` 排序改 `ORDER BY SUM()`（裸列名在 GROUP BY 下取的是组内单行值，导致 8.97GB 排第三）；⑤headless 自检超时改按实际采样间隔动态计算；⑥历史库清理旧口径隧道客户端行（FlClash 104.7GB）。自检 215 项全过。已提交、已发布 |
| 2026-12-07 | 1.4.0 | **物理网卡硬件计数直读 + 代理感知 + 数据链路加固**（用户主导，本会话验证与发布）：①新增 `PhysicalInterfaceProbe`——用 `sysctl(NET_RT_IFLIST2)` 直读 `en*` 的 `if_data64` 64 位计数替代第二个 `nettop` 子进程（省一个常驻进程、无 pty 卡死/僵尸风险、不漏计短命连接与首包、不在 4GB 处回绕）；实测与 `netstat -ibn` 同期读数完全一致（106.2/42.5 KB/s 精确吻合）；②**修正 nettop 接口分类认知**：`external` 不含 `utun*`（macOS 归入 `undefined`），改为 `-t external -t undefined`，TUN 模式下隧道内应用流量这才真正有归属（实测 `-t external` 只有 mDNSResponder 等少数进程，加 `undefined` 才出现 apsd 等应用）；③`InterfaceScope` 新增 `externalWithLoopback`——仅在检测到系统代理（`CFNetworkCopySystemProxySettings`）开启时采集回环，避免直连/TUN 模式把本机 IPC 记成 1:1 对称假流量；④隧道客户端剔除条件放宽为「隧道或系统代理激活」，且「仅物理网卡」模式下不剔除；⑤`HistoryStore` 父桶改 `ParentTarget(粒度, 桶)` 结构——此前 `reaggregate` 的循环变量覆盖参数，导致 30 分钟与 2 小时层写入同一 bucket 值（错位聚合），新代码按粒度分别对齐并加清理 SQL 修旧错位行；实测三层聚合自洽（30min 与 2h 桶总量一致、30min 桶含 6 个 5min 源桶）；⑥历史查询改后台异步（`loadSnapshotAsync`）+ 代次号防竞态（`historyLoadGen`），避免主线程 `queue.sync` 阻塞面板弹出；⑦`TrafficAggregator` 全局速率改按各进程 elapsed 摊平后累加（原按总增量/总间隔，会被消失重现进程拉爆）；⑧`TrafficChannel` 加会话代次拦截旧会话滞留回调；⑨`ProcessDirectory` 修 `pbi_name`/`pbi_comm` 越界重绑定（按各自字节宽取 NUL 终止）；⑩`NettopPTY` 状态加锁、批次带时间戳；⑪设置「开机启动」改异步回滚（修 didSet 二次触发 `@Published` 闪退）；⑫面板加暂停态空视图、历史应用行图标缓存（免每秒主线程查磁盘图标）、曲线时间跨度按实际采样间隔显示；⑬`ByteFormat` 进位不再输出 `1000 KB/s`、`10.0K`；⑭自检 225 → **239** 项（新增物理网卡差分/回退/接口范围参数/速率摊平等断言）。已提交、已发布 |
| 2026-11-30 | 1.3.3 | **全站代码审查后的加固**（用户自行修复为主，本会话复核+补完）：①子进程 `waitpid` 收割（nettop 僵尸不再累积，`kill(pid,0)` 对僵尸返 0 的掩盖问题一并解决）；②`TunnelDetector` 改精确名+bundle id 匹配、加 `dev.warp.` 排除，剔除加 `isTunnelActive` 前置（避免误杀 Warp 终端等真实应用）；③`--demo` 停真实采样通道（防真实流量泄漏进官网截图）；④headless/调试入口不写回用户偏好域（`persistenceEnabled=false`）、历史库用临时路径隔离（不污染用户统计、不与 GUI 双写）；⑤单实例改**文件锁 flock + 同路径校验**（防并发启动竞态与冒名 bundle id 阻断），广播加 token 鉴权与延迟退出；⑥`HistoryStore` 补 `busy_timeout` + 逐步检查 `sqlite3_step` + 失败回滚重排队（此前 `BEGIN` 失败被吞会导致父桶静默清零）；⑦菜单栏自救状态机改「全尺寸连续可见 ≥60s 才清零重建计数」+ 跳过整条菜单栏自动隐藏场景（修满栏机器 12s 周期振荡）；⑧告警仅在真正投递后才写冷却（授权弹窗期间不再吞掉首个告警）、阈值边界改严格大于、暂停时清告警计数；⑨`mach_host_self` 改静态缓存（消除每拍端口权利泄漏）；⑩CSV 解析改行尾反向取字段 + 千分位剥离 + 失败计数（进程名含逗号不再丢整行）；⑪headless 超时按实际间隔自适应；⑫脚本统一 `mktemp -d`（消除 /tmp 符号链接 TOCTOU）；⑬徽标速率进位窗口按最宽串预留、渲染节流 250ms；⑭设置分段控件对候选集外的值显示「当前自定义值」；⑮本会话补完 6 项残留：千分位静默错值、告警阈值边界、暂停告警残留、`stop()` 置 `isPaused` 挡住挂起重启、空库不扫全范围、非 UTF-8 行降级解码。自检 225 项全过 + headless 实测通过。已提交、已发布 |
| 2026-11-19 | 1.3.0 | **流量统计改造**（用户需求「分为实时，日图表（5分钟平均值）周图表（30分钟平均值）月图表（2小时平均值），程序里面也要同步统计显示」）：①持久化从按天表改为**分层时间桶**（决策 14），`daily_app_traffic` 退役不迁移；②`TrafficRange`（实时/日/周/月）进 `Core`，`PanelRouter` 持有当前档位，图表与**应用列表同步换档**（历史档显示区间内每应用累计排行，图标走 `NSWorkspace`）；③曲线卡以 `RateLinesChart` 回归（自动定标 + 峰值标注 + 起止时间轴）；④`--range day\|week\|month` 渲染参数；⑤自检 194 → **214** 项。真机验证实时→日切换（真实数据渲染 + 列表联动）与收起；周/月由离屏渲染覆盖。未提交、未发布 |
| 2026-11-18 | 1.1.6 | **合并菜单栏 + 程序占用 + Astryx UI**（用户需求）：①三个 statusItem 合并为一项，内部按 `CPU ｜ 内存 ｜ 网络` 三段排列、竖线分隔，点击按像素区间命中并锚定 popover（整块 141pt，省 18pt）；②`ProcessLoadProbe`（libproc：`proc_pid_rusage` 累计时间差分 + `phys_footprint`）按应用聚合，CPU/内存详情底部加「程序」列表，按占用排序、固定高度内滚动；③网络面板移除系统负载区块与 `showSystemLoad` 设置；④按 meta/astryx 的 `neutral` 令牌重做配色/字号/4pt 间距/圆角/卡片/chip/按钮，三个面板统一 360×520 固定尺寸。**关键坑**：`ri_user_time` 是 mach 节拍（125/3），按纳秒解读会让进程占用小 41 倍。自检 149 → **173** 项断言。`docs/` 截图与官网文案同步重做。未提交、未发布 |
