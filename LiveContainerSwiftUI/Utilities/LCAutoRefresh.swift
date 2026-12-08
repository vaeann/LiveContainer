//
//  LCAutoRefresh.swift
//  LiveContainerSwiftUI
//
//  静默续签（Ann 2026-12-08）：打开 LC 时（及后台保活窗口内）
//  检查侧载应用到期日，有应用进入提前天数窗口就经工作流转发
//  通道让内置 SideStore 静默刷新一轮——不跳快捷指令、不开关
//  蜂窝数据。客体侧判定：到期还早回 notNeeded、会开关数据回
//  skippedNoJumps，两者都不跑管线；真跑的成败经 state 带回，
//  前台用应用内浮动条提示（系统通知在前台不弹横幅），系统
//  通知由客体侧照常发送、管后台与通知中心。
//
//  简化版取舍（Ann 拍板）：复用手动工作流的单等待槽，不建
//  独立槽。自动续签占槽期间手动跑快捷指令会干净报错停下、
//  数据不动，自动续签照常刷完；手动占槽时自动续签让路。
//
//  节流与省电（Ann 2026-12-08 指出：查一次就知道下次何时
//  刷，不用频繁查）：客体每次回带最近到期日，宿主存下后只在
//  进入提前窗口时才喊客体——没到时间的前台打开、后台 tick
//  都只是本地看一眼时钟，不拉起客体、不走通道。例外两个：
//  每天最多一次复核（防装/删/手动刷让存的到期日过期），
//  上轮跳过时重试间隔放宽到 5 分钟（连上 Wi-Fi 后能及时补刷）。
//  失败后 24 小时不再试。跳过浮动条最短间隔 1 小时。后台
//  tick 只在进程真在跑时触发——无客体、保活关、保活到限后
//  进程挂起，定时器自然不响，不做无限后台调度。
//

import Foundation
import UIKit

// 不标 @available：设置页在 iOS 15 部署目标下引用本引擎，
// 可用性在 checkAndRefreshIfNeeded 入口统一把关。
@MainActor
enum LCAutoRefresh
{
    // MARK: - 设置（App Group，与设置页 @AppStorage 同键同组）

    static let enabledKey = "LCAutoRefreshEnabled"
    static let leadDaysKey = "LCAutoRefreshLeadDays"
    private static let lastCheckKey = "LCAutoRefreshLastCheck"
    private static let lastFailureKey = "LCAutoRefreshLastFailure"
    private static let lastSkippedBannerKey = "LCAutoRefreshLastSkippedBanner"
    private static let knownExpirationKey = "LCAutoRefreshKnownExpiration"
    private static let lastStateKey = "LCAutoRefreshLastState"

    private static var defaults: UserDefaults { LCUtils.appGroupUserDefault }

    static var isEnabled: Bool { defaults.bool(forKey: enabledKey) }

    /// 续签时机：提前天数，2–6，缺省 3。
    static var leadDays: Int
    {
        let value = defaults.integer(forKey: leadDaysKey)
        return value == 0 ? 3 : min(max(value, 2), 6)
    }

    // MARK: - 生命周期

    private static var installed = false
    private static var isRunning = false
    private static var backgroundTimer: Timer?

