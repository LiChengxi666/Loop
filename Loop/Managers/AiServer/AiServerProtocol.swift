//
//  AiServerProtocol.swift
//  Loop
//
//  Wire-compatible protocol & HTTP client for AAPS-SERVER (Sweet Agent Relay).
//  Mirrors AndroidAPS `plugins/aiserver`:
//    POST /api/v1/device/register
//    POST /api/v1/device/{device_id}/status
//    GET  /api/v1/device/{device_id}/commands/pending
//    POST /api/v1/commands/{command_id}/result
//    POST /api/v1/device/{device_id}/profile      (therapy profile snapshot)
//    POST /api/v1/device/{device_id}/push-token   (optional APNs silent wake)
//

import Foundation

// MARK: - Wire Models

struct AiServerStatusReport: Encodable {
    let bg: Double?
    let bgTrend: String?
    let iob: Double
    let cob: Double
    let loopMode: String
    let pumpConnected: Bool
    let battery: Int?

    enum CodingKeys: String, CodingKey {
        case bg
        case bgTrend = "bg_trend"
        case iob
        case cob
        case loopMode = "loop_mode"
        case pumpConnected = "pump_connected"
        case battery
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if let bg { try container.encode(bg, forKey: .bg) }
        if let bgTrend { try container.encode(bgTrend, forKey: .bgTrend) }
        try container.encode(iob, forKey: .iob)
        try container.encode(cob, forKey: .cob)
        try container.encode(loopMode, forKey: .loopMode)
        try container.encode(pumpConnected, forKey: .pumpConnected)
        if let battery { try container.encode(battery, forKey: .battery) }
    }
}

struct AiServerCommand: Equatable, Sendable {
    let commandId: String
    let cmd: String
    let reason: String
    let confidence: Double
}

struct AiServerCommandResult: Equatable, Sendable {
    let success: Bool
    let message: String
}

struct AiServerRegistrationResult: Equatable, Sendable {
    let deviceId: String
    let apiKey: String
    let aiKey: String?
}

struct AiServerTimeValue: Codable, Equatable, Sendable {
    let time: String
    let value: Double
}

struct AiServerProfileReport: Encodable {
    let platform: String
    let profileName: String
    let timezone: String
    let units: String
    let displayUnits: String?
    let dia: Double?
    let insulinModel: String?
    let maxBolus: Double?
    let maxBasal: Double?
    let suspendThreshold: Double?
    let basal: [AiServerTimeValue]
    let isf: [AiServerTimeValue]
    let ic: [AiServerTimeValue]
    let targetLow: [AiServerTimeValue]
    let targetHigh: [AiServerTimeValue]

    enum CodingKeys: String, CodingKey {
        case platform
        case profileName = "profile_name"
        case timezone
        case units
        case displayUnits = "display_units"
        case dia
        case insulinModel = "insulin_model"
        case maxBolus = "max_bolus"
        case maxBasal = "max_basal"
        case suspendThreshold = "suspend_threshold"
        case basal
        case isf
        case ic
        case targetLow = "target_low"
        case targetHigh = "target_high"
    }
}

struct AiServerProfilePatch: Decodable, Equatable, Sendable {
    let profileName: String?
    let dia: Double?
    let insulinModel: String?
    let maxBolus: Double?
    let maxBasal: Double?
    let suspendThreshold: Double?
    let basal: [AiServerTimeValue]?
    let isf: [AiServerTimeValue]?
    let ic: [AiServerTimeValue]?
    let targetLow: [AiServerTimeValue]?
    let targetHigh: [AiServerTimeValue]?

    enum CodingKeys: String, CodingKey {
        case profileName = "profile_name"
        case dia
        case insulinModel = "insulin_model"
        case maxBolus = "max_bolus"
        case maxBasal = "max_basal"
        case suspendThreshold = "suspend_threshold"
        case basal
        case isf
        case ic
        case targetLow = "target_low"
        case targetHigh = "target_high"
    }
}

// MARK: - Command Parser (1:1 port of AiServerCommandParser.kt)

enum AiServerParsedCommand: Equatable, Sendable {
    case bolus(units: Double)
    case carbs(grams: Int)
    case tempBasal(percent: Int?, rate: Double?, minutes: Int)
    case tempBasalStop
    case extended(units: Double, minutes: Int)
    case extendedCancel
    case loopMode(action: String, minutes: Int)
    case tempTarget(type: String)
    case statusQuery
    case profileSync
    case profileUpdate(patch: AiServerProfilePatch)
    case unknown(raw: String)
}

enum AiServerCommandParser {
    private static let maxUnitsPerHour: Double = 10.0
    private static let defaultSuspendMinutes: Int = 60
    private static let maxMinutes: Int = 1440
    private static let tempTargetTypes: Set<String> = ["MEAL", "ACTIVITY", "HYPO", "CANCEL"]

