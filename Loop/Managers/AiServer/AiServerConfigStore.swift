//
//  AiServerConfigStore.swift
//  Loop
//
//  Persists AI Server relay configuration, Keychain credentials (accessible after
//  first unlock for background wakes), and executed command IDs to prevent
//  duplicate insulin delivery across app restarts.
//

import Foundation
import Security
import UIKit

struct AiServerConfig: Equatable {
    var enabled: Bool
    var baseUrl: String
    var deviceId: String
    var deviceName: String
    var apiKey: String
    var aiKey: String
    var pollIntervalSeconds: Int

    var isReady: Bool {
        enabled &&
        !baseUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !deviceId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

final class AiServerConfigStore {
    static let defaultServerUrl = "https://diabagent.xiaoaojianghu.fun/aapsserver"

    private enum DefaultsKey {
        static let enabled = "aiServer.enabled"
        static let baseUrl = "aiServer.baseUrl"
        static let deviceId = "aiServer.deviceId"
        static let deviceName = "aiServer.deviceName"
        static let pollInterval = "aiServer.pollIntervalSeconds"
        static let executedIds = "aiServer.executedCommandIds"
        static let suspendResumeAt = "aiServer.suspendResumeAt"
        static let lastApnsToken = "aiServer.lastApnsToken"
    }

    private enum KeychainAccount {
        static let service = "com.sweetagent.loop.aiserver"
        static let apiKey = "device-api-key"
        static let aiKey = "device-ai-key"
    }

    private let defaults: UserDefaults
    private let maxExecutedIds = 200

    init(defaults: UserDefaults = UserDefaults.appGroup ?? .standard) {
        self.defaults = defaults
    }

    func load() -> AiServerConfig {
        let storedUrl = defaults.string(forKey: DefaultsKey.baseUrl)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let storedDeviceId = defaults.string(forKey: DefaultsKey.deviceId)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let storedName = defaults.string(forKey: DefaultsKey.deviceName)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let poll = defaults.integer(forKey: DefaultsKey.pollInterval)
        return AiServerConfig(
            enabled: defaults.bool(forKey: DefaultsKey.enabled),
            baseUrl: (storedUrl?.isEmpty == false) ? storedUrl! : Self.defaultServerUrl,
            deviceId: storedDeviceId ?? "",
            deviceName: (storedName?.isEmpty == false) ? storedName! : Self.defaultDeviceName(),
            apiKey: readKeychain(account: KeychainAccount.apiKey) ?? "",
            aiKey: readKeychain(account: KeychainAccount.aiKey) ?? "",
            pollIntervalSeconds: (5...300).contains(poll) ? poll : 15
        )
    }

    func save(_ config: AiServerConfig) {
        defaults.set(config.enabled, forKey: DefaultsKey.enabled)
        defaults.set(config.baseUrl.trimmingCharacters(in: .whitespacesAndNewlines), forKey: DefaultsKey.baseUrl)
        defaults.set(config.deviceId.trimmingCharacters(in: .whitespacesAndNewlines), forKey: DefaultsKey.deviceId)
        defaults.set(config.deviceName.trimmingCharacters(in: .whitespacesAndNewlines), forKey: DefaultsKey.deviceName)
        defaults.set(max(5, min(300, config.pollIntervalSeconds)), forKey: DefaultsKey.pollInterval)
        writeKeychain(value: config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines), account: KeychainAccount.apiKey)
        writeKeychain(value: config.aiKey.trimmingCharacters(in: .whitespacesAndNewlines), account: KeychainAccount.aiKey)
    }

    func ensureDeviceId() -> String {
        let existing = defaults.string(forKey: DefaultsKey.deviceId)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !existing.isEmpty { return existing }
        let generated = Self.generateDeviceId()
        defaults.set(generated, forKey: DefaultsKey.deviceId)
        return generated
    }

    // MARK: - Persisted Executed Command IDs (crash-safe dedupe)

    func loadExecutedIds() -> [String] {
        defaults.stringArray(forKey: DefaultsKey.executedIds) ?? []
    }

    func saveExecutedIds(_ ids: [String]) {
        let trimmed = ids.count > maxExecutedIds ? Array(ids.suffix(maxExecutedIds)) : ids
        defaults.set(trimmed, forKey: DefaultsKey.executedIds)
    }

    func clearExecutedIds() {
        defaults.removeObject(forKey: DefaultsKey.executedIds)
    }

    // MARK: - Loop Suspend Auto-Resume Timestamp

    var suspendResumeAt: Date? {
        get {
            let ts = defaults.double(forKey: DefaultsKey.suspendResumeAt)
            return ts > 0 ? Date(timeIntervalSince1970: ts) : nil
        }
        set {
            if let newValue {
                defaults.set(newValue.timeIntervalSince1970, forKey: DefaultsKey.suspendResumeAt)
            } else {
                defaults.removeObject(forKey: DefaultsKey.suspendResumeAt)
            }
        }
    }

    var lastUploadedApnsToken: String? {
        get { defaults.string(forKey: DefaultsKey.lastApnsToken) }
        set { defaults.set(newValue, forKey: DefaultsKey.lastApnsToken) }
    }

    // MARK: - Helpers

    static func defaultDeviceName() -> String {
        "Loop iOS (\(UIDevice.current.name))"
    }

    static func generateDeviceId() -> String {
        let chars = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        let head = (UIDevice.current.identifierForVendor?.uuidString ?? UUID().uuidString)
            .lowercased()
            .filter { chars.contains($0) }
        let part1 = head.count >= 8 ? String(head.prefix(8)) : randomPart(length: 8, from: chars)
        let part2 = randomPart(length: 8, from: chars)
        return "loop_\(part1)_\(part2)"
    }

    private static func randomPart(length: Int, from chars: [Character]) -> String {
        String((0..<length).map { _ in chars.randomElement()! })
    }

    private func readKeychain(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: KeychainAccount.service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func writeKeychain(value: String, account: String) {
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: KeychainAccount.service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(baseQuery as CFDictionary)
        guard !value.isEmpty, let data = value.data(using: .utf8) else { return }
        var addQuery = baseQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(addQuery as CFDictionary, nil)
    }
}
