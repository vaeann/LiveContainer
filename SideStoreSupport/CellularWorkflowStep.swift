//
//  CellularWorkflowStep.swift
//  SideStoreSupport
//
//  蜂窝续签工作流的 LC 侧镜像类型。
//
//  快捷指令只能看见 LC（宿主）名下的动作，内嵌 SS 的四个工作流口
//  （检查续签网络 / 开始 / 下一步 / 结束蜂窝续签）在 SS 仓库里实现，
//  LC 侧在 SideStore.swift 里摆四个同名代理口转发。本文件是纸条
//  （Step 实体）的镜像：字段名、类型、中文显示名必须与 SS 侧
//  CellularRenewalWorkflowStep 一字不差——快捷指令里对纸条字段的
//  引用靠名字对上，差一个字就断。SS 侧改字段时这边必须同步改。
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
public struct CellularRenewalWorkflowStep: AppEntity
{
    public static var typeDisplayRepresentation: TypeDisplayRepresentation {
        return "蜂窝续签步骤"
    }

    public static var defaultQuery = CellularRenewalWorkflowStepQuery()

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
public struct CellularRenewalWorkflowStepQuery: EntityQuery
{
    public init() {}

    public func entities(for identifiers: [CellularRenewalWorkflowStep.ID]) async throws -> [CellularRenewalWorkflowStep]
    {
        // 宿主进程读不到 guest 的会话存档，纸条只能来自本进程缓存：
        // 每次代理口拿到新纸条都会存一份进来（见 CellularWorkflowStepCache）。
        return identifiers.compactMap { CellularWorkflowStepCache.shared.step(forContinuation: $0) }
    }

    public func suggestedEntities() async throws -> [CellularRenewalWorkflowStep]
    {
        return CellularWorkflowStepCache.shared.allSteps()
    }
}

// MARK: - 本进程纸条缓存

/// 代理口每次拿到纸条就存一份，供 EntityQuery 解析快捷指令手里的
/// Step 引用，也供「下一步」转发超时时回一张「还在干」的旧纸条，
/// 不把指令挂死。只存内存即可：进程重启后缓存为空，超时兜底退化为
/// 默认纸条（蜂窝开着、未结束），指令循环会再来问。
@available(iOS 17.0, *)
final class CellularWorkflowStepCache: @unchecked Sendable
{
    static let shared = CellularWorkflowStepCache()

    private let lock = NSLock()
    private var stepsByContinuation: [String: CellularRenewalWorkflowStep] = [:]

    private init() {}

    func store(_ step: CellularRenewalWorkflowStep)
    {
        self.lock.withLock {
            self.stepsByContinuation[step.continuation] = step
        }
    }

    func step(forContinuation continuation: String) -> CellularRenewalWorkflowStep?
    {
        return self.lock.withLock {
            return self.stepsByContinuation[continuation]
        }
    }

    func allSteps() -> [CellularRenewalWorkflowStep]
    {
        return self.lock.withLock {
            return Array(self.stepsByContinuation.values)
        }
    }
}
