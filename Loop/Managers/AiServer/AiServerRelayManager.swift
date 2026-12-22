//
//  AiServerRelayManager.swift
//  Loop
//
//  Coordinates AAPS-compatible relay telemetry upload, command polling,
//  deduplicated serial execution, receipt retry, and APNs silent-push wakeup
//  for Loop iOS.
//

import Combine
import Foundation
import HealthKit
import LoopKit
#if SIMULATORS_ENABLED
import MockKit
#endif
import UIKit

struct AiServerLogEntry: Identifiable, Equatable {
    let id = UUID()
    let time: Date
    let level: String
    let message: String
}

/// Serializes polling, command dedupe, and failed-receipt retries so foreground
/// timers, CGM Bluetooth wakes, and APNs silent pushes can never double-deliver.
actor AiServerPollerActor {
    private var executedOrder: [String]
    private var executedSet: Set<String>
    private var inFlight: Set<String> = []
    private var pendingResults: [(String, AiServerCommandResult)] = []
    private var isPolling = false
    private let maxExecuted = 200
    private let persistExecuted: @Sendable ([String]) -> Void

    init(initialExecuted: [String], persistExecuted: @escaping @Sendable ([String]) -> Void) {
        self.executedOrder = initialExecuted
        self.executedSet = Set(initialExecuted)
        self.persistExecuted = persistExecuted
    }

    func reset() {
        executedOrder.removeAll()
        executedSet.removeAll()
        inFlight.removeAll()
        pendingResults.removeAll()
        persistExecuted([])
    }

    func beginPoll() -> Bool {
        guard !isPolling else { return false }
        isPolling = true
        return true
    }

    func endPoll(stillOffered: Set<String>) {
        while executedOrder.count > maxExecuted {
            guard let idx = executedOrder.firstIndex(where: { !stillOffered.contains($0) && !inFlight.contains($0) }) else {
                break
            }
            let removed = executedOrder.remove(at: idx)
            executedSet.remove(removed)
        }
        inFlight.removeAll()
        persistExecuted(executedOrder)
        isPolling = false
    }

    func takePendingResults() -> [(String, AiServerCommandResult)] {
        pendingResults
    }

    func markReceiptSent(commandId: String) {
        pendingResults.removeAll { $0.0 == commandId }
    }

    func queueFailedReceipt(commandId: String, result: AiServerCommandResult) {
        pendingResults.removeAll { $0.0 == commandId }
        pendingResults.append((commandId, result))
    }

    func claimFreshCommands(_ commands: [AiServerCommand]) -> [AiServerCommand] {
        var fresh: [AiServerCommand] = []
        for command in commands {
            guard !executedSet.contains(command.commandId) else { continue }
            executedSet.insert(command.commandId)
            executedOrder.append(command.commandId)
            inFlight.insert(command.commandId)
            fresh.append(command)
            if fresh.count >= maxExecuted { break }
        }
        if !fresh.isEmpty {
            persistExecuted(executedOrder)
        }
        return fresh
    }
}

@MainActor
final class AiServerRelayManager: ObservableObject {
    static let shared = AiServerRelayManager()

    @Published var config: AiServerConfig
    @Published private(set) var isSyncing: Bool = false
    @Published private(set) var lastStatusUploadAt: Date?
    @Published private(set) var lastPollAt: Date?
    @Published private(set) var lastError: String?
    @Published private(set) var lastCommandSummary: String?
    @Published private(set) var apnsTokenHex: String?
    @Published private(set) var recentLogs: [AiServerLogEntry] = []

    private let store: AiServerConfigStore
    private let client: AiServerHTTPClient
    private let poller: AiServerPollerActor
    private weak var deviceDataManager: DeviceDataManager?

    private var foregroundTimer: Timer?
    private var lastStatusAttemptAt: Date = .distantPast
    private var lastProfileDigest: String?
    private var cancellables = Set<AnyCancellable>()
    private let log = DiagnosticLog(category: "AiServerRelayManager")

    init(store: AiServerConfigStore = AiServerConfigStore(), client: AiServerHTTPClient = AiServerHTTPClient()) {
        self.store = store
        self.client = client
        let initialConfig = store.load()
        self.config = initialConfig
        let initialIds = store.loadExecutedIds()
        self.poller = AiServerPollerActor(initialExecuted: initialIds) { ids in
            Task { @MainActor in
                store.saveExecutedIds(ids)
            }
        }
        UIDevice.current.isBatteryMonitoringEnabled = true
    }

    func attach(deviceDataManager: DeviceDataManager) {
        self.deviceDataManager = deviceDataManager
        observeLoopNotifications()
        restartForegroundTimer()
        if config.isReady {
            Task { await syncNow(reason: "launch", forceStatusUpload: true) }
        }
    }

    func updateConfig(_ newConfig: AiServerConfig) {
        let serverOrDeviceChanged =
            newConfig.baseUrl.trimmingCharacters(in: .whitespacesAndNewlines) != config.baseUrl ||
            newConfig.deviceId.trimmingCharacters(in: .whitespacesAndNewlines) != config.deviceId
        config = newConfig
        store.save(newConfig)
        if serverOrDeviceChanged {
            store.lastUploadedApnsToken = nil
            lastProfileDigest = nil
            Task { await poller.reset() }
        }
        restartForegroundTimer()
        if newConfig.isReady {
            Task {
                await uploadApnsTokenIfNeeded()
                await syncNow(reason: "config_updated", forceStatusUpload: true)
            }
        }
    }

