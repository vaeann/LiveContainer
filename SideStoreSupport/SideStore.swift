//
//  SideStore.swift
//  SideStoreSupport
//
//  Created by s s on 2025/7/20.
//

import Foundation
import AppIntents
import UserNotifications

@available(iOS 17.0, *)
func performIntentRefresh(identifier: String, mangledTypeName: String, intentProgress: Progress) async throws {
    intentProgress.totalUnitCount = 100
    if UserDefaults.isSideStore() {
        try await SideStoreIntentCaller.shared.callRefreshIntent(mangledTypeName: mangledTypeName)
    } else {
        RefreshHandler.shared.progress = intentProgress
        try await RefreshHandler.shared.startRefresh(identifier: identifier, mangledName: mangledTypeName)
    }
}

@available(iOS 17.0, *)
public struct RefreshAllAppsWidgetIntent: AppIntent, ProgressReportingIntent
{
    public static var title: LocalizedStringResource { "通过小组件刷新应用" }
    public static var isDiscoverable: Bool { false } // Don't show in Shortcuts or Spotlight.
    
    public init() {}
    
    public func perform() async throws -> some IntentResult
    {
        try await performIntentRefresh(identifier: "RefreshAllAppsWidgetIntent", mangledTypeName: "9SideStore26RefreshAllAppsWidgetIntentV", intentProgress: progress)
        return .result()
    }
}

@available(iOS 17.0, *)
public struct RefreshAllAppsIntent: AppIntent, CustomIntentMigratedAppIntent, PredictableIntent, ProgressReportingIntent, ForegroundContinuableIntent
{
    public static let intentClassName = "RefreshAllIntent"
    
    public static var title: LocalizedStringResource = "刷新所有应用"
    public static var description = IntentDescription("刷新你侧载的应用，防止它们过期。")

    public init() {}

    public static var parameterSummary: some ParameterSummary {
        Summary("刷新所有应用")
    }

    public static var predictionConfiguration: some IntentPredictionConfiguration {
        IntentPrediction {
            DisplayRepresentation(
                title: "刷新所有应用",
                subtitle: ""
            )
        }
    }
    
    public func perform() async throws -> some IntentResult & ProvidesDialog
    {
        try await performIntentRefresh(identifier: "RefreshAllIntent", mangledTypeName: "9SideStore20RefreshAllAppsIntentV", intentProgress: progress)
        return .result(dialog: "所有应用已刷新。")
    }

}

// MARK: - 蜂窝续签工作流代理口
//
// SS 侧四个真口在 SS 仓库实现（CellularRenewalWorkflowIntents.swift），
// 二合一里快捷指令看不见它们，所以 LC 名下摆四个同名代理口转发：
// 入场券（continuation）经 XPC 控制通道带进 guest，结果纸条由 guest
// 侧经共享容器交接后、再经 XPC 回调带回（见 RefreshHandler 的
// runCellularWorkflow 与 SideStoreClient 的 performCellularWorkflowForReal）。
// 显示名、参数名与 SS 侧一字不差，Ann 已搭好的指令换到二合一继续可用。
// 四个代理口与纸条实体的声明在主应用 target 的
// LiveContainer/CellularWorkflowIntents.swift：实体必须由主应用
// 二进制自己声明，主应用的 AppIntents 花名册才登记得到（326 教训，
// 见该文件头）。本文件只留转发入口与 RefreshHandler。

@available(iOS 17.0, *)
public func performCellularWorkflowIntent(identifier: String, mangledTypeName: String, continuation: String) async throws -> CellularWorkflowForwardResult {
    if UserDefaults.isSideStore() {
        return try await SideStoreIntentCaller.shared.callCellularWorkflowIntent(identifier: identifier, mangledTypeName: mangledTypeName, continuation: continuation)
    } else {
        return try await RefreshHandler.shared.runCellularWorkflow(identifier: identifier, mangledName: mangledTypeName, continuation: continuation)
    }
}


