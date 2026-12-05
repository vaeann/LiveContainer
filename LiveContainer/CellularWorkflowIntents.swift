//
//  CellularWorkflowIntents.swift
//  LiveContainer
//
//  蜂窝续签工作流的 LC 侧「露面层」：纸条实体 + 四个代理口。
//
//  为什么这份声明必须住在主应用 target（2026-12-03 搬家）：它们原
//  先住在 SideStoreSupport 框架里，326 包实测——框架自己的
//  extract.actionsdata 里实体齐全，但主应用的 extract.actionsdata
//  里 LCCellularRenewalWorkflowStep 出现 0 次，快捷指令的花名册
//  登记不到它：编辑器里点「步骤」没有「接续标识」可选，运行时取
//  属性回落成显示名「蜂窝续签步骤」，Continue 拿着这四个字找不到
//  会话（325/326 两轮真机日志实锤）。实体与代理口改由主应用二进
//  制自己声明后，主应用元数据必然收录——SS 独立版就是这个摆法
//  （实体在应用本体里），从没出过这事。
//
//  分工：本文件只管声明与组装返回值；转发（XPC + 入场券/结果纸
//  条交接）在框架的 performCellularWorkflowIntent，纸条存档（内
//  存 + 落盘）在框架的 CellularWorkflowStep.swift，两边靠它公开
//  的三个存取函数对接。
//
//  与 SS 侧真口的对应：类名、显示名、参数名与 SS 侧一字不差，
//  Ann 已搭好的快捷指令继续可用；指令文件里不存实体类型名、字段
//  只按属性名绑，所以这次搬家（类型换模块）不需要重搭指令。
//

import AppIntents
import Foundation
import SideStoreSupport

// MARK: - Step 实体（递给快捷指令的纸条，镜像 SS 侧同名实体）

@available(iOS 17.0, *)
struct LCCellularRenewalWorkflowStep: AppEntity
{
    static var typeDisplayRepresentation: TypeDisplayRepresentation {
        return "蜂窝续签步骤"
    }

    static var defaultQuery = LCCellularRenewalWorkflowStepQuery()

    // 接续标识同时就是实体的 id：快捷指令靠它把同一次会话串起来。
    var id: String { self.continuation }

    @Property(title: "接续标识")
    var continuation: String

    @Property(title: "开启蜂窝")
    var cellularEnabled: Bool

    @Property(title: "已结束")
    var finished: Bool

