//
//  CellularWorkflowStep.swift
//  SideStoreSupport
//
//  蜂窝续签工作流的 LC 侧镜像类型。
//
//  快捷指令只能看见 LC（宿主）名下的动作，内嵌 SS 的四个工作流口
//  （检查续签网络 / 开始 / 下一步 / 结束蜂窝续签）在 SS 仓库里实现，
//  LC 侧在 SideStore.swift 里摆四个同名代理口转发。本文件是纸条
//  （Step 实体）的镜像。
//
//  与 SS 侧 CellularRenewalWorkflowStep 的对应关系（2026-12-03 修订）：
//  - 必须一字不差的：实体的显示名（蜂窝续签步骤）、三个属性的名字与
//    中文标题（continuation/接续标识、cellularEnabled/开启蜂窝、
//    finished/已结束）。快捷指令里对纸条字段的引用靠属性名对上。
//  - 必须不同的：Swift 类型名。二合一包里同时住着 SS 宾客侧的
//    CellularRenewalWorkflowStep（模块 SideStore）与本镜像（模块
//    SideStoreSupport），同名类型在应用级 AppIntents 元数据里按
//    简单名合并，名字被宾客侧那套抢注——快捷指令解析纸条属性时
//    找的是宾客侧的实体与查询，取不到接续标识，只能拿实体的显示名
//    「蜂窝续签步骤」当字符串顶替（325 真机日志实锤）。所以本镜像
//    改名 LCCellularRenewalWorkflowStep，类型身份唯一，解析必然
//    落到本文件的查询上。SS 侧改字段时这边仍须同步改字段。
//

import Foundation
import AppIntents

/// 一次转发调用带回来的结果：纸条三字段 + Bool 口（检查/结束）的返回值。
struct CellularWorkflowForwardResult
{
    var continuation: String
    var cellularEnabled: Bool
    var finished: Bool
    var boolValue: Bool
}

// MARK: - Step 实体（递给快捷指令的纸条，镜像 SS 侧同名实体）

@available(iOS 17.0, *)
public struct LCCellularRenewalWorkflowStep: AppEntity
{
    public static var typeDisplayRepresentation: TypeDisplayRepresentation {
        return "蜂窝续签步骤"
    }

    public static var defaultQuery = LCCellularRenewalWorkflowStepQuery()

    // 接续标识同时就是实体的 id：快捷指令靠它把同一次会话串起来。
    public var id: String { self.continuation }

    @Property(title: "接续标识")
    public var continuation: String

    @Property(title: "开启蜂窝")
    public var cellularEnabled: Bool

    @Property(title: "已结束")
    public var finished: Bool

    public var displayRepresentation: DisplayRepresentation {
        return DisplayRepresentation(title: "蜂窝续签步骤")
    }

    init(continuation: String, cellularEnabled: Bool, finished: Bool)
    {
        self.continuation = continuation
        self.cellularEnabled = cellularEnabled
        self.finished = finished
    }

    init(result: CellularWorkflowForwardResult)
    {
        self.init(continuation: result.continuation, cellularEnabled: result.cellularEnabled, finished: result.finished)
    }
}

@available(iOS 17.0, *)
public struct LCCellularRenewalWorkflowStepQuery: EntityQuery
{
    public init() {}

    public func entities(for identifiers: [LCCellularRenewalWorkflowStep.ID]) async throws -> [LCCellularRenewalWorkflowStep]
    {
        // 宿主进程读不到 guest 的会话存档，纸条只能来自本侧的纸条存档：
        // 每次代理口拿到新纸条都会存一份进来（见 CellularWorkflowStepCache，
        // 内存 + 落盘两级，落盘保证换个进程来查也查得到——与 SS 侧查询
        // 背后有落盘会话存档是同一个道理）。
        return identifiers.compactMap { CellularWorkflowStepCache.shared.step(forContinuation: $0) }
    }

    public func suggestedEntities() async throws -> [LCCellularRenewalWorkflowStep]
    {
        return CellularWorkflowStepCache.shared.allSteps()
    }
}

// MARK: - 本侧纸条存档（内存 + 落盘）

/// 代理口每次拿到纸条就存一份，供 EntityQuery 解析快捷指令手里的
/// Step 引用，也供「下一步」转发超时时回一张「还在干」的旧纸条，
/// 不把指令挂死。
///
/// 为什么必须落盘：快捷指令取纸条属性时走 EntityQuery，来查的进程
/// 不一定是刚跑完 Begin 的那个进程（宿主进程被系统回收后重拉是常
/// 态）。只存内存时新进程里查无此纸条，快捷指令取不到「接续标识」
/// 就退化成显示名——SS 侧同理，其查询背后是落盘的会话存档，所以
/// 独立版从没出过这事。落盘位置取 LC 自己的 App Group 容器（宿主
/// 进程可直读），取不到时退到本进程文档目录。
@available(iOS 17.0, *)
final class CellularWorkflowStepCache: @unchecked Sendable
{
    static let shared = CellularWorkflowStepCache()

    private struct StoredStep: Codable
    {
        var cellularEnabled: Bool
        var finished: Bool
    }

    private let lock = NSLock()
    private var stepsByContinuation: [String: LCCellularRenewalWorkflowStep] = [:]
    private var didLoadFromDisk = false

    private init() {}

    // MARK: 落盘

    private var storageFileURL: URL? {
        if let groupID = LCSharedUtils.appGroupID(), !groupID.isEmpty, groupID != "Unknown",
           let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID)
        {
            return container.appendingPathComponent("CellularWorkflowSteps.json")
        }
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent("CellularWorkflowSteps.json")
    }

    /// 必须在 lock 内调用。把落盘的纸条并进内存（只补内存里没有的，
    /// 内存里的更新，不让旧存档盖掉）。
    private func loadFromDiskIfNeededLocked()
    {
        guard !self.didLoadFromDisk else { return }
        self.didLoadFromDisk = true

        guard let url = self.storageFileURL,
              let data = try? Data(contentsOf: url),
              let stored = try? JSONDecoder().decode([String: StoredStep].self, from: data) else { return }

        for (continuation, record) in stored where self.stepsByContinuation[continuation] == nil
        {
            self.stepsByContinuation[continuation] = LCCellularRenewalWorkflowStep(continuation: continuation,
                                                                                    cellularEnabled: record.cellularEnabled,
                                                                                    finished: record.finished)
        }
    }

    /// 必须在 lock 内调用。写盘失败不致命：内存缓存仍在，本进程内的
    /// 解析不受影响，只是跨进程解析退化回旧行为。
    private func persistLocked()
    {
        guard let url = self.storageFileURL else { return }

        let stored = self.stepsByContinuation.mapValues { StoredStep(cellularEnabled: $0.cellularEnabled, finished: $0.finished) }
        if let data = try? JSONEncoder().encode(stored)
        {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: [.atomic])
        }
    }

    // MARK: 存取

    func store(_ step: LCCellularRenewalWorkflowStep)
    {
        self.lock.withLock {
            self.loadFromDiskIfNeededLocked()
            self.stepsByContinuation[step.continuation] = step
            self.persistLocked()
        }
    }

    func step(forContinuation continuation: String) -> LCCellularRenewalWorkflowStep?
    {
        return self.lock.withLock {
            self.loadFromDiskIfNeededLocked()
            return self.stepsByContinuation[continuation]
        }
    }

    func allSteps() -> [LCCellularRenewalWorkflowStep]
    {
        return self.lock.withLock {
            self.loadFromDiskIfNeededLocked()
            return Array(self.stepsByContinuation.values)
        }
    }
}