    static func install()
    {
        guard !installed else { return }
        installed = true

        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                stopBackgroundTimer()
                await checkAndRefreshIfNeeded(isBackground: false)
            }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in startBackgroundTimer() }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in stopBackgroundTimer() }
        }
    }

    private static func startBackgroundTimer()
    {
        guard isEnabled, backgroundTimer == nil else { return }
        let timer = Timer(timeInterval: 60, repeats: true) { _ in
            Task { @MainActor in
                await checkAndRefreshIfNeeded(isBackground: true)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        backgroundTimer = timer
    }

    private static func stopBackgroundTimer()
    {
        backgroundTimer?.invalidate()
        backgroundTimer = nil
    }

    // MARK: - 检查与刷新

    static func checkAndRefreshIfNeeded(isBackground: Bool, force: Bool = false) async
    {
        guard #available(iOS 17.0, *) else { return }
        guard isEnabled, !isRunning else { return }

        let now = Date()
        let lastCheck = defaults.object(forKey: lastCheckKey) as? Date

        // 省电闸：存着最近到期日且还没进提前窗口时，本地看
        // 一眼时钟就返回，不喊客体。每天留一次复核，防装/删/
        // 手动刷让存的到期日过期。到期日未知（首查）直接查。
        let knownExpiration = defaults.object(forKey: knownExpirationKey) as? Date
        let dueDate = knownExpiration?.addingTimeInterval(-TimeInterval(leadDays) * 24 * 60 * 60)
        let isDue = dueDate.map { now >= $0 } ?? true
        let revalidationDue = lastCheck.map { now.timeIntervalSince($0) >= 24 * 60 * 60 } ?? true
        if !force && !isDue && !revalidationDue
        {
            return
        }

        // 已到期（或复核）才走到喊客体这一步，再按节流拦：
        // 后台 5 分钟；前台平时 1 小时，上轮跳过时 5 分钟
        // （连上 Wi-Fi 打开 LC 能及时补刷）。
        let lastState = defaults.string(forKey: lastStateKey)
        let throttle: TimeInterval = (isBackground || lastState == "skippedNoJumps" || lastState == "busy") ? 5 * 60 : 60 * 60
        if !force, let lastCheck, now.timeIntervalSince(lastCheck) < throttle
        {
            return
        }
        if let lastFailure = defaults.object(forKey: lastFailureKey) as? Date,
           now.timeIntervalSince(lastFailure) < 24 * 60 * 60
        {
            return
        }
        // 手动工作流占着单槽：让路且不记账，下次触发再试。
        guard !bridgeIsWorkflowInProgress() else { return }

        isRunning = true
        defer { isRunning = false }

        do
        {
            let result = try await bridgePerformAutoRefresh(leadDays: leadDays)
            defaults.set(Date(), forKey: lastCheckKey)
            defaults.set(result.state, forKey: lastStateKey)
            if result.nearestExpiration > 0
            {
                defaults.set(Date(timeIntervalSince1970: result.nearestExpiration), forKey: knownExpirationKey)
            }
            else if result.state == "notNeeded"
            {
                // 名单为空（没有可续的应用）：没有到期日可记，
                // 用哨兵把下次检查推到 24 小时后复核，免得每个
                // 节流窗口都喊客体查一遍空名单。
                defaults.set(Date().addingTimeInterval(TimeInterval(leadDays) * 24 * 60 * 60 + 24 * 60 * 60),
                             forKey: knownExpirationKey)
            }

            switch result.state
            {
            case "skippedNoJumps":
                postSkippedPillIfNeeded()
            case "refreshed":
                if result.noticeAllowed
                {
                    postPill(kind: "success",
                             message: "lc.autoRefresh.completed %lld".localizeWithFormat(result.refreshedCount),
                             persistent: false)
                }
            case "failed":
                defaults.set(Date(), forKey: lastFailureKey)
                if result.noticeAllowed
                {
                    let message = result.failedCount > 0
                        ? "lc.autoRefresh.failed %lld".localizeWithFormat(result.failedCount)
                        : "lc.autoRefresh.failedPlain".loc
                    postPill(kind: "error", message: message, persistent: false)
                }
            default:
                // notNeeded 或手动形结果：静默，不打扰。
                break
            }
        }
        catch
        {
            // 竞态窗口里手动任务抢先占槽：让路不记账。手动任务
            // 可能在 catch 执行前已结束、槽已空，所以除查槽外
            // 再认单槽报错原文。
            if bridgeIsWorkflowInProgress()
                || error.localizedDescription.contains("另一个续签任务正在进行中")
            {
                return
            }
            // 超时（客体可能还在跑、系统通知随后会到）与客体
            // 拉起失败都记失败退避，免得反复撞上在跑的管线。
            defaults.set(Date(), forKey: lastCheckKey)
            defaults.set(Date(), forKey: lastFailureKey)
            NSLog("[LCAutoRefresh] check failed: %@", error.localizedDescription)
        }
    }

    // MARK: - 应用内浮动条

    private static func postSkippedPillIfNeeded()
    {
        let now = Date()
        if let lastBanner = defaults.object(forKey: lastSkippedBannerKey) as? Date,
           now.timeIntervalSince(lastBanner) < 60 * 60
        {
            return
        }
        defaults.set(now, forKey: lastSkippedBannerKey)
        postPill(kind: "warning",
                 message: "lc.autoRefresh.skipped".loc,
                 persistent: true)
    }

    private static func postPill(kind: String, message: String, persistent: Bool)
    {
        NotificationCenter.default.post(
            name: NSNotification.AutoRefreshPillNotification,
            object: ["kind": kind, "message": message, "persistent": persistent] as [String: Any])
    }

    // MARK: - 到 SideStoreSupport 的动态桥
    //
    // 本框架不能直接 import SideStoreSupport（桥接头文件与
    // LiveContainerShared 的 LCSharedUtils 声明重复，365/366
    // 编译失败实测），改按类名动态查找框架里的
    // LCAutoRefreshBridge——运行时同进程，类必然在场。

    private struct BridgeResult
    {
        var state: String
        var noticeAllowed: Bool
        var refreshedCount: Int
        var failedCount: Int
        var nearestExpiration: Double
    }

    private static var bridgeClass: LCAutoRefreshBridgeProtocol.Type?
    {
        NSClassFromString("LCAutoRefreshBridge") as? LCAutoRefreshBridgeProtocol.Type
    }

    private static func bridgeIsWorkflowInProgress() -> Bool
    {
        bridgeClass?.isWorkflowInProgress() ?? false
    }

    private static func bridgePerformAutoRefresh(leadDays: Int) async throws -> BridgeResult
    {
        guard let bridgeClass else
        {
            throw NSError(domain: "LCAutoRefresh", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "静默续签桥不可用。"])
        }
        let payload: [String: Any] = await withCheckedContinuation { continuation in
            bridgeClass.performAutoRefresh(leadDays: leadDays) { payload in
                continuation.resume(returning: payload)
            }
        }
        if let message = payload["error"] as? String
        {
            throw NSError(domain: "LCAutoRefresh", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: message])
        }
        return BridgeResult(state: payload["state"] as? String ?? "",
                            noticeAllowed: payload["noticeAllowed"] as? Bool ?? false,
                            refreshedCount: payload["refreshedCount"] as? Int ?? 0,
                            failedCount: payload["failedCount"] as? Int ?? 0,
                            nearestExpiration: payload["nearestExpiration"] as? Double ?? 0)
    }
}

/// 与 SideStoreSupport 里 LCAutoRefreshBridge 同形的动态协议，
/// 只用于按类名查找后调用，不产生链接依赖。
@objc protocol LCAutoRefreshBridgeProtocol
{
    static func isWorkflowInProgress() -> Bool
    static func performAutoRefresh(leadDays: Int, completion: @escaping ([String: Any]) -> Void)
}