class RefreshHandler: NSObject, RefreshServer {
    var c: UnsafeContinuation<(), any Error>? = nil
    var workflowContinuation: UnsafeContinuation<CellularWorkflowForwardResult, any Error>? = nil
    var workflowNonce: String? = nil
    var refreshAllContinuation: UnsafeContinuation<Int, any Error>? = nil
    var refreshAllNonce: String? = nil
    var launchContinuation: UnsafeContinuation<(), any Error>? = nil
    var progress: Progress? = nil
    var listener: NSXPCListener? = nil
    var sideStorePid: Int32 = 0
    var client: RefreshClient? = nil
    var ext: NSExtension? = nil
    
    static var shared = RefreshHandler()
    
    func startRefresh(identifier: String, mangledName: String) async throws {
        if sideStorePid <= 0 || getpgid(sideStorePid) <= 0, let c {
            c.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "内置 SideStore 意外退出。"]))
            self.c = nil
        }
        
        // 与 runRefreshAll 互斥：两条路共用同一个 guest 和同一个
        // RefreshClient 调用，完成回调没法区分是谁在等，任一时刻
        // 只许一条在飞。
        if c != nil || refreshAllContinuation != nil {
            throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "另一个刷新任务正在进行中。"])
        }
        
        if listener == nil {
            guard let listener = startAnonymousListener(self) else {
                return
            }
            self.listener = listener
        }
        guard let listener = self.listener else {
            return
        }

        // launch SideStore if it's not running
        if (sideStorePid <= 0 || getpgid(sideStorePid) <= 0) && launchContinuation == nil {
            let lcHome = String(cString:getenv("LC_HOME_PATH"))
            let sideStoreHomeURL = URL(fileURLWithPath: lcHome).appendingPathComponent("Documents/SideStore")
            // 书签拿不到绝不能强制解包崩溃（原写法在 330 真机上让
            // Refresh All 冷跑直接崩掉宿主进程）：走现成的 throws
            // 通道把错误交回快捷指令，底层原因 bookmarkForURL 已记日志。
            guard let bookmarkData = bookmarkForURL(sideStoreHomeURL) else {
                throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法为内置 SideStore 创建数据目录书签，快捷指令无法继续。请先在 LiveContainer 里打开一次内置 SideStore 后再重试；若仍失败，请重新安装 LiveContainer+SideStore。"])
            }

            // start LiveProcess
            let extensionItem = NSExtensionItem()
            extensionItem.userInfo = [
                "selected": "builtinSideStore",
                "bookmarks": [bookmarkData],
                "endpoint": listener.endpoint
            ]

            guard let liveProcessURL = UserDefaults.lcMainBundle().builtInPlugInsURL?.appendingPathComponent("LiveProcess.appex"),
                  let liveProcessBundle = Bundle(url: liveProcessURL)
            else {
                NSLog("Unable to locate LiveProcess bundle")
                throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "找不到 LiveProcess 组件。要使用「刷新所有应用」快捷指令，请重新安装 LiveContainer+SideStore，并确保装有 LiveProcess。如果使用 SideStore 安装，请选择 \"保留应用扩展（使用主描述文件）\"。如果使用 PlumeImpactor，请选择 \"仅注册主应用包\"。如果使用其他侧载工具，请选择保留全部扩展，即不要移除任何扩展。"])
            }
            
            var ext : NSExtension?
            do {
                ext = try NSExtension(identifier: liveProcessBundle.bundleIdentifier)
            } catch {
                NSLog("Failed to start extension \(error)")
                throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "启动扩展失败 \(error)。要使用「刷新所有应用」快捷指令，请重新安装 LiveContainer+SideStore，并确保装有 LiveProcess。如果使用 SideStore 安装，请选择 \"保留应用扩展（使用主描述文件）\"。如果使用 Impactor，请选择 \"仅注册主应用包\"。如果使用其他侧载工具，请选择保留全部扩展，即不要移除任何扩展。"])
            }
            guard let ext else {
                return
            }
            self.ext = ext
            
            ext.setRequestInterruptionBlock { uuid in
                self.c?.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "内置 SideStore 意外退出。"]))
                self.c = nil
                self.sideStorePid = 0
                self.launchContinuation = nil
            }
            
            let uuid = await ext.beginRequest(withInputItems: [extensionItem])
            sideStorePid = ext.pid(forRequestIdentifier: uuid)
            
            try await withUnsafeThrowingContinuation { c in
                self.launchContinuation = c
                DispatchQueue.main.asyncAfter(deadline: .now() + 300) {
                    if let c = self.launchContinuation {
                        c.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "内置 SideStore 未能在合理时间内启动。"]))
                        self.launchContinuation = nil
                        ext._kill(9)
                    }
                }
            }
        }
        self.client?.refreshAllApps(withIdentifier: identifier, mangledTypeName: mangledName)
        
        try await withUnsafeThrowingContinuation { c in
            self.c = c
        }
        
    }

    // MARK: 刷新所有应用转发（甲-2 护栏的返回值通道）
    //
    // 与 startRefresh 平行的一条路，差别只在回程要带回真口的返回值
    // （成功刷新的应用数）：SS 真口在宿主语境下经转发桥
    // （CellularWorkflowHostForwarder）调到这里，guest 跑完后经
    // finishRefreshAll 回调把数带回。startRefresh 的老路（代理口）
    // 不关心这个数、只等成败，两条路并存；但底层是同一个 guest、
    // 同一个 RefreshClient 调用，完成回调没法区分等待方，所以两条
    // 路互斥把守（各自的忙碌检查都看对方的等待槽）。
    // 等待不设总时限，与 startRefresh 同口径（整批刷新可以跑几
    // 分钟）；只留 1500 秒看门狗兜底防挂死，guest 死亡由拉起段的
    // 中断回调与下次调用时的陈旧检查兜底。
    func runRefreshAll(identifier: String, mangledName: String) async throws -> Int {
        if sideStorePid <= 0 || getpgid(sideStorePid) <= 0, let c = refreshAllContinuation {
            c.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "内置 SideStore 意外退出。"]))
            self.refreshAllContinuation = nil
            self.refreshAllNonce = nil
        }

        if c != nil || refreshAllContinuation != nil {
            throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "另一个刷新任务正在进行中。"])
        }

        if listener == nil {
            guard let listener = startAnonymousListener(self) else {
                throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "启动 XPC 监听失败。"])
            }
            self.listener = listener
        }
        guard let listener = self.listener else {
            throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "启动 XPC 监听失败。"])
        }

        // launch SideStore if it's not running (same shape as startRefresh)
        if (sideStorePid <= 0 || getpgid(sideStorePid) <= 0) && launchContinuation == nil {
            let lcHome = String(cString:getenv("LC_HOME_PATH"))
            let sideStoreHomeURL = URL(fileURLWithPath: lcHome).appendingPathComponent("Documents/SideStore")
            // 同 startRefresh：书签拿不到走 throws 通道报错，绝不强制
            // 解包崩溃。
            guard let bookmarkData = bookmarkForURL(sideStoreHomeURL) else {
                throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法为内置 SideStore 创建数据目录书签，快捷指令无法继续。请先在 LiveContainer 里打开一次内置 SideStore 后再重试；若仍失败，请重新安装 LiveContainer+SideStore。"])
            }

            // start LiveProcess
            let extensionItem = NSExtensionItem()
            extensionItem.userInfo = [
                "selected": "builtinSideStore",
                "bookmarks": [bookmarkData],
                "endpoint": listener.endpoint
            ]

            guard let liveProcessURL = UserDefaults.lcMainBundle().builtInPlugInsURL?.appendingPathComponent("LiveProcess.appex"),
                  let liveProcessBundle = Bundle(url: liveProcessURL)
            else {
                NSLog("Unable to locate LiveProcess bundle")
                throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "找不到 LiveProcess 组件。要使用「刷新所有应用」快捷指令，请重新安装 LiveContainer+SideStore，并确保装有 LiveProcess。如果使用 SideStore 安装，请选择 \"保留应用扩展（使用主描述文件）\"。如果使用 PlumeImpactor，请选择 \"仅注册主应用包\"。如果使用其他侧载工具，请选择保留全部扩展，即不要移除任何扩展。"])
            }

            var ext : NSExtension?
            do {
                ext = try NSExtension(identifier: liveProcessBundle.bundleIdentifier)
            } catch {
                NSLog("Failed to start extension \(error)")
                throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "启动扩展失败 \(error)。要使用「刷新所有应用」快捷指令，请重新安装 LiveContainer+SideStore，并确保装有 LiveProcess。如果使用 SideStore 安装，请选择 \"保留应用扩展（使用主描述文件）\"。如果使用 Impactor，请选择 \"仅注册主应用包\"。如果使用其他侧载工具，请选择保留全部扩展，即不要移除任何扩展。"])
            }
            guard let ext else {
                throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "启动扩展失败。"])
            }
            self.ext = ext

            ext.setRequestInterruptionBlock { uuid in
                self.c?.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "内置 SideStore 意外退出。"]))
                self.c = nil
                self.refreshAllContinuation?.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "内置 SideStore 意外退出。"]))
                self.refreshAllContinuation = nil
                self.refreshAllNonce = nil
                self.sideStorePid = 0
                self.launchContinuation = nil
            }

            let uuid = await ext.beginRequest(withInputItems: [extensionItem])
            sideStorePid = ext.pid(forRequestIdentifier: uuid)

            try await withUnsafeThrowingContinuation { c in
                self.launchContinuation = c
                DispatchQueue.main.asyncAfter(deadline: .now() + 300) {
                    if let c = self.launchContinuation {
                        c.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "内置 SideStore 未能在合理时间内启动。"]))
                        self.launchContinuation = nil
                        ext._kill(9)
                    }
                }
            }
        }

        let nonce = UUID().uuidString
        return try await withUnsafeThrowingContinuation { c in
            self.refreshAllContinuation = c
            self.refreshAllNonce = nonce
            DispatchQueue.main.asyncAfter(deadline: .now() + 1500) {
                if self.refreshAllNonce == nonce, let c = self.refreshAllContinuation {
                    c.resume(throwing: NSError(domain: "SideStore", code: 2, userInfo: [NSLocalizedDescriptionKey: "刷新所有应用转发超时。"]))
                    self.refreshAllContinuation = nil
                    self.refreshAllNonce = nil
                }
            }
            self.client?.refreshAllApps(withIdentifier: identifier, mangledTypeName: mangledName)
        }
    }

    func finishRefreshAll(withRefreshedCount refreshedCount: Int, error: String?) {
        if let c = refreshAllContinuation {
            refreshAllContinuation = nil
            refreshAllNonce = nil

            if let error {
                c.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: error]))
            } else {
                c.resume(returning: refreshedCount)
            }
            return
        }

        // 没有护栏转发在等：这是代理口老路（startRefresh）的完成
        // 回调，与 finish(_:) 同义——老路不关心成功数，只等成败。
        finish(error)
    }

    // MARK: 蜂窝续签工作流转发
    //
    // 与 startRefresh 平行的一条路：确保 guest 在运行后，经 XPC 把
    // 入场券带给 guest 侧跑对应的真口，等 finishCellularWorkflow 回调
    // 带回纸条字段。单次往返上限 120 秒（SS 侧「下一步」自己的轮询
    // 上限是 25 秒，120 秒留足了 Link 执行与进程调度的余量，又远低于
    // startRefresh 的 300 秒拉起上限）；超时以 code 2 报错，代理口
    // 按各自语义兜底（下一步回旧纸条、结束回 false、检查回 false），
    // 绝不把快捷指令挂死。迟到的回调仍会刷新纸条缓存。
    func runCellularWorkflow(identifier: String, mangledName: String, continuation: String) async throws -> CellularWorkflowForwardResult {
        if sideStorePid <= 0 || getpgid(sideStorePid) <= 0, let c = workflowContinuation {
            c.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "内置 SideStore 意外退出。"]))
            self.workflowContinuation = nil
            self.workflowNonce = nil
        }

        if workflowContinuation != nil {
            throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "另一个蜂窝续签工作流任务正在进行中。"])
        }

        if listener == nil {
            guard let listener = startAnonymousListener(self) else {
                throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "启动 XPC 监听失败。"])
            }
            self.listener = listener
        }
        guard let listener = self.listener else {
            throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "启动 XPC 监听失败。"])
        }

        // launch SideStore if it's not running (same shape as startRefresh)
        if (sideStorePid <= 0 || getpgid(sideStorePid) <= 0) && launchContinuation == nil {
            let lcHome = String(cString:getenv("LC_HOME_PATH"))
            let sideStoreHomeURL = URL(fileURLWithPath: lcHome).appendingPathComponent("Documents/SideStore")
            // 同 startRefresh：书签拿不到走 throws 通道报错，绝不强制
            // 解包崩溃。甲-2 后工作流转发冷跑也走这一处。
            guard let bookmarkData = bookmarkForURL(sideStoreHomeURL) else {
                throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法为内置 SideStore 创建数据目录书签，快捷指令无法继续。请先在 LiveContainer 里打开一次内置 SideStore 后再重试；若仍失败，请重新安装 LiveContainer+SideStore。"])
            }

            // start LiveProcess
            let extensionItem = NSExtensionItem()
            extensionItem.userInfo = [
                "selected": "builtinSideStore",
                "bookmarks": [bookmarkData],
                "endpoint": listener.endpoint
            ]

            guard let liveProcessURL = UserDefaults.lcMainBundle().builtInPlugInsURL?.appendingPathComponent("LiveProcess.appex"),
                  let liveProcessBundle = Bundle(url: liveProcessURL)
            else {
                NSLog("Unable to locate LiveProcess bundle")
                throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "找不到 LiveProcess 组件。要使用「刷新所有应用」快捷指令，请重新安装 LiveContainer+SideStore，并确保装有 LiveProcess。如果使用 SideStore 安装，请选择 \"保留应用扩展（使用主描述文件）\"。如果使用 PlumeImpactor，请选择 \"仅注册主应用包\"。如果使用其他侧载工具，请选择保留全部扩展，即不要移除任何扩展。"])
            }

            var ext : NSExtension?
            do {
                ext = try NSExtension(identifier: liveProcessBundle.bundleIdentifier)
            } catch {
                NSLog("Failed to start extension \(error)")
                throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "启动扩展失败 \(error)。要使用「刷新所有应用」快捷指令，请重新安装 LiveContainer+SideStore，并确保装有 LiveProcess。如果使用 SideStore 安装，请选择 \"保留应用扩展（使用主描述文件）\"。如果使用 Impactor，请选择 \"仅注册主应用包\"。如果使用其他侧载工具，请选择保留全部扩展，即不要移除任何扩展。"])
            }
            guard let ext else {
                throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "启动扩展失败。"])
            }
            self.ext = ext

            ext.setRequestInterruptionBlock { uuid in
                self.c?.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "内置 SideStore 意外退出。"]))
                self.c = nil
                self.workflowContinuation?.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "内置 SideStore 意外退出。"]))
                self.workflowContinuation = nil
                self.workflowNonce = nil
                self.sideStorePid = 0
                self.launchContinuation = nil
            }

            let uuid = await ext.beginRequest(withInputItems: [extensionItem])
            sideStorePid = ext.pid(forRequestIdentifier: uuid)

            try await withUnsafeThrowingContinuation { c in
                self.launchContinuation = c
                DispatchQueue.main.asyncAfter(deadline: .now() + 300) {
                    if let c = self.launchContinuation {
                        c.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "内置 SideStore 未能在合理时间内启动。"]))
                        self.launchContinuation = nil
                        ext._kill(9)
                    }
                }
            }
        }

        let nonce = UUID().uuidString
        return try await withUnsafeThrowingContinuation { c in
            self.workflowContinuation = c
            self.workflowNonce = nonce
            DispatchQueue.main.asyncAfter(deadline: .now() + 120) {
                if self.workflowNonce == nonce, let c = self.workflowContinuation {
                    c.resume(throwing: NSError(domain: "SideStore", code: 2, userInfo: [NSLocalizedDescriptionKey: "蜂窝续签工作流动作超时。"]))
                    self.workflowContinuation = nil
                    self.workflowNonce = nil
                }
            }
            self.client?.runCellularWorkflowIntent(withIdentifier: identifier, mangledTypeName: mangledName, continuation: continuation, nonce: nonce)
        }
    }

    func finishCellularWorkflow(withContinuation continuation: String, cellularEnabled: Bool, finished: Bool, boolValue: Bool, error: String?) {
        // 先更新纸条缓存：就算等待方已经超时离场，迟到的结果也能让
        // 后续的 EntityQuery 与「下一步」超时兜底用上最新状态。
        if #available(iOS 17.0, *), error == nil, !continuation.isEmpty {
            storeCellularWorkflowStep(continuation: continuation, cellularEnabled: cellularEnabled, finished: finished)
        }

        guard let c = workflowContinuation else {
            return
        }
        workflowContinuation = nil
        workflowNonce = nil

        if let error {
            c.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: error]))
        } else {
            c.resume(returning: CellularWorkflowForwardResult(continuation: continuation, cellularEnabled: cellularEnabled, finished: finished, boolValue: boolValue))
        }
    }

    func updateProgress(_ value: Double) {
        progress?.completedUnitCount = Int64(value*100)
    }
    
    func finish(_ error: String?) {
        if let error {
            c?.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: error]))
            c = nil
        } else {
            c?.resume()
            c = nil
        }
    }
    
    func onConnection(_ connection: NSXPCConnection!) {
        connection.remoteObjectInterface = NSXPCInterface(with: RefreshClient.self)
        client = connection.remoteObjectProxy as? RefreshClient
    }
    
    func finishedLaunching() {
        launchContinuation?.resume()
        launchContinuation = nil
    }

    func add(_ request: UNNotificationRequest) {
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                NSLog("Failed to add SideStore notification: \(error)")
            }
        }
    }

    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: identifiers)
    }
    
}

