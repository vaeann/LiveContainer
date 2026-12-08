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

/// 静默续签（LC 自动续签）的让路信号：手动工作流正占着单等待槽
/// 时为真，自动续签本轮直接让路、下次再试。只看得见宿主侧等待
/// 槽——客体内手动刷新、老口刷新不在此列，靠客体侧开关数据判断
/// 与单槽报错兜底（简化版取舍，Ann 2026-12-08）。
@available(iOS 17.0, *)
public func isCellularWorkflowInProgress() -> Bool {
    return RefreshHandler.shared.workflowContinuation != nil
}


/// 静默续签引擎（LiveContainerSwiftUI）到转发入口的桥。
/// SwiftUI 框架不能直接 import SideStoreSupport：会把本框架
/// 的桥接头文件拖进来，与 LiveContainerShared 的 LCSharedUtils
/// 声明重复、编译失败（365/366 实测）。引擎改用类名动态查找
/// 本桥，运行时同进程直达，不需要链接依赖。
@objc(LCAutoRefreshBridge)
public final class LCAutoRefreshBridge: NSObject
{
    @objc public static func isWorkflowInProgress() -> Bool
    {
        if #available(iOS 17.0, *)
        {
            return isCellularWorkflowInProgress()
        }
        return false
    }

    @objc public static func performAutoRefresh(leadDays: Int, completion: @escaping ([String: Any]) -> Void)
    {
        guard #available(iOS 17.0, *) else
        {
            completion(["error": "iOS 17 required"])
            return
        }
        Task
        {
            do
            {
                let result = try await performCellularWorkflowIntent(
                    identifier: "RefreshAllAppsWorkflowIntent",
                    mangledTypeName: "9SideStore28RefreshAllAppsWorkflowIntentV",
                    continuation: "autoRefresh:\(leadDays)")
                completion(["state": result.state,
                            "noticeAllowed": result.noticeAllowed,
                            "refreshedCount": result.refreshedCount,
                            "failedCount": result.failedCount,
                            "nearestExpiration": result.nearestExpiration])
            }
            catch
            {
                completion(["error": error.localizedDescription])
            }
        }
    }
}

class RefreshHandler: NSObject, RefreshServer {
    var c: UnsafeContinuation<(), any Error>? = nil
    var workflowContinuation: UnsafeContinuation<CellularWorkflowForwardResult, any Error>? = nil
    var workflowNonce: String? = nil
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
        
        if c != nil {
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
            // 书签拿不到绝不能强制解包（原写法失败时返回 nil、调用
            // 方强解会崩）：走现成的 throws 通道把错误交回快捷指令，
            // 底层原因 bookmarkForURL 已记日志。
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
        
        // 客人若永不回 finish（崩溃或卡死），这里不能无限等：120 秒
        // 超时按失败收场，让快捷指令拿到明确错误而不是泛化报错。
        // finish 正常到达时会先把 c 置 nil，看门狗不会重复 resume。
        try await withUnsafeThrowingContinuation { c in
            self.c = c
            DispatchQueue.main.asyncAfter(deadline: .now() + 120) {
                if let c = self.c {
                    c.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "等待内置 SideStore 完成刷新超时。"]))
                    self.c = nil
                }
            }
        }
        
    }

    func finishRefreshAll(withRefreshedCount refreshedCount: Int, error: String?) {
        // 带数转发路（runRefreshAll）已随甲-2 删码移除，不再有等着
        // 拿成功数的等待方；客人侧完成报告仍统一走这个回调，一律
        // 与 finish(_:) 同义消化——代理口老路（startRefresh）只等
        // 成败，本来就不关心成功数。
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
            throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "另一个续签任务正在进行中，请稍后再试。"])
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

    func finishCellularWorkflow(withContinuation continuation: String, cellularEnabled: Bool, finished: Bool, boolValue: Bool, state: String, noticeAllowed: Bool, refreshedCount: Int, failedCount: Int, nearestExpiration: Double, error: String?) {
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
            c.resume(returning: CellularWorkflowForwardResult(continuation: continuation, cellularEnabled: cellularEnabled, finished: finished, boolValue: boolValue, state: state, noticeAllowed: noticeAllowed, refreshedCount: refreshedCount, failedCount: failedCount, nearestExpiration: nearestExpiration))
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