    static func parse(_ raw: String) -> AiServerParsedCommand {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let upper = trimmed.uppercased()
        if upper == "PROFILE_SYNC" {
            return .profileSync
        }
        if upper.hasPrefix("PROFILE_UPDATE ") {
            let jsonText = String(trimmed.dropFirst("PROFILE_UPDATE ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if let data = jsonText.data(using: .utf8),
               let patch = try? JSONDecoder().decode(AiServerProfilePatch.self, from: data) {
                return .profileUpdate(patch: patch)
            }
            return .unknown(raw: raw)
        }
        let parts = trimmed
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        guard let head = parts.first else { return .unknown(raw: raw) }
        let args = Array(parts.dropFirst())
        switch head.uppercased() {
        case "BOLUS":
            guard args.count == 1, let units = positiveNumber(args[0]) else { return .unknown(raw: raw) }
            return .bolus(units: units)
        case "CARBS":
            guard args.count == 1, let value = positiveNumber(args[0]) else { return .unknown(raw: raw) }
            let grams = Int(value.rounded())
            guard grams > 0 else { return .unknown(raw: raw) }
            return .carbs(grams: grams)
        case "BASAL":
            if args.count == 1, args[0].caseInsensitiveCompare("STOP") == .orderedSame {
                return .tempBasalStop
            }
            guard args.count == 2,
                  let value = Double(args[0]), value.isFinite, value >= 0,
                  let minutes = validMinutes(args[1]) else {
                return .unknown(raw: raw)
            }
            if value > maxUnitsPerHour {
                return .tempBasal(percent: Int(value.rounded()), rate: nil, minutes: minutes)
            } else {
                return .tempBasal(percent: nil, rate: value, minutes: minutes)
            }
        case "EXTENDED":
            if args.count == 1, args[0].caseInsensitiveCompare("CANCEL") == .orderedSame {
                return .extendedCancel
            }
            guard args.count == 2,
                  let units = positiveNumber(args[0]),
                  let minutes = validMinutes(args[1]) else {
                return .unknown(raw: raw)
            }
            return .extended(units: units, minutes: minutes)
        case "LOOP":
            guard let action = args.first?.uppercased() else { return .unknown(raw: raw) }
            switch action {
            case "ENABLE", "OPEN", "CLOSED", "LGS":
                return args.count == 1 ? .loopMode(action: action, minutes: 0) : .unknown(raw: raw)
            case "SUSPEND":
                if args.count == 1 { return .loopMode(action: action, minutes: defaultSuspendMinutes) }
                if args.count == 2, let m = validMinutes(args[1]) {
                    return .loopMode(action: action, minutes: m)
                }
                return .unknown(raw: raw)
            default:
                return .unknown(raw: raw)
            }
        case "TEMPTARGET":
            guard args.count == 1 else { return .unknown(raw: raw) }
            let type = args[0].uppercased()
            return tempTargetTypes.contains(type) ? .tempTarget(type: type) : .unknown(raw: raw)
        case "BG":
            return args.isEmpty ? .statusQuery : .unknown(raw: raw)
        default:
            return .unknown(raw: raw)
        }
    }

    private static func positiveNumber(_ text: String) -> Double? {
        guard let v = Double(text), v.isFinite, v > 0 else { return nil }
        return v
    }

    private static func validMinutes(_ text: String) -> Int? {
        guard let v = Int(text), (1...maxMinutes).contains(v) else { return nil }
        return v
    }
}

// MARK: - HTTP Client

enum AiServerError: LocalizedError {
    case invalidURL(String)
    case httpError(statusCode: Int, message: String)
    case invalidResponse(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL(let raw): return "无效的服务器地址: \(raw)"
        case .httpError(let code, let message): return "HTTP \(code): \(message)"
        case .invalidResponse(let message): return message
        }
    }

    var isUnauthorized: Bool {
        if case .httpError(let code, _) = self { return code == 401 }
        return false
    }
}

final class AiServerHTTPClient: @unchecked Sendable {
    private let session: URLSession
    private let encoder = JSONEncoder()

