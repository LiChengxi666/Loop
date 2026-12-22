//
//  AiServerSettingsView.swift
//  Loop
//
//  Settings UI for connecting Loop iOS to Sweet Agent / AAPS-SERVER relay.
//

import SwiftUI
import UIKit

struct AiServerSettingsView: View {
    @ObservedObject var manager: AiServerRelayManager

    @State private var enabled: Bool = false
    @State private var baseUrl: String = ""
    @State private var deviceId: String = ""
    @State private var deviceName: String = ""
    @State private var apiKey: String = ""
    @State private var aiKey: String = ""
    @State private var pollInterval: Int = 15
    @State private var statusBanner: String?
    @State private var isWorking: Bool = false

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        Form {
            Section(header: Text("联动开关"), footer: Text("开启后，Loop 会在前台按设定间隔轮询、后台随 CGM 蓝牙更新及静默推送自动上报血糖/IOB/COB 并执行中转站下发的治疗指令。")) {
                Toggle("启用 AI 中转站联动", isOn: $enabled)
                Stepper("前台轮询间隔：\(pollInterval) 秒", value: $pollInterval, in: 5...120, step: 5)
            }

            Section(header: Text("服务器与设备凭证")) {
                TextField("中转站地址 (https://...)", text: $baseUrl)
                    .keyboardType(.URL)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)

                TextField("设备 ID (留空则注册时自动生成)", text: $deviceId)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)

                TextField("设备名称", text: $deviceName)

                SecureField("API Key (设备端密钥，注册后自动填入)", text: $apiKey)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)

                if !aiKey.isEmpty {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("AI Key（填到控制台工作区）")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            Text(aiKey)
                                .font(.system(.caption, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer()
                        Button("复制") {
                            UIPasteboard.general.string = aiKey
                            statusBanner = "已复制 AI Key"
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }

            Section(header: Text("操作")) {
                #if SIMULATORS_ENABLED
                Button(action: {
                    statusBanner = manager.setupVirtualSimulatorDevices()
                }) {
                    Text("一键启用仿真泵 + 仿真 CGM（测试专用）")
                        .frame(maxWidth: .infinity, alignment: .center)
                }
                .disabled(isWorking)
                #endif

                Button(action: saveSettings) {
                    Text("保存配置")
                        .frame(maxWidth: .infinity, alignment: .center)
                }

                Button(action: registerDevice) {
                    HStack {
                        Spacer()
                        if isWorking { ProgressView().padding(.trailing, 6) }
                        Text("一键注册设备并获取密钥")
                        Spacer()
                    }
                }
                .disabled(isWorking || baseUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Button(action: syncImmediately) {
                    Text("立即上报状态并拉取指令")
                        .frame(maxWidth: .infinity, alignment: .center)
                }
                .disabled(isWorking || !manager.config.isReady)
            }

            if let statusBanner {
                Section {
                    Text(statusBanner)
                        .font(.footnote)
                        .foregroundColor(.accentColor)
                }
            }

            Section(header: Text("运行状态")) {
                row("连接状态", manager.config.isReady ? "已就绪" : "未配置")
                row("最近上报", manager.lastStatusUploadAt.map { Self.timeFormatter.string(from: $0) } ?? "尚未上报")
                row("最近轮询", manager.lastPollAt.map { Self.timeFormatter.string(from: $0) } ?? "尚未轮询")
                row("APNs 令牌", manager.apnsTokenHex != nil ? "已获取（支持静默唤醒）" : "未获取（模拟器或未开启推送）")
                if let lastCmd = manager.lastCommandSummary {
                    row("最近指令", lastCmd)
                }
                if let err = manager.lastError {
                    Text(err)
                        .font(.footnote)
                        .foregroundColor(.red)
                }
            }

            if !manager.recentLogs.isEmpty {
                Section(header: Text("最近日志")) {
                    ForEach(manager.recentLogs) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text("[\(entry.level)]")
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundColor(entry.level == "ERR" ? .red : .secondary)
                                Text(Self.timeFormatter.string(from: entry.time))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Text(entry.message)
                                .font(.footnote)
                        }
                    }
                }
            }
        }
        .navigationTitle("AI 中转站")
        .onAppear(perform: loadFromManager)
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }

    private func loadFromManager() {
        let cfg = manager.config
        enabled = cfg.enabled
        baseUrl = cfg.baseUrl
        deviceId = cfg.deviceId
        deviceName = cfg.deviceName
        apiKey = cfg.apiKey
        aiKey = cfg.aiKey
        pollInterval = cfg.pollIntervalSeconds
    }

    private func buildConfig() -> AiServerConfig {
        AiServerConfig(
            enabled: enabled,
            baseUrl: baseUrl,
            deviceId: deviceId,
            deviceName: deviceName,
            apiKey: apiKey,
            aiKey: aiKey,
            pollIntervalSeconds: pollInterval
        )
    }

    private func saveSettings() {
        let cfg = buildConfig()
        manager.updateConfig(cfg)
        loadFromManager()
        statusBanner = "配置已保存"
    }

    private func registerDevice() {
        manager.updateConfig(buildConfig())
        isWorking = true
        statusBanner = nil
        Task {
            defer { isWorking = false }
            do {
                let res = try await manager.registerDevice()
                loadFromManager()
                statusBanner = "注册成功！Device ID: \(res.deviceId)"
            } catch {
                statusBanner = "注册失败: \(error.localizedDescription)"
            }
        }
    }

    private func syncImmediately() {
        manager.updateConfig(buildConfig())
        isWorking = true
        statusBanner = nil
        Task {
            defer { isWorking = false }
            await manager.syncNow(reason: "manual_button", forceStatusUpload: true)
            statusBanner = manager.lastError ?? "已完成状态上报与指令检查"
        }
    }
}