// MARK: - 甲-2 宿主语境转发桥（供 SS 真口护栏动态调用）
//
// 甲-2 起宿主启动时预装 SideStoreApp.framework（LCBootstrap），四个
// 蜂窝工作流真口的类型在宿主进程里也可查，系统可能直接把快捷指令
// 投递到宿主进程里的真口 perform。真口在宿主语境下绝不能本地跑协
// 调器/管线，必须改走与 LC 代理口完全相同的一条路——也就是本文件
// 的 RefreshHandler.runCellularWorkflow（拉起 LiveProcess 里的 SS
// guest、XPC 转发、等回调带回纸条字段）。
//
// SS 的二进制不能在编译期引用本框架（独立版里根本没有它），所以真
// 口侧用 NSClassFromString + performSelector 动态找这个类：启动一次
// 转发拿到 callID，再轮询取结果。消息形状刻意只用 NSString /
// NSDictionary 这类普通对象，不跨二进制传 block 或 Swift 类型。
// 单飞约束由 runCellularWorkflow 自己把守（忙碌时以 code 1 报错，
// 经桥以 error 字段带回，真口侧按各自口径兜底）。
@available(iOS 17.0, *)
@objc(LCCellularWorkflowHostForwarder)
public class CellularWorkflowHostForwarder: NSObject {
    private struct PendingResult {
        var createdAt: Date
        var result: NSDictionary?
    }