    var displayRepresentation: DisplayRepresentation {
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
struct LCCellularRenewalWorkflowStepQuery: EntityQuery
{
    func entities(for identifiers: [LCCellularRenewalWorkflowStep.ID]) async throws -> [LCCellularRenewalWorkflowStep]
    {
        // 宿主进程读不到 guest 的会话存档，纸条只能来自本侧的纸条存档
        // （在框架里，内存 + 落盘两级，落盘保证换个进程来查也查得到
        // ——与 SS 侧查询背后有落盘会话存档是同一个道理）。
        return identifiers.compactMap { continuation in
            cachedCellularWorkflowStep(forContinuation: continuation).map { LCCellularRenewalWorkflowStep(result: $0) }
        }
    }

    func suggestedEntities() async throws -> [LCCellularRenewalWorkflowStep]
    {
        return allCachedCellularWorkflowSteps().map { LCCellularRenewalWorkflowStep(result: $0) }
    }
}

// MARK: - 四个代理口（转发到 guest 侧的 SS 真口）

/// 转发超时在 RefreshHandler 里以 domain "SideStore" / code 2 报错。
private func isCellularWorkflowTimeout(_ error: Error) -> Bool {
    let nsError = error as NSError
    return nsError.domain == "SideStore" && nsError.code == 2
}

@available(iOS 17.0, *)
struct RequiresCellularRenewalWorkflowIntent: AppIntent
{
    static var title: LocalizedStringResource = "检查续签网络"
    static var description = IntentDescription("检查当前是否需要走蜂窝续签：蜂窝续签已启用且当前没有 Wi-Fi 时返回真。")
    static var openAppWhenRun = false

    func perform() async throws -> some IntentResult & ReturnsValue<Bool>
    {
        do {
            let result = try await performCellularWorkflowIntent(identifier: "RequiresCellularRenewalWorkflowIntent", mangledTypeName: "9SideStore37RequiresCellularRenewalWorkflowIntentV", continuation: "")
            return .result(value: result.boolValue)
        } catch {
            // 超时说明 guest 联系不上：回「假」让指令走 Wi-Fi 分支，
            // 不碰蜂窝开关，也不要把指令挂死。
            if isCellularWorkflowTimeout(error) {
                return .result(value: false)
            }
            throw error
        }
    }
}

@available(iOS 17.0, *)
struct BeginCellularRenewalWorkflowIntent: AppIntent
{
    static var title: LocalizedStringResource = "开始蜂窝续签"
    static var description = IntentDescription("开始一次蜂窝续签工作流，返回第一张步骤纸条。")
    static var openAppWhenRun = false

    func perform() async throws -> some IntentResult & ReturnsValue<LCCellularRenewalWorkflowStep>
    {
        // SS 侧 Begin 只点火、立刻返回纸条，转发层同样不等管线干完。
        let result = try await performCellularWorkflowIntent(identifier: "BeginCellularRenewalWorkflowIntent", mangledTypeName: "9SideStore34BeginCellularRenewalWorkflowIntentV", continuation: "")
        let step = LCCellularRenewalWorkflowStep(result: result)
        storeCellularWorkflowStep(continuation: step.continuation, cellularEnabled: step.cellularEnabled, finished: step.finished)
        return .result(value: step)
    }
}

@available(iOS 17.0, *)
struct ContinueCellularRenewalWorkflowIntent: AppIntent
{
    static var title: LocalizedStringResource = "下一步蜂窝续签"
    static var description = IntentDescription("把接续标识传回，取下一张步骤纸条：蜂窝该开还是该关、是否已结束。调用它表示你已按上一张纸条设定完蜂窝数据。")
    static var openAppWhenRun = false

    @Parameter(title: "接续标识")
    var continuation: String

    static var parameterSummary: some ParameterSummary {
        Summary("下一步蜂窝续签 \(\.$continuation)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<LCCellularRenewalWorkflowStep>
    {
        do {
            let result = try await performCellularWorkflowIntent(identifier: "ContinueCellularRenewalWorkflowIntent", mangledTypeName: "9SideStore37ContinueCellularRenewalWorkflowIntentV", continuation: continuation)
            let step = LCCellularRenewalWorkflowStep(result: result)
            storeCellularWorkflowStep(continuation: step.continuation, cellularEnabled: step.cellularEnabled, finished: step.finished)
            return .result(value: step)
        } catch {
            // 任何转发错误都降级，绝不抛给快捷指令：指令没有「出错
            // 继续」，循环中途一抛错，后面的恢复段（无条件开数据 +
            // 再 Finish 一次）整段不跑，数据可能留关着（全线核查清
            // 单一·1）。此前只对超时（code 2）回退，像转发单槽被占
            // （code 1）这类错误照样打断指令。降级口径与原超时回退
            // 相同：有缓存纸条回缓存当「还在干」，没有回「蜂窝开、
            // 未结束」的保底纸条，让指令循环继续转；错误原因留日志。
            NSLog("[CellularWorkflow] Continue forwarding failed (%@), degrading to cached/default step", error.localizedDescription)
            if let cached = cachedCellularWorkflowStep(forContinuation: continuation) {
                return .result(value: LCCellularRenewalWorkflowStep(result: cached))
            }
            return .result(value: LCCellularRenewalWorkflowStep(continuation: continuation, cellularEnabled: true, finished: false))
        }
    }
}

@available(iOS 17.0, *)
struct FinishCellularRenewalWorkflowIntent: AppIntent
{
    static var title: LocalizedStringResource = "结束蜂窝续签"
    static var description = IntentDescription("结束一次蜂窝续签工作流并清理会话。无论成功失败，快捷指令都应先无条件打开蜂窝数据再调用它。")
    static var openAppWhenRun = false

    @Parameter(title: "接续标识")
    var continuation: String

    static var parameterSummary: some ParameterSummary {
        Summary("结束蜂窝续签 \(\.$continuation)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<Bool>
    {
        do {
            let result = try await performCellularWorkflowIntent(identifier: "FinishCellularRenewalWorkflowIntent", mangledTypeName: "9SideStore35FinishCellularRenewalWorkflowIntentV", continuation: continuation)
            return .result(value: result.boolValue)
        } catch {
            // 与 Continue 同口径：任何转发错误都回 false、绝不抛错
            // 打断指令。回 false 表示「未确认结束」：会话在 SS 侧
            // 保留，指令侧的无条件开蜂窝收尾照常执行，数据不会被
            // 忘在关着；错误原因留日志。
            NSLog("[CellularWorkflow] Finish forwarding failed (%@), reporting false", error.localizedDescription)
            return .result(value: false)
        }
    }
}

// MARK: - Wi-Fi续签（工作流）代理口
//
// Ann 2026-12-05 拍板：上游「刷新所有应用」的长链在二合一冷启动
// 下一直死，改走工作流转发通道（与上面四口同一条路，已验冷跑）。
// SS 侧真口 RefreshAllAppsWorkflowIntent 在 guest 里直接跑完整条
// 刷新管线，结果与错误经纸条/抛错回带。本口只管露面与组装对话
// 文案；与四口不同，这里不做降级兜底——刷新失败就该把原文报错
// 给快捷指令看（没有「蜂窝数据忘开」那种安全顾虑）。

@available(iOS 17.0, *)
struct RefreshAllAppsWorkflowIntent: AppIntent
{
    static var title: LocalizedStringResource = "Wi-Fi续签（工作流）"
    static var description = IntentDescription("刷新你侧载的应用，防止它们过期。走蜂窝续签工作流同款通道，冷启动可用。")
    static var openAppWhenRun = false

    func perform() async throws -> some IntentResult & ProvidesDialog
    {
        do {
            _ = try await performCellularWorkflowIntent(identifier: "RefreshAllAppsWorkflowIntent", mangledTypeName: "9SideStore28RefreshAllAppsWorkflowIntentV", continuation: "")
            return .result(dialog: "已完成 Wi-Fi 续签。")
        } catch {
            // 转发看门狗的原文案写的是蜂窝工作流，换成刷新口径再抛；
            // 其余错误（guest 回带的管线原文等）原样透传。
            if isCellularWorkflowTimeout(error) {
                throw NSError(domain: "SideStore", code: 2, userInfo: [NSLocalizedDescriptionKey: "Wi-Fi续签超时：内置 SideStore 未在合理时间内完成刷新。"])
            }
            throw error
        }
    }
}