    init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 15
            config.timeoutIntervalForResource = 25
            config.waitsForConnectivity = false
            self.session = URLSession(configuration: config)
        }
    }

    func register(baseUrl: String, deviceId: String, name: String) async throws -> AiServerRegistrationResult {
        let url = try buildURL(baseUrl: baseUrl, segments: ["api", "v1", "device", "register"])
        let payload = ["device_id": deviceId, "name": name]
        let data = try await send(url: url, method: "POST", apiKey: nil, body: try encoder.encode(payload))
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let inner = json["data"] as? [String: Any],
              let apiKey = inner["api_key"] as? String, !apiKey.isEmpty else {
            throw AiServerError.invalidResponse("注册响应缺少 api_key")
        }
        let aiKey = inner["ai_key"] as? String
        return AiServerRegistrationResult(deviceId: deviceId, apiKey: apiKey, aiKey: aiKey)
    }

    func reportStatus(baseUrl: String, deviceId: String, apiKey: String, report: AiServerStatusReport) async throws {
        let url = try buildURL(baseUrl: baseUrl, segments: ["api", "v1", "device", deviceId, "status"])
        let body = try encoder.encode(report)
        _ = try await send(url: url, method: "POST", apiKey: apiKey, body: body)
    }

    func reportProfile(baseUrl: String, deviceId: String, apiKey: String, report: AiServerProfileReport) async throws {
        let url = try buildURL(baseUrl: baseUrl, segments: ["api", "v1", "device", deviceId, "profile"])
        let body = try encoder.encode(report)
        do {
            _ = try await send(url: url, method: "POST", apiKey: apiKey, body: body)
        } catch AiServerError.httpError(let code, _) where code == 404 || code == 405 {
            // Server has not enabled profile endpoint yet; ignore.
        }
    }

    func pendingCommands(baseUrl: String, deviceId: String, apiKey: String) async throws -> [AiServerCommand] {
        let url = try buildURL(baseUrl: baseUrl, segments: ["api", "v1", "device", deviceId, "commands", "pending"])
        let data = try await send(url: url, method: "GET", apiKey: apiKey, body: nil)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let inner = json["data"] as? [String: Any],
              let rawCommands = inner["commands"] as? [[String: Any]] else {
            return []
        }
        return rawCommands.compactMap { entry in
            guard let id = entry["command_id"] as? String, !id.isEmpty,
                  let cmd = entry["cmd"] as? String, !cmd.isEmpty else {
                return nil
            }
            let reason = (entry["reason"] as? String) ?? ""
            let confidence = (entry["confidence"] as? Double) ?? 0.0
            return AiServerCommand(commandId: id, cmd: cmd, reason: reason, confidence: confidence)
        }
    }

    func reportResult(baseUrl: String, commandId: String, apiKey: String, result: AiServerCommandResult) async throws {
        let url = try buildURL(baseUrl: baseUrl, segments: ["api", "v1", "commands", commandId, "result"])
        let payload: [String: String] = [
            "status": result.success ? "success" : "error",
            "result": result.message
        ]
        _ = try await send(url: url, method: "POST", apiKey: apiKey, body: try encoder.encode(payload))
    }

    func registerPushToken(baseUrl: String, deviceId: String, apiKey: String, apnsToken: String, sandbox: Bool, bundleId: String) async throws {
        let url = try buildURL(baseUrl: baseUrl, segments: ["api", "v1", "device", deviceId, "push-token"])
        let payload: [String: Any] = [
            "platform": "ios",
            "apns_token": apnsToken,
            "environment": sandbox ? "sandbox" : "production",
            "bundle_id": bundleId
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)
        do {
            _ = try await send(url: url, method: "POST", apiKey: apiKey, body: body)
        } catch AiServerError.httpError(let code, _) where code == 404 || code == 405 {
            // Server has not enabled APNs endpoint yet; silently ignore.
        }
    }

    // MARK: - Helpers

    func buildURL(baseUrl: String, segments: [String]) throws -> URL {
        let trimmed = baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var url = URL(string: trimmed.hasSuffix("/") ? trimmed : trimmed + "/"),
              let scheme = url.scheme?.lowercased(), (scheme == "https" || scheme == "http"),
              url.host != nil else {
            throw AiServerError.invalidURL(baseUrl)
        }
        for segment in segments {
            url.appendPathComponent(segment, isDirectory: false)
        }
        return url
    }

    private func send(url: URL, method: String, apiKey: String?, body: Data?) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let apiKey, !apiKey.isEmpty {
            request.setValue(apiKey, forHTTPHeaderField: "X-API-Key")
        }
        if let body {
            request.httpBody = body
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AiServerError.invalidResponse("非 HTTP 响应")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw AiServerError.httpError(statusCode: http.statusCode, message: Self.extractErrorDetail(data))
        }
        return data
    }

    private static func extractErrorDetail(_ data: Data) -> String {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let detail = json["detail"] as? String, !detail.isEmpty {
                return String(detail.prefix(120))
            }
            if let detailObj = json["detail"] as? [String: Any] {
                if let msg = detailObj["message"] as? String, !msg.isEmpty { return String(msg.prefix(120)) }
                if let code = detailObj["code"] as? String, !code.isEmpty { return String(code.prefix(120)) }
            }
        }
        let raw = String(data: data, encoding: .utf8)?
            .replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? "请求失败" : String(raw.prefix(120))
    }
}
