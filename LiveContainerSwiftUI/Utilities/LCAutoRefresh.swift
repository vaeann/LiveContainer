//
//  LCAutoRefresh.swift
//  LiveContainerSwiftUI
//
//  静默续签（Ann 2026-12-09 精简重构）：事件触发式检查。
//  只有三个时机查一次：打开开关、打开 LC（含切回前台）、
//  改提前天数。每次喊内置 SideStore 查真实到期状态——
//  没到应刷时间就结束，到了或已过期就直接刷，纯蜂窝整轮
//  跳过，失败提醒后等下个时机再试。没有后台定时唤醒、
//  省电闸、节流、失败退避、每日复核，也不缓存到期日：
//  闸门叠多了互相挡（手动重开开关被退避挡下实测），
//  简单才可靠。代价：不开 LC 就不刷，靠提前天数缓冲。
//
//  只保留两个保护：运行锁（正在查不重复查）、跳过黄条
//  1 小时间隔（只限提示，不限检查）。手动工作流占槽时
//  让路，下个时机再查。客体侧判定与刷新不变：到期还早
//  回 notNeeded、会开关数据回 skippedNoJumps，真跑的
//  成败经 state 带回，前台浮动条提示，系统通知照常。
//

import Foundation
import UIKit

// 不标 @available：设置页在 iOS 15 部署目标下引用本引擎，
// 可用性在 check 入口统一把关。
@MainActor
enum LCAutoRefresh
{
    // MARK: - 设置（App Group，与设置页 @AppStorage 同键同组）

    static let enabledKey = "LCAutoRefreshEnabled"
    static let leadDaysKey = "LCAutoRefreshLeadDays"
    private static let lastSkippedBannerKey = "LCAutoRefreshLastSkippedBanner"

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

    static func install()
    {
        guard !installed else { return }
        installed = true
        LCAutoRefreshLog.log("引擎已安装（开关\(isEnabled ? "开" : "关")，提前 \(leadDays) 天）")

        // 打开 LC（含从后台切回前台）查一次。
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                await check(source: "打开 LC")
            }
        }
    }

    // MARK: - 检查与刷新

    /// 三个触发时机共用这一个入口：打开开关、打开 LC、
    /// 改提前天数。source 只进日志，方便对照排查。
    static func check(source: String) async
    {
        // 开关关：完全不查不记，免得每次打开 LC 都刷噪音。
        guard isEnabled else { return }
        guard #available(iOS 17.0, *) else
        {
            LCAutoRefreshLog.log("检查跳过：系统低于 iOS 17")
            return
        }
        // 运行锁：正在查就忽略新触发，防两轮撞车。
        guard !isRunning else
        {
            LCAutoRefreshLog.log("检查跳过：上一轮检查还在运行（触发：\(source)）")
            return
        }
        // 手动工作流占着单槽：让路，下个时机再查。
        guard !bridgeIsWorkflowInProgress() else
        {
            LCAutoRefreshLog.log("检查让路：手动续签任务正在进行（触发：\(source)），下个时机再查")
            return
        }

        isRunning = true
        defer { isRunning = false }

        LCAutoRefreshLog.log("检查开始（触发：\(source)，提前 \(leadDays) 天）")
        do
        {
            let result = try await bridgePerformAutoRefresh(leadDays: leadDays)
            let nearest = result.nearestExpiration > 0
                ? LCAutoRefreshLog.dateString(Date(timeIntervalSince1970: result.nearestExpiration))
                : "无"
            LCAutoRefreshLog.log("SideStore 返回：状态 \(result.state)，刷新成功 \(result.refreshedCount) 个，失败 \(result.failedCount) 个，最近到期 \(nearest)，通知允许 \(result.noticeAllowed ? "是" : "否")")

            switch result.state
            {
            case "skippedNoJumps":
                LCAutoRefreshLog.log("本轮跳过：纯蜂窝，静默续签不执行")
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
                LCAutoRefreshLog.log("续签失败，下个时机再试")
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
                // notNeeded：没到应刷时间或没有可续应用，
                // 静默结束，不提示。
                LCAutoRefreshLog.log("本轮无需续签（状态 \(result.state)），静默不提示")
                break
            }
        }
        catch
        {
            // 竞态窗口里手动任务抢先占槽：让路。手动任务
            // 可能在 catch 执行前已结束、槽已空，所以除
            // 查槽外再认单槽报错原文。
            if bridgeIsWorkflowInProgress()
                || error.localizedDescription.contains("另一个续签任务正在进行中")
            {
                LCAutoRefreshLog.log("检查让路：手动任务抢先占槽（\(error.localizedDescription)），下个时机再查")
                return
            }
            LCAutoRefreshLog.log("检查失败，下个时机再试：\(error.localizedDescription)")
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
        if let cls = NSClassFromString("LCAutoRefreshBridge") as? LCAutoRefreshBridgeProtocol.Type
        {
            return cls
        }
        // SideStoreSupport is not linked into the host; it
        // is only dlopen'ed when a guest launches. At LC
        // launch (the main silent-renewal trigger) the
        // bridge class is therefore absent until the
        // framework is loaded explicitly (Ann's log
        // 2026-12-09: 检查失败：静默续签桥不可用).
        let path = Bundle.main.bundlePath + "/Frameworks/SideStoreSupport.framework/SideStoreSupport"
        dlopen(path, RTLD_LAZY)
        return NSClassFromString("LCAutoRefreshBridge") as? LCAutoRefreshBridgeProtocol.Type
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
