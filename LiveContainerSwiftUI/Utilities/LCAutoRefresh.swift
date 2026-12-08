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
        LCAutoRefreshLog.log("引擎已安装（开关\(isEnabled ? "开" : "关")，提前 \(leadDays) 天）")

        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                stopBackgroundTimer()
                await checkAndRefreshIfNeeded(isBackground: false)
            }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                startBackgroundTimer()
            }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                stopBackgroundTimer()
            }
        }
    }

    /// Ann (2026-12-09): no per-minute polling. The
    /// refresh time is known (nearest expiration minus
    /// lead days), so arm one wake-up for that moment
    /// (or the daily revalidation, whichever comes
    /// first), check once, then re-arm from the updated
    /// state. A skipped/busy round retries in 5 minutes
    /// so joining Wi-Fi in the background still lands.
    /// With no known expiration yet, check once now to
    /// learn it, then arm.
    private static func startBackgroundTimer()
    {
        guard isEnabled, backgroundTimer == nil else { return }

        let now = Date()
        let knownExpiration = defaults.object(forKey: knownExpirationKey) as? Date
        let dueDate = knownExpiration?.addingTimeInterval(-TimeInterval(leadDays) * 24 * 60 * 60)
        let lastCheck = defaults.object(forKey: lastCheckKey) as? Date
        let lastState = defaults.string(forKey: lastStateKey)

        var wakeDate: Date?
        if let dueDate
        {
            wakeDate = dueDate
            if let lastCheck
            {
                let revalidationDate = lastCheck.addingTimeInterval(24 * 60 * 60)
                if revalidationDate < wakeDate! { wakeDate = revalidationDate }
                // Last round was skipped (cellular) or
                // yielded to a manual task and the refresh
                // time has passed: retry in 5 minutes.
                if (lastState == "skippedNoJumps" || lastState == "busy"), dueDate <= now
                {
                    let retryDate = lastCheck.addingTimeInterval(5 * 60)
                    if retryDate < wakeDate! || wakeDate! <= now { wakeDate = max(retryDate, now.addingTimeInterval(60)) }
                }
            }
        }

        guard let wakeDate, wakeDate > now else
        {
            // Due already (or expiration unknown): check
            // once, then arm the next wake-up. Keep at
            // least 5 minutes between background rounds
            // so a throttled/backed-off check cannot spin.
            let delay = lastCheck.map { max(60, 5 * 60 - now.timeIntervalSince($0)) } ?? 1
            let timer = Timer(timeInterval: delay, repeats: false) { _ in
                Task { @MainActor in
                    backgroundTimer = nil
                    await checkAndRefreshIfNeeded(isBackground: true)
                    startBackgroundTimer()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            backgroundTimer = timer
            return
        }

        LCAutoRefreshLog.log("后台检查已预约：\(LCAutoRefreshLog.dateString(wakeDate)) 查一次（应刷时间 \(LCAutoRefreshLog.dateString(dueDate))）")
        let timer = Timer(timeInterval: wakeDate.timeIntervalSince(now), repeats: false) { _ in
            Task { @MainActor in
                backgroundTimer = nil
                await checkAndRefreshIfNeeded(isBackground: true)
                startBackgroundTimer()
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
        if !isBackground || force { LCAutoRefreshLog.log("检查开始（\(isBackground ? "后台" : "前台")\(force ? "，强制" : "")，提前 \(leadDays) 天）") }
        guard #available(iOS 17.0, *) else
        {
            LCAutoRefreshLog.log("检查跳过：系统低于 iOS 17")
            return
        }
        guard isEnabled else
        {
            LCAutoRefreshLog.log("检查跳过：静默续签开关关闭")
            return
        }
        guard !isRunning else
        {
            LCAutoRefreshLog.log("检查跳过：上一轮检查还在运行")
            return
        }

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
            if !isBackground { LCAutoRefreshLog.log("检查跳过：还没到续签时间（已知最近到期 \(LCAutoRefreshLog.dateString(knownExpiration))，应刷时间 \(LCAutoRefreshLog.dateString(dueDate))，还差 \(LCAutoRefreshLog.durationString(dueDate?.timeIntervalSince(now) ?? 0))）") }
            return
        }
        if force
        {
            LCAutoRefreshLog.log("强制检查：绕过省电闸与节流")
        }
        else if !isDue
        {
            LCAutoRefreshLog.log("每日复核：还没到续签时间，但距上次检查已满 24 小时，复核一次到期日")
        }

        // 已到期（或复核）才走到喊客体这一步，再按节流拦：
        // 后台 5 分钟；前台平时 1 小时，上轮跳过时 5 分钟
        // （连上 Wi-Fi 打开 LC 能及时补刷）。
        let lastState = defaults.string(forKey: lastStateKey)
        let throttle: TimeInterval = (isBackground || lastState == "skippedNoJumps" || lastState == "busy") ? 5 * 60 : 60 * 60
        if !force, let lastCheck, now.timeIntervalSince(lastCheck) < throttle
        {
            if !isBackground { LCAutoRefreshLog.log("检查跳过：节流中（上轮状态 \(lastState ?? "无")，节流间隔 \(LCAutoRefreshLog.durationString(throttle))，还差 \(LCAutoRefreshLog.durationString(throttle - now.timeIntervalSince(lastCheck)))）") }
            return
        }
        if let lastFailure = defaults.object(forKey: lastFailureKey) as? Date,
           now.timeIntervalSince(lastFailure) < 24 * 60 * 60
        {
            if !isBackground { LCAutoRefreshLog.log("检查跳过：失败退避中（上次失败 \(LCAutoRefreshLog.dateString(lastFailure))，24 小时内不再试，还差 \(LCAutoRefreshLog.durationString(24 * 60 * 60 - now.timeIntervalSince(lastFailure)))）") }
            return
        }
        // 手动工作流占着单槽：让路且不记账，下次触发再试。
        guard !bridgeIsWorkflowInProgress() else
        {
            if !isBackground { LCAutoRefreshLog.log("检查让路：手动续签任务正在进行，不记账，下次触发再试") }
            return
        }

        isRunning = true
        defer { isRunning = false }

        do
        {
            LCAutoRefreshLog.log("喊内置 SideStore 检查/续签（提前 \(leadDays) 天）")
            let result = try await bridgePerformAutoRefresh(leadDays: leadDays)
            let nearest = result.nearestExpiration > 0
                ? LCAutoRefreshLog.dateString(Date(timeIntervalSince1970: result.nearestExpiration))
                : "无"
            LCAutoRefreshLog.log("SideStore 返回：状态 \(result.state)，刷新成功 \(result.refreshedCount) 个，失败 \(result.failedCount) 个，最近到期 \(nearest)，通知允许 \(result.noticeAllowed ? "是" : "否")")
            defaults.set(Date(), forKey: lastCheckKey)
            defaults.set(result.state, forKey: lastStateKey)
            if result.nearestExpiration > 0
            {
                defaults.set(Date(timeIntervalSince1970: result.nearestExpiration), forKey: knownExpirationKey)
            }
            else if result.state == "notNeeded"
            {
                LCAutoRefreshLog.log("没有可续的应用名单，下次检查推迟到 24 小时后复核")
                // 名单为空（没有可续的应用）：没有到期日可记，
                // 用哨兵把下次检查推到 24 小时后复核，免得每个
                // 节流窗口都喊客体查一遍空名单。
                defaults.set(Date().addingTimeInterval(TimeInterval(leadDays) * 24 * 60 * 60 + 24 * 60 * 60),
                             forKey: knownExpirationKey)
            }

            switch result.state
            {
            case "skippedNoJumps":
                LCAutoRefreshLog.log("本轮跳过：蜂窝下续签需开关数据，静默续签不执行")
                postSkippedPillIfNeeded()
            case "refreshed":
                if result.noticeAllowed
                {
                    LCAutoRefreshLog.log("续签成功，发出成功浮动条")
                    postPill(kind: "success",
                             message: "lc.autoRefresh.completed %lld".localizeWithFormat(result.refreshedCount),
                             persistent: false)
                }
                else
                {
                    LCAutoRefreshLog.log("续签成功，浮动条被通知设置压下，不提示")
                }
            case "failed":
                defaults.set(Date(), forKey: lastFailureKey)
                LCAutoRefreshLog.log("续签失败，记 24 小时失败退避")
                if result.noticeAllowed
                {
                    let message = result.failedCount > 0
                        ? "lc.autoRefresh.failed %lld".localizeWithFormat(result.failedCount)
                        : "lc.autoRefresh.failedPlain".loc
                    LCAutoRefreshLog.log("发出失败浮动条")
                    postPill(kind: "error", message: message, persistent: false)
                }
                else
                {
                    LCAutoRefreshLog.log("失败浮动条被通知设置压下，不提示")
                }
            default:
                // notNeeded 或手动形结果：静默，不打扰。
                LCAutoRefreshLog.log("本轮无需续签（状态 \(result.state)），静默不提示")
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
                LCAutoRefreshLog.log("检查让路：手动任务抢先占槽（\(error.localizedDescription)），不记账")
                return
            }
            // 超时（客体可能还在跑、系统通知随后会到）与客体
            // 拉起失败都记失败退避，免得反复撞上在跑的管线。
            defaults.set(Date(), forKey: lastCheckKey)
            defaults.set(Date(), forKey: lastFailureKey)
            LCAutoRefreshLog.log("检查失败，记 24 小时失败退避：\(error.localizedDescription)")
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
            LCAutoRefreshLog.log("跳过浮动条被 1 小时间隔压下（上次 \(LCAutoRefreshLog.dateString(lastBanner))），不重复提示")
            return
        }
        LCAutoRefreshLog.log("发出跳过浮动条（黄色，常驻到点掉）")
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


/// 静默续签调试日志（Ann 2026-12-09）：引擎每个动作记一行
/// 到 App Group 下的 autorefresh.log，设置页「续签日志」
/// 可看、复制、清空，方便排查时整段发给助手。写入走串行
/// 队列、失败静默，绝不影响续签本身。不设上限（Ann
/// 2026-12-09）：动作频率低，文件自然收尾，靠手动清空。
enum LCAutoRefreshLog
{
    private static let queue = DispatchQueue(label: "lc.autorefresh.log")
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    static var fileURL: URL
    {
        let root = LCPath.lcGroupDocPath.deletingLastPathComponent()
        return root.appendingPathComponent("autorefresh.log")
    }

    static func dateString(_ date: Date?) -> String
    {
        date.map { formatter.string(from: $0) } ?? "未知"
    }

    static func durationString(_ seconds: TimeInterval) -> String
    {
        if seconds < 90 { return "\(Int(seconds.rounded())) 秒" }
        if seconds < 90 * 60 { return "\(Int((seconds / 60).rounded())) 分钟" }
        return String(format: "%.1f 小时", seconds / 3600)
    }

    static func log(_ message: String)
    {
        queue.async {
            appendLine("\(formatter.string(from: Date())) \(message)")
        }
    }

    /// 清空后留一行带时间戳的记录，方便对照排查时段；
    /// 同步执行，日志页随即刷新能看到这一行。
    static func clear()
    {
        queue.sync {
            try? FileManager.default.removeItem(at: fileURL)
            appendLine("\(formatter.string(from: Date())) 日志已清空")
        }
    }

    private static func appendLine(_ line: String)
    {
        let url = fileURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        guard let data = (line + "\n").data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url)
        {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        }
        else
        {
            try? data.write(to: url)
        }
    }

}

/// 与 SideStoreSupport 里 LCAutoRefreshBridge 同形的动态协议，
/// 只用于按类名查找后调用，不产生链接依赖。
@objc protocol LCAutoRefreshBridgeProtocol
{
    static func isWorkflowInProgress() -> Bool
    static func performAutoRefresh(leadDays: Int, completion: @escaping ([String: Any]) -> Void)
}
