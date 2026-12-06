import Combine
import SwiftUI

/// 面板的「当前页」「当前排序」与「流量统计档位」。
///
/// 菜单栏三段现在只对应**两个**详情（系统 / 网络），但点 CPU 段和点内存段
/// 想要的默认排序不同。把这份状态抽出来，控制器只负责改它，
/// 视图跟着切换，省掉「为每个入口各建一套 View」的重复。
@MainActor
final class PanelRouter: ObservableObject {
    enum Tab: Hashable {
        /// 系统页：CPU / 内存 / 磁盘等本机负载（菜单栏 CPU 段、内存段）
        case resources
        /// 网络页：流量统计与应用排行（菜单栏网络段）
        case network
    }

    @Published var tab: Tab = .resources
    @Published var sort: ProcessMetric = .cpu
    @Published var showSettings = false

    /// 流量统计的四档定义在 `Core/TrafficRange.swift`（自检要离线断言它的映射）
    @Published var trafficRange: TrafficRange = .live

    /// 菜单栏槽位 → 该打开哪一页、用哪种排序；同时收起设置页回到监控视图
    func route(to slot: MenuBarSlot) {
        showSettings = false
        switch slot {
        case .cpu:
            tab = .resources
            sort = .cpu
        case .memory:
            tab = .resources
            sort = .memory
        case .network:
            tab = .network
        }
    }
}