    private static var pendingResults: [String: PendingResult] = [:]
    private static let pendingLock = NSLock()

    /// SS 真口标识 → 其类型在 SS 模块里的 mangled 名，与
    /// LiveContainer/CellularWorkflowIntents.swift 里代理口用的同一组。
    private static let mangledNames: [String: String] = [
        "RequiresCellularRenewalWorkflowIntent": "9SideStore37RequiresCellularRenewalWorkflowIntentV",
        "BeginCellularRenewalWorkflowIntent": "9SideStore34BeginCellularRenewalWorkflowIntentV",
        "ContinueCellularRenewalWorkflowIntent": "9SideStore37ContinueCellularRenewalWorkflowIntentV",
        "FinishCellularRenewalWorkflowIntent": "9SideStore35FinishCellularRenewalWorkflowIntentV",
    ]

    @objc(startForwardWithIdentifier:continuation:)
    public static func startForward(identifier: String, continuation: String) -> String {
        let callID = UUID().uuidString

        pendingLock.lock()
        // 顺手清掉无人认领的旧结果（调用方超时离场时留下），防无限积压。
        let cutoff = Date().addingTimeInterval(-600)
        pendingResults = pendingResults.filter { $0.value.createdAt > cutoff }
        pendingResults[callID] = PendingResult(createdAt: Date(), result: nil)
        pendingLock.unlock()

        Task {
            let outcome: NSDictionary
            if let mangledName = CellularWorkflowHostForwarder.mangledNames[identifier] {
                do {
                    let result = try await RefreshHandler.shared.runCellularWorkflow(identifier: identifier, mangledName: mangledName, continuation: continuation)
                    outcome = [
                        "continuation": result.continuation,
                        "cellularEnabled": NSNumber(value: result.cellularEnabled),
                        "finished": NSNumber(value: result.finished),
                        "boolValue": NSNumber(value: result.boolValue),
                    ]
                } catch {
                    outcome = ["error": error.localizedDescription]
                }
            } else {
                outcome = ["error": "未知的蜂窝续签工作流动作：\(identifier)"]
            }

            CellularWorkflowHostForwarder.pendingLock.lock()
            CellularWorkflowHostForwarder.pendingResults[callID] = PendingResult(createdAt: CellularWorkflowHostForwarder.pendingResults[callID]?.createdAt ?? Date(), result: outcome)
            CellularWorkflowHostForwarder.pendingLock.unlock()
        }
        return callID
    }