    // MARK: - Registration & Connection Test

    func registerDevice() async throws -> AiServerRegistrationResult {
        var updated = config
        if updated.deviceId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            updated.deviceId = store.ensureDeviceId()
        }
        let result = try await client.register(
            baseUrl: updated.baseUrl,
            deviceId: updated.deviceId,
            name: updated.deviceName.isEmpty ? AiServerConfigStore.defaultDeviceName() : updated.deviceName
        )
        updated.apiKey = result.apiKey
        if let aiKey = result.aiKey, !aiKey.isEmpty {
            updated.aiKey = aiKey
        }
        updated.enabled = true
        updateConfig(updated)
        appendLog("OK", "设备已注册: \(result.deviceId)")
        return result
    }

    #if SIMULATORS_ENABLED
    /// 1-tap simulator bootstrap for Loop Virtual: attaches MockPump + MockCGM
    /// and seeds safe default therapy settings if not yet configured.
    func setupVirtualSimulatorDevices() -> String {
        guard let ddm = deviceDataManager, let loopManager = ddm.loopManager else {
            return "Loop 尚未初始化完成"
        }
        var steps: [String] = []
        if ddm.pumpManager == nil {
            ddm.pumpManager = MockPumpManager()
            steps.append("仿真泵")
        }
        if ddm.cgmManager == nil {
            ddm.cgmManager = MockCGMManager()
            steps.append("仿真 CGM")
        }
        loopManager.mutateSettings { settings in
            if settings.basalRateSchedule == nil {
                settings.basalRateSchedule = BasalRateSchedule(
                    dailyItems: [RepeatingScheduleValue(startTime: 0, value: 0.8)]
                )
                steps.append("默认基础率(0.8U/h)")
            }
            if settings.insulinSensitivitySchedule == nil {
                settings.insulinSensitivitySchedule = InsulinSensitivitySchedule(
                    unit: .milligramsPerDeciliter,
                    dailyItems: [RepeatingScheduleValue(startTime: 0, value: 50.0)]
                )
            }
            if settings.carbRatioSchedule == nil {
                settings.carbRatioSchedule = CarbRatioSchedule(
                    unit: .gram(),
                    dailyItems: [RepeatingScheduleValue(startTime: 0, value: 10.0)]
                )
            }
            if settings.glucoseTargetRangeSchedule == nil {
                settings.glucoseTargetRangeSchedule = GlucoseRangeSchedule(
                    unit: .milligramsPerDeciliter,
                    dailyItems: [RepeatingScheduleValue(startTime: 0, value: DoubleRange(minValue: 95, maxValue: 115))]
                )
            }
            if settings.maximumBasalRatePerHour == nil {
                settings.maximumBasalRatePerHour = 5.0
            }
            if settings.maximumBolus == nil {
                settings.maximumBolus = 10.0
            }
            if settings.suspendThreshold == nil {
                settings.suspendThreshold = GlucoseThreshold(unit: .milligramsPerDeciliter, value: 70)
            }
            settings.dosingEnabled = true
        }
        let summary = steps.isEmpty ? "仿真泵、CGM 与治疗参数已就绪（已开启闭环）" : "已自动配置：" + steps.joined(separator: "、")
        appendLog("OK", summary)
        Task { await syncNow(reason: "virtual_setup", forceStatusUpload: true) }
        return summary
    }
    #endif

    // MARK: - Lifecycle & APNs Hooks

    func didBecomeActive() {
        restartForegroundTimer()
        checkSuspendAutoResume()
        guard config.isReady else { return }
        Task {
            await uploadApnsTokenIfNeeded()
            await syncNow(reason: "foreground", forceStatusUpload: true)
        }
    }

    func didEnterBackground() {
        foregroundTimer?.invalidate()
        foregroundTimer = nil
    }

    func didRegisterForRemoteNotifications(deviceToken: Data) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        apnsTokenHex = hex
        log.default("AiServer captured APNs token (len=%{public}d)", hex.count)
        Task { await uploadApnsTokenIfNeeded() }
    }

    /// Handles silent APNs push wakeups (`aps.content-available == 1`).
    /// Returns true if this push was targeted for AI Server polling.
    func handleSilentPush(_ userInfo: [AnyHashable: Any]) async -> Bool {
        let source = userInfo["source"] as? String
        let hasCommandHint = userInfo["ai_server_command"] != nil || source == "aaps_server" || source == "ai_server"
        guard config.isReady else { return hasCommandHint }
        if !hasCommandHint {
            // Even on generic content-available pushes, do a quick poll if enabled,
            // but return false so Loop's native RemoteDataServicesManager also runs.
            await syncNow(reason: "remote_push_piggyback", forceStatusUpload: false)
            return false
        }
        appendLog("PUSH", "收到静默推送唤醒，立即拉取指令")
        await syncNow(reason: "apns_silent_push", forceStatusUpload: true)
        return true
    }

    // MARK: - Core Sync (Status Upload + Command Poll + Execution)

    func syncNow(reason: String, forceStatusUpload: Bool = false) async {
        let snapshotConfig = config
        guard snapshotConfig.isReady else { return }
        checkSuspendAutoResume()

        let bgTaskId = UIApplication.shared.beginBackgroundTask(withName: "AiServerRelaySync-\(reason)")
        defer {
            if bgTaskId != .invalid {
                UIApplication.shared.endBackgroundTask(bgTaskId)
            }
        }

        isSyncing = true
        defer { isSyncing = false }

        // 1. Report status when forced or >= 55s since last report
        let shouldUploadStatus = forceStatusUpload || Date().timeIntervalSince(lastStatusAttemptAt) >= 55
        if shouldUploadStatus {
            lastStatusAttemptAt = Date()
            await uploadStatusOnce(using: snapshotConfig)
            await uploadProfileIfNeeded(using: snapshotConfig, force: false)
        }

        // 2. Poll pending commands & execute serially
        await pollAndExecuteOnce(using: snapshotConfig)
    }

    private func uploadStatusOnce(using cfg: AiServerConfig) async {
        guard let report = await collectStatusReport() else { return }
        do {
            try await client.reportStatus(baseUrl: cfg.baseUrl, deviceId: cfg.deviceId, apiKey: cfg.apiKey, report: report)
            lastStatusUploadAt = Date()
            lastError = nil
        } catch {
            lastError = "状态上报失败: \(error.localizedDescription)"
            appendLog("ERR", lastError!)
        }
    }

    private func pollAndExecuteOnce(using cfg: AiServerConfig) async {
        guard await poller.beginPoll() else { return }
        var offeredIds = Set<String>()
        defer {
            let finalOffered = offeredIds
            Task { await poller.endPoll(stillOffered: finalOffered) }
        }

        // Flush previously failed receipts first without re-executing
        let queuedReceipts = await poller.takePendingResults()
        for (cmdId, result) in queuedReceipts {
            do {
                try await client.reportResult(baseUrl: cfg.baseUrl, commandId: cmdId, apiKey: cfg.apiKey, result: result)
                await poller.markReceiptSent(commandId: cmdId)
            } catch {
                appendLog("WARN", "回执补报失败 (\(cmdId)): \(error.localizedDescription)")
            }
        }

        let commands: [AiServerCommand]
        do {
            commands = try await client.pendingCommands(baseUrl: cfg.baseUrl, deviceId: cfg.deviceId, apiKey: cfg.apiKey)
            lastPollAt = Date()
            lastError = nil
        } catch {
            lastError = "拉取指令失败: \(error.localizedDescription)"
            appendLog("ERR", lastError!)
            return
        }

        offeredIds = Set(commands.map(\.commandId))
        let fresh = await poller.claimFreshCommands(commands)
        guard !fresh.isEmpty else { return }

        var executedAny = false
        for command in fresh {
            executedAny = true
            appendLog("CMD", "执行 \(command.cmd) (\(command.commandId))")
            let parsed = AiServerCommandParser.parse(command.cmd)
            let result = await execute(parsed: parsed, rawCommand: command)
            lastCommandSummary = "\(command.cmd) → \(result.success ? "成功" : "失败"): \(result.message)"
            appendLog(result.success ? "OK" : "ERR", lastCommandSummary!)

            do {
                try await client.reportResult(baseUrl: cfg.baseUrl, commandId: command.commandId, apiKey: cfg.apiKey, result: result)
            } catch {
                appendLog("WARN", "回执上报失败，已入重试队列: \(error.localizedDescription)")
                await poller.queueFailedReceipt(commandId: command.commandId, result: result)
            }
        }

        if executedAny {
            lastStatusAttemptAt = Date()
            await uploadStatusOnce(using: cfg)
        }
    }

    // MARK: - Loop State Collection

    private func collectStatusReport() async -> AiServerStatusReport? {
        guard let ddm = deviceDataManager, let loopManager = ddm.loopManager else { return nil }
        let now = Date()

        let latestGlucose = ddm.glucoseStore.latestGlucose
        let bgMgdl = latestGlucose?.quantity.doubleValue(for: .milligramsPerDeciliter)
        let bgTrend = mapTrend(ddm.cgmManager?.glucoseDisplay?.trendType ?? latestGlucose?.trend)

        let iob: Double = await withCheckedContinuation { cont in
            ddm.doseStore.insulinOnBoard(at: now) { result in
                switch result {
                case .success(let value): cont.resume(returning: value.value)
                case .failure: cont.resume(returning: 0.0)
                }
            }
        }

        let cob: Double = await withCheckedContinuation { cont in
            ddm.carbStore.carbsOnBoard(at: now) { result in
                switch result {
                case .success(let value): cont.resume(returning: value.quantity.doubleValue(for: .gram()))
                case .failure: cont.resume(returning: 0.0)
                }
            }
        }

        let dosingEnabled = loopManager.settings.dosingEnabled
        let loopMode = dosingEnabled ? "closed" : "open"
        let pumpConnected = ddm.pumpManager != nil && !(ddm.pumpManagerStatus?.deliveryIsUncertain ?? false)

        let batteryPct: Int?
        if let pumpCharge = ddm.pumpManagerStatus?.pumpBatteryChargeRemaining {
            batteryPct = Int((pumpCharge * 100.0).rounded())
        } else if UIDevice.current.batteryLevel >= 0 {
            batteryPct = Int((UIDevice.current.batteryLevel * 100.0).rounded())
        } else {
            batteryPct = nil
        }

        return AiServerStatusReport(
            bg: bgMgdl.map { ($0 * 10).rounded() / 10 },
            bgTrend: bgTrend,
            iob: (iob * 100).rounded() / 100,
            cob: (cob * 10).rounded() / 10,
            loopMode: loopMode,
            pumpConnected: pumpConnected,
            battery: batteryPct
        )
    }

    private func mapTrend(_ trend: GlucoseTrend?) -> String? {
        guard let trend else { return nil }
        switch trend {
        case .upUpUp: return "DoubleUp"
        case .upUp: return "SingleUp"
        case .up: return "FortyFiveUp"
        case .flat: return "Flat"
        case .down: return "FortyFiveDown"
        case .downDown: return "SingleDown"
        case .downDownDown: return "DoubleDown"
        }
    }

    // MARK: - Loop Command Execution

    private func execute(parsed: AiServerParsedCommand, rawCommand: AiServerCommand) async -> AiServerCommandResult {
        guard let ddm = deviceDataManager, let loopManager = ddm.loopManager else {
            return AiServerCommandResult(success: false, message: "Loop 尚未初始化完成")
        }

        switch parsed {
        case .unknown(let raw):
            return AiServerCommandResult(success: false, message: "无法解析命令: \(raw)")

        case .bolus(let requestedUnits):
            guard ddm.pumpManager != nil else {
                return AiServerCommandResult(success: false, message: "泵未连接，拒绝执行大剂量")
            }
            let maxBolus = loopManager.settings.maximumBolus ?? requestedUnits
            let applied = min(requestedUnits, maxBolus)
            guard applied > 0 else {
                return AiServerCommandResult(success: false, message: "大剂量被 Loop 最大剂量限制拦截")
            }
            do {
                try await ddm.enactBolus(units: applied, activationType: .manualNoRecommendation)
                let clampNote = applied < requestedUnits
                    ? String(format: "（按 Loop 上限从 %.2fU 调整）", requestedUnits)
                    : ""
                return AiServerCommandResult(success: true, message: String(format: "大剂量 %.2fU 已执行%@", applied, clampNote))
            } catch {
                return AiServerCommandResult(success: false, message: "大剂量执行失败: \(error.localizedDescription)")
            }

        case .carbs(let grams):
            do {
                try await loopManager.deliverCarbs(
                    amountInGrams: Double(grams),
                    absorptionTime: nil,
                    foodType: rawCommand.reason.isEmpty ? "AI Server" : String(rawCommand.reason.prefix(40)),
                    startDate: Date()
                )
                return AiServerCommandResult(success: true, message: "碳水 \(grams)g 已记录")
            } catch {
                return AiServerCommandResult(success: false, message: "碳水记录失败: \(error.localizedDescription)")
            }

        case .tempBasal(let percent, let rate, let minutes):
            guard let pumpManager = ddm.pumpManager else {
                return AiServerCommandResult(success: false, message: "泵未连接，拒绝设置临时基础率")
            }
            let targetRate: Double
            let label: String
            if let percent {
                guard let scheduled = loopManager.settings.basalRateSchedule?.value(at: Date()) else {
                    return AiServerCommandResult(success: false, message: "未配置计划基础率表，无法按百分比计算")
                }
                targetRate = max(0, scheduled * Double(percent) / 100.0)
                label = "\(percent)% (\(String(format: "%.2f", targetRate))U/h)"
            } else if let rate {
                targetRate = max(0, rate)
                label = String(format: "%.2fU/h", targetRate)
            } else {
                return AiServerCommandResult(success: false, message: "无效基础率参数")
            }
            let maxBasal = loopManager.settings.maximumBasalRatePerHour ?? targetRate
            let clamped = min(targetRate, maxBasal)
            let duration = TimeInterval(minutes * 60)
            let error: PumpManagerError? = await withCheckedContinuation { cont in
                pumpManager.enactTempBasal(unitsPerHour: clamped, for: duration) { err in
                    cont.resume(returning: err)
                }
            }
            if let error {
                return AiServerCommandResult(success: false, message: "临时基础率设置失败: \(error.localizedDescription)")
            }
            return AiServerCommandResult(success: true, message: "临时基础率 \(label) \(minutes) 分钟 已设置")

        case .tempBasalStop:
            guard let pumpManager = ddm.pumpManager else {
                return AiServerCommandResult(success: false, message: "泵未连接，无法取消临时基础率")
            }
            let error: PumpManagerError? = await withCheckedContinuation { cont in
                pumpManager.enactTempBasal(unitsPerHour: 0, for: 0) { err in
                    cont.resume(returning: err)
                }
            }
            if let error {
                return AiServerCommandResult(success: false, message: "取消临时基础率失败: \(error.localizedDescription)")
            }
            return AiServerCommandResult(success: true, message: "临时基础率已取消")

        case .extended, .extendedCancel:
            return AiServerCommandResult(success: false, message: "Loop 不支持方波大剂量")

        case .loopMode(let action, let minutes):
            switch action {
            case "ENABLE", "CLOSED":
                store.suspendResumeAt = nil
                loopManager.mutateSettings { $0.dosingEnabled = true }
                return AiServerCommandResult(success: true, message: "Loop 闭环模式已开启")
            case "OPEN", "LGS":
                store.suspendResumeAt = nil
                loopManager.mutateSettings { $0.dosingEnabled = false }
                return AiServerCommandResult(success: true, message: "Loop 已切换为开环模式")
            case "SUSPEND":
                store.suspendResumeAt = Date().addingTimeInterval(TimeInterval(minutes * 60))
                loopManager.mutateSettings { $0.dosingEnabled = false }
                return AiServerCommandResult(success: true, message: "Loop 闭环已暂停 \(minutes) 分钟")
            default:
                return AiServerCommandResult(success: false, message: "未知循环模式: \(action)")
            }

        case .tempTarget(let type):
            if type == "CANCEL" {
                do {
                    try await loopManager.cancelCurrentOverride()
                    return AiServerCommandResult(success: true, message: "临时目标已取消")
                } catch {
                    return AiServerCommandResult(success: false, message: "取消临时目标失败: \(error.localizedDescription)")
                }
            }
            let override: TemporaryScheduleOverride
            switch type {
            case "MEAL":
                let settings: TemporaryScheduleOverrideSettings
                if let preMeal = loopManager.settings.preMealTargetRange {
                    settings = TemporaryScheduleOverrideSettings(targetRange: preMeal)
                } else {
                    settings = TemporaryScheduleOverrideSettings(unit: .milligramsPerDeciliter, targetRange: DoubleRange(minValue: 80, maxValue: 90))
                }
                override = TemporaryScheduleOverride(
                    context: .preMeal,
                    settings: settings,
                    startDate: Date(),
                    duration: .finite(.minutes(60)),
                    enactTrigger: .remote("AiServer"),
                    syncIdentifier: UUID()
                )
            case "ACTIVITY":
                let range = DoubleRange(minValue: 140, maxValue: 160)
                override = TemporaryScheduleOverride(
                    context: .custom,
                    settings: TemporaryScheduleOverrideSettings(unit: .milligramsPerDeciliter, targetRange: range),
                    startDate: Date(),
                    duration: .finite(.minutes(60)),
                    enactTrigger: .remote("AiServer"),
                    syncIdentifier: UUID()
                )
            case "HYPO":
                let range = DoubleRange(minValue: 130, maxValue: 150)
                override = TemporaryScheduleOverride(
                    context: .custom,
                    settings: TemporaryScheduleOverrideSettings(unit: .milligramsPerDeciliter, targetRange: range),
                    startDate: Date(),
                    duration: .finite(.minutes(60)),
                    enactTrigger: .remote("AiServer"),
                    syncIdentifier: UUID()
                )
            default:
                return AiServerCommandResult(success: false, message: "未知临时目标类型: \(type)")
            }
            await loopManager.enactOverride(override)
            return AiServerCommandResult(success: true, message: "临时目标已设为 \(type)")

        case .statusQuery:
            guard let report = await collectStatusReport() else {
                return AiServerCommandResult(success: false, message: "无法采集状态")
            }
            let bgText = report.bg.map { String(format: "%.0f", $0) } ?? "N/A"
            return AiServerCommandResult(
                success: true,
                message: String(format: "BG=%@ mg/dL, IOB=%.2fU, COB=%.0fg, loop=%@, trend=%@", bgText, report.iob, report.cob, report.loopMode, report.bgTrend ?? "-")
            )

        case .profileSync:
            let ok = await uploadProfileIfNeeded(using: config, force: true)
            return ok
                ? AiServerCommandResult(success: true, message: "治疗配置文件已同步至中转站")
                : AiServerCommandResult(success: false, message: "治疗配置文件同步失败")

        case .profileUpdate(let patch):
            return await applyProfileUpdate(patch)
        }
    }

    // MARK: - Profile Snapshot & Update

    private func formatHHMM(seconds: TimeInterval) -> String {
        let totalMinutes = max(0, min(23 * 60 + 59, Int((seconds / 60.0).rounded())))
        let hh = totalMinutes / 60
        let mm = totalMinutes % 60
        return String(format: "%02d:%02d", hh, mm)
    }

    private func parseHHMM(_ raw: String) -> TimeInterval? {
        let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":")
        guard parts.count == 2,
              let hh = Int(parts[0]), (0...23).contains(hh),
              let mm = Int(parts[1]), (0...59).contains(mm) else {
            return nil
        }
        return TimeInterval((hh * 60 + mm) * 60)
    }

    private func round3(_ value: Double) -> Double {
        (value * 1000.0).rounded() / 1000.0
    }

    private func collectProfileReport() -> AiServerProfileReport? {
        guard let ddm = deviceDataManager, let loopManager = ddm.loopManager else { return nil }
        let settings = loopManager.settings
        let tz = settings.basalRateSchedule?.timeZone.identifier
            ?? settings.glucoseTargetRangeSchedule?.timeZone.identifier
            ?? TimeZone.current.identifier
        let displayUnit = ddm.displayGlucosePreference.unit == .millimolesPerLiter ? "mmol/L" : "mg/dL"

        let basal: [AiServerTimeValue] = (settings.basalRateSchedule?.items ?? []).map {
            AiServerTimeValue(time: formatHHMM(seconds: $0.startTime), value: round3($0.value))
        }
        let isf: [AiServerTimeValue] = {
            guard let sched = settings.insulinSensitivitySchedule else { return [] }
            return sched.items.map {
                let mgdl = HKQuantity(unit: sched.unit, doubleValue: $0.value).doubleValue(for: .milligramsPerDeciliter)
                return AiServerTimeValue(time: formatHHMM(seconds: $0.startTime), value: round3(mgdl))
            }
        }()
        let ic: [AiServerTimeValue] = (settings.carbRatioSchedule?.items ?? []).map {
            AiServerTimeValue(time: formatHHMM(seconds: $0.startTime), value: round3($0.value))
        }
        let targetLow: [AiServerTimeValue] = {
            guard let sched = settings.glucoseTargetRangeSchedule else { return [] }
            return sched.items.map {
                let mgdl = HKQuantity(unit: sched.unit, doubleValue: $0.value.minValue).doubleValue(for: .milligramsPerDeciliter)
                return AiServerTimeValue(time: formatHHMM(seconds: $0.startTime), value: round3(mgdl))
            }
        }()
        let targetHigh: [AiServerTimeValue] = {
            guard let sched = settings.glucoseTargetRangeSchedule else { return [] }
            return sched.items.map {
                let mgdl = HKQuantity(unit: sched.unit, doubleValue: $0.value.maxValue).doubleValue(for: .milligramsPerDeciliter)
                return AiServerTimeValue(time: formatHHMM(seconds: $0.startTime), value: round3(mgdl))
            }
        }()

        let modelPreset = settings.defaultRapidActingModel
        let diaHours = modelPreset.map { round3($0.actionDuration / 3600.0) }
        let suspendMgdl = settings.suspendThreshold?.quantity.doubleValue(for: .milligramsPerDeciliter)

        return AiServerProfileReport(
            platform: "loop",
            profileName: Bundle.main.infoDictionary?["CFBundleDisplayName"] as? String ?? "Loop",
            timezone: tz,
            units: "mg/dL",
            displayUnits: displayUnit,
            dia: diaHours,
            insulinModel: modelPreset?.rawValue,
            maxBolus: settings.maximumBolus.map(round3),
            maxBasal: settings.maximumBasalRatePerHour.map(round3),
            suspendThreshold: suspendMgdl.map(round3),
            basal: basal,
            isf: isf,
            ic: ic,
            targetLow: targetLow,
            targetHigh: targetHigh
        )
    }

    @discardableResult
    private func uploadProfileIfNeeded(using cfg: AiServerConfig, force: Bool) async -> Bool {
        guard cfg.isReady, let report = collectProfileReport() else { return false }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let digest = (try? encoder.encode(report)).map { String(decoding: $0, as: UTF8.self) }
        if !force, let digest, digest == lastProfileDigest {
            return true
        }
        do {
            try await client.reportProfile(baseUrl: cfg.baseUrl, deviceId: cfg.deviceId, apiKey: cfg.apiKey, report: report)
            lastProfileDigest = digest
            if force {
                appendLog("OK", "已上报治疗配置文件 (Loop)")
            }
            return true
        } catch {
            appendLog("WARN", "配置文件上报失败: \(error.localizedDescription)")
            return false
        }
    }

    private func buildScheduleItems(
        _ entries: [AiServerTimeValue],
        fieldName: String,
        minVal: Double,
        maxVal: Double
    ) -> Result<[RepeatingScheduleValue<Double>], AiServerError> {
        guard !entries.isEmpty else {
            return .failure(.invalidResponse("\(fieldName) 不能为空"))
        }
        var items: [RepeatingScheduleValue<Double>] = []
        var prev: TimeInterval = -1
        for (idx, entry) in entries.enumerated() {
            guard let secs = parseHHMM(entry.time) else {
                return .failure(.invalidResponse("\(fieldName) 无效时间: \(entry.time)"))
            }
            if idx == 0 && secs != 0 {
                return .failure(.invalidResponse("\(fieldName) 第一段必须从 00:00 开始"))
            }
            if secs <= prev {
                return .failure(.invalidResponse("\(fieldName) 时间段必须严格递增: \(entry.time)"))
            }
            guard entry.value.isFinite, entry.value >= minVal, entry.value <= maxVal else {
                return .failure(.invalidResponse("\(fieldName)[\(entry.time)]=\(entry.value) 超出安全范围 [\(minVal), \(maxVal)]"))
            }
            prev = secs
            items.append(RepeatingScheduleValue(startTime: secs, value: entry.value))
        }
        return .success(items)
    }

    private func valueAt(_ items: [RepeatingScheduleValue<Double>], time: TimeInterval) -> Double {
        var chosen = items.first?.value ?? 0
        for item in items {
            if item.startTime <= time {
                chosen = item.value
            } else {
                break
            }
        }
        return chosen
    }

    private func applyProfileUpdate(_ patch: AiServerProfilePatch) async -> AiServerCommandResult {
        guard let ddm = deviceDataManager, let loopManager = ddm.loopManager else {
            return AiServerCommandResult(success: false, message: "Loop 尚未初始化完成")
        }
        let current = loopManager.settings
        let tz = current.basalRateSchedule?.timeZone ?? TimeZone.current

        var newBasalItems: [RepeatingScheduleValue<Double>]?
        var newBasalSchedule: BasalRateSchedule?
        var newIsfSchedule: InsulinSensitivitySchedule?
        var newIcSchedule: CarbRatioSchedule?
        var newTargetSchedule: GlucoseRangeSchedule?
        var newModelPreset: ExponentialInsulinModelPreset?
        var newMaxBolus: Double?
        var newMaxBasal: Double?
        var newSuspend: GlucoseThreshold?
        var changedFields: [String] = []
        var notes: [String] = []

        if let basal = patch.basal {
            switch buildScheduleItems(basal, fieldName: "basal", minVal: 0.0, maxVal: 15.0) {
            case .failure(let err): return AiServerCommandResult(success: false, message: err.localizedDescription)
            case .success(let items):
                guard let sched = BasalRateSchedule(dailyItems: items, timeZone: tz) else {
                    return AiServerCommandResult(success: false, message: "无法构建基础率表")
                }
                newBasalItems = items
                newBasalSchedule = sched
                changedFields.append("basal")
            }
        }

        if let isf = patch.isf {
            switch buildScheduleItems(isf, fieldName: "isf", minVal: 5.0, maxVal: 400.0) {
            case .failure(let err): return AiServerCommandResult(success: false, message: err.localizedDescription)
            case .success(let items):
                guard let sched = InsulinSensitivitySchedule(unit: .milligramsPerDeciliter, dailyItems: items, timeZone: tz) else {
                    return AiServerCommandResult(success: false, message: "无法构建 ISF 表")
                }
                newIsfSchedule = sched
                changedFields.append("isf")
            }
        }

        if let ic = patch.ic {
            switch buildScheduleItems(ic, fieldName: "ic", minVal: 1.0, maxVal: 150.0) {
            case .failure(let err): return AiServerCommandResult(success: false, message: err.localizedDescription)
            case .success(let items):
                guard let sched = CarbRatioSchedule(unit: .gram(), dailyItems: items, timeZone: tz) else {
                    return AiServerCommandResult(success: false, message: "无法构建 IC 表")
                }
                newIcSchedule = sched
                changedFields.append("ic")
            }
        }

        if patch.targetLow != nil || patch.targetHigh != nil {
            let existingLow: [RepeatingScheduleValue<Double>]
            let existingHigh: [RepeatingScheduleValue<Double>]
            if let sched = current.glucoseTargetRangeSchedule {
                existingLow = sched.items.map {
                    RepeatingScheduleValue(startTime: $0.startTime, value: HKQuantity(unit: sched.unit, doubleValue: $0.value.minValue).doubleValue(for: .milligramsPerDeciliter))
                }
                existingHigh = sched.items.map {
                    RepeatingScheduleValue(startTime: $0.startTime, value: HKQuantity(unit: sched.unit, doubleValue: $0.value.maxValue).doubleValue(for: .milligramsPerDeciliter))
                }
            } else {
                existingLow = []
                existingHigh = []
            }

            let mergedLow: [RepeatingScheduleValue<Double>]
            if let tl = patch.targetLow {
                switch buildScheduleItems(tl, fieldName: "target_low", minVal: 65.0, maxVal: 250.0) {
                case .failure(let err): return AiServerCommandResult(success: false, message: err.localizedDescription)
                case .success(let items): mergedLow = items
                }
            } else {
                mergedLow = existingLow
            }

            let mergedHigh: [RepeatingScheduleValue<Double>]
            if let th = patch.targetHigh {
                switch buildScheduleItems(th, fieldName: "target_high", minVal: 70.0, maxVal: 300.0) {
                case .failure(let err): return AiServerCommandResult(success: false, message: err.localizedDescription)
                case .success(let items): mergedHigh = items
                }
            } else {
                mergedHigh = existingHigh
            }

            guard !mergedLow.isEmpty, !mergedHigh.isEmpty else {
                return AiServerCommandResult(success: false, message: "缺少现有目标血糖区间，请同时提供 target_low 与 target_high")
            }

            let breakpoints = Array(Set(mergedLow.map(\.startTime) + mergedHigh.map(\.startTime))).sorted()
            var rangeItems: [RepeatingScheduleValue<DoubleRange>] = []
            for bp in breakpoints {
                let lo = valueAt(mergedLow, time: bp)
                let hi = valueAt(mergedHigh, time: bp)
                if lo > hi {
                    return AiServerCommandResult(success: false, message: "目标下限(\(lo))高于上限(\(hi))（时段 \(formatHHMM(seconds: bp))）")
                }
                rangeItems.append(RepeatingScheduleValue(startTime: bp, value: DoubleRange(minValue: lo, maxValue: hi)))
            }
            guard let sched = GlucoseRangeSchedule(unit: .milligramsPerDeciliter, dailyItems: rangeItems, timeZone: tz) else {
                return AiServerCommandResult(success: false, message: "无法构建目标血糖范围表")
            }
            newTargetSchedule = sched
            if patch.targetLow != nil { changedFields.append("target_low") }
            if patch.targetHigh != nil { changedFields.append("target_high") }
        }

        if let modelRaw = patch.insulinModel {
            guard let preset = ExponentialInsulinModelPreset(rawValue: modelRaw) else {
                return AiServerCommandResult(success: false, message: "不支持的胰岛素模型: \(modelRaw)")
            }
            newModelPreset = preset
            changedFields.append("insulin_model")
        } else if patch.dia != nil {
            notes.append("Loop 使用预设胰岛素模型，不支持直接修改连续 DIA，已忽略 dia")
        }

        if let mb = patch.maxBolus {
            guard mb.isFinite, mb >= 0.1, mb <= 30.0 else {
                return AiServerCommandResult(success: false, message: "max_bolus 超出范围 [0.1, 30.0]")
            }
            newMaxBolus = mb
            changedFields.append("max_bolus")
        }

        if let mba = patch.maxBasal {
            guard mba.isFinite, mba >= 0.1, mba <= 15.0 else {
                return AiServerCommandResult(success: false, message: "max_basal 超出范围 [0.1, 15.0]")
            }
            newMaxBasal = mba
            changedFields.append("max_basal")
        }

        if let susp = patch.suspendThreshold {
            guard susp.isFinite, susp >= 55.0, susp <= 150.0 else {
                return AiServerCommandResult(success: false, message: "suspend_threshold 超出范围 [55, 150]")
            }
            newSuspend = GlucoseThreshold(unit: .milligramsPerDeciliter, value: susp)
            changedFields.append("suspend_threshold")
        }

        if changedFields.isEmpty {
            let noteStr = notes.isEmpty ? "未包含 Loop 可修改字段" : notes.joined(separator: "；")
            return AiServerCommandResult(success: false, message: noteStr)
        }

        // Sync basal schedule to pump first if pump is attached
        if let basalItems = newBasalItems, let pumpManager = ddm.pumpManager {
            let syncResult: Result<BasalRateSchedule, Error> = await withCheckedContinuation { cont in
                pumpManager.syncBasalRateSchedule(items: basalItems) { res in
                    cont.resume(returning: res)
                }
            }
            switch syncResult {
            case .success(let syncedSchedule):
                newBasalSchedule = syncedSchedule
            case .failure(let error):
                return AiServerCommandResult(success: false, message: "同步基础率到泵失败: \(error.localizedDescription)")
            }
        }

        // Sync delivery limits to pump if changed
        if newMaxBasal != nil || newMaxBolus != nil {
            let effectiveMaxBasal = newMaxBasal ?? current.maximumBasalRatePerHour
            let effectiveMaxBolus = newMaxBolus ?? current.maximumBolus
            let limits = DeliveryLimits(
                maximumBasalRate: effectiveMaxBasal.map { HKQuantity(unit: .internationalUnitsPerHour, doubleValue: $0) },
                maximumBolus: effectiveMaxBolus.map { HKQuantity(unit: .internationalUnit(), doubleValue: $0) }
            )
            let limitResult: Result<DeliveryLimits, Error> = await withCheckedContinuation { cont in
                ddm.syncDeliveryLimits(deliveryLimits: limits) { res in
                    cont.resume(returning: res)
                }
            }
            if case .failure(let error) = limitResult {
                return AiServerCommandResult(success: false, message: "同步剂量上限到泵失败: \(error.localizedDescription)")
            }
        }

        // Persist updated settings atomically into LoopDataManager
        loopManager.mutateSettings { settings in
            if let s = newBasalSchedule { settings.basalRateSchedule = s }
            if let s = newIsfSchedule { settings.insulinSensitivitySchedule = s }
            if let s = newIcSchedule { settings.carbRatioSchedule = s }
            if let s = newTargetSchedule { settings.glucoseTargetRangeSchedule = s }
            if let m = newModelPreset { settings.defaultRapidActingModel = m }
            if let v = newMaxBolus { settings.maximumBolus = v }
            if let v = newMaxBasal { settings.maximumBasalRatePerHour = v }
            if let s = newSuspend { settings.suspendThreshold = s }
        }

        await uploadProfileIfNeeded(using: config, force: true)
        let suffix = notes.isEmpty ? "" : "（\(notes.joined(separator: "；"))）"
        return AiServerCommandResult(
            success: true,
            message: "配置文件已更新：\(changedFields.joined(separator: ", "))\(suffix)"
        )
    }

    // MARK: - Internal Scheduling & Notifications

    private func observeLoopNotifications() {
        cancellables.removeAll()
        let center = NotificationCenter.default
        Publishers.Merge(
            center.publisher(for: .LoopCompleted),
            center.publisher(for: .LoopDataUpdated)
        )
        .debounce(for: .seconds(2), scheduler: RunLoop.main)
        .sink { [weak self] _ in
            guard let self, self.config.isReady else { return }
            Task { await self.syncNow(reason: "loop_update", forceStatusUpload: true) }
        }
        .store(in: &cancellables)
    }

    private func restartForegroundTimer() {
        foregroundTimer?.invalidate()
        foregroundTimer = nil
        guard config.isReady else { return }
        let interval = TimeInterval(max(5, config.pollIntervalSeconds))
        foregroundTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.syncNow(reason: "timer", forceStatusUpload: false)
            }
        }
    }

    private func checkSuspendAutoResume() {
        guard let resumeAt = store.suspendResumeAt, Date() >= resumeAt else { return }
        store.suspendResumeAt = nil
        deviceDataManager?.loopManager?.mutateSettings { $0.dosingEnabled = true }
        appendLog("OK", "Loop 暂停到期，已自动恢复闭环")
    }

    private func uploadApnsTokenIfNeeded() async {
        guard config.isReady, let token = apnsTokenHex, !token.isEmpty else { return }
        if store.lastUploadedApnsToken == token { return }
        #if DEBUG
        let sandbox = true
        #else
        let sandbox = false
        #endif
        let bundleId = Bundle.main.bundleIdentifier ?? "com.loopkit.Loop"
        do {
            try await client.registerPushToken(
                baseUrl: config.baseUrl,
                deviceId: config.deviceId,
                apiKey: config.apiKey,
                apnsToken: token,
                sandbox: sandbox,
                bundleId: bundleId
            )
            store.lastUploadedApnsToken = token
            appendLog("OK", "已同步 APNs 推送令牌")
        } catch {
            appendLog("WARN", "APNs 令牌上传失败: \(error.localizedDescription)")
        }
    }

    private func appendLog(_ level: String, _ message: String) {
        log.default("[%{public}@] %{public}@", level, message)
        recentLogs.insert(AiServerLogEntry(time: Date(), level: level, message: message), at: 0)
        if recentLogs.count > 20 {
            recentLogs = Array(recentLogs.prefix(20))
        }
    }
}