    /// 结果未就绪返回 nil；就绪返回结果字典并顺手销账（一张 callID 只读一次）。
    @objc(forwardResultForCallID:)
    public static func forwardResult(forCallID callID: String) -> NSDictionary? {
        pendingLock.lock()
        defer { pendingLock.unlock() }

        guard let pending = pendingResults[callID], let result = pending.result else {
            return nil
        }
        pendingResults.removeValue(forKey: callID)
        return result
    }

    // MARK: 刷新所有应用的转发入口（甲-2 护栏续笔）
    //
    // 同一个桥、另一套暂存区：SS 的 RefreshAllAppsIntent 真口在宿主
    // 语境下经这里转发，汇入 RefreshHandler.runRefreshAll（与代理口
    // 的 startRefresh 平行、带回成功数的一条路）。标识与 mangled 名
    // 与代理口 performIntentRefresh 用的同一组。结果字典形状：
    // 成功 {"refreshedCount": NSNumber}，失败 {"error": String}。

    private static var refreshAllPendingResults: [String: PendingResult] = [:]

    @objc(startRefreshAllForward)
    public static func startRefreshAllForward() -> String {
        let callID = UUID().uuidString

        pendingLock.lock()
        // 同工作流入口：顺手清掉无人认领的旧结果（调用方超时离场时
        // 留下），防无限积压；刷新耗时以分钟计，保留窗给宽一些。
        let cutoff = Date().addingTimeInterval(-1800)
        refreshAllPendingResults = refreshAllPendingResults.filter { $0.value.createdAt > cutoff }
        refreshAllPendingResults[callID] = PendingResult(createdAt: Date(), result: nil)
        pendingLock.unlock()

        Task {
            let outcome: NSDictionary
            do {
                let refreshedCount = try await RefreshHandler.shared.runRefreshAll(identifier: "RefreshAllIntent", mangledName: "9SideStore20RefreshAllAppsIntentV")
                outcome = ["refreshedCount": NSNumber(value: refreshedCount)]
            } catch {
                outcome = ["error": error.localizedDescription]
            }

            CellularWorkflowHostForwarder.pendingLock.lock()
            CellularWorkflowHostForwarder.refreshAllPendingResults[callID] = PendingResult(createdAt: CellularWorkflowHostForwarder.refreshAllPendingResults[callID]?.createdAt ?? Date(), result: outcome)
            CellularWorkflowHostForwarder.pendingLock.unlock()
        }
        return callID
    }

    /// 结果未就绪返回 nil；就绪返回结果字典并顺手销账（一张 callID 只读一次）。
    @objc(refreshAllForwardResultForCallID:)
    public static func refreshAllForwardResult(forCallID callID: String) -> NSDictionary? {
        pendingLock.lock()
        defer { pendingLock.unlock() }

        guard let pending = refreshAllPendingResults[callID], let result = pending.result else {
            return nil
        }
        refreshAllPendingResults.removeValue(forKey: callID)
        return result
    }
}
