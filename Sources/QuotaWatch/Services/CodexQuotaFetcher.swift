import Foundation

public struct CodexQuotaFetcher: Sendable {
    public enum FetchError: LocalizedError, Sendable {
        case missingAuth
        case unauthorized
        case httpError(Int)
        case invalidPayload

        public var errorDescription: String? {
            switch self {
            case .missingAuth:
                return "Not signed in to Codex"
            case .unauthorized:
                return "Session expired"
            case .httpError(let code):
                return "HTTP \(code) from OpenAI"
            case .invalidPayload:
                return "Unexpected response from OpenAI"
            }
        }
    }

    private struct AuthFile: Decodable {
        struct Tokens: Decodable {
            let access_token: String?
            let account_id: String?
        }
        let tokens: Tokens?
        let access_token: String?
    }

    private struct UsageResponse: Decodable {
        struct Window: Decodable {
            let used_percent: Double?
            let limit_window_seconds: Int?
            let reset_after_seconds: Int?
            let reset_at: Double?
        }

        struct RateLimit: Decodable {
            let allowed: Bool?
            let limit_reached: Bool?
            let primary_window: Window?
            let secondary_window: Window?
        }

        struct AdditionalRateLimit: Decodable {
            let limit_name: String?
            let rate_limit: RateLimit?
        }

        let plan_type: String?
        let rate_limit: RateLimit?
        let additional_rate_limits: [AdditionalRateLimit]?
    }

    public init() {}

    public func fetch() async -> ProviderQuotaSnapshot {
        guard let (token, accountId) = loadAuth() else {
            return ProviderQuotaSnapshot(
                provider: .codex,
                errorMessage: FetchError.missingAuth.errorDescription,
                needsSignIn: true
            )
        }

        guard let url = URL(string: "https://chatgpt.com/backend-api/wham/usage") else {
            return ProviderQuotaSnapshot(provider: .codex, errorMessage: "Invalid URL")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 12
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let accountId, !accountId.isEmpty {
            request.setValue(accountId, forHTTPHeaderField: "ChatGPT-Account-Id")
        }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("codex-cli/0.1.0", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return ProviderQuotaSnapshot(provider: .codex, errorMessage: FetchError.invalidPayload.errorDescription)
            }

            switch http.statusCode {
            case 200:
                return try Self.parse(data: data)
            case 401, 403:
                return ProviderQuotaSnapshot(
                    provider: .codex,
                    errorMessage: FetchError.unauthorized.errorDescription,
                    needsSignIn: true
                )
            default:
                return ProviderQuotaSnapshot(
                    provider: .codex,
                    errorMessage: FetchError.httpError(http.statusCode).errorDescription
                )
            }
        } catch {
            return ProviderQuotaSnapshot(
                provider: .codex,
                errorMessage: error.localizedDescription
            )
        }
    }

    public static func parse(data: Data, now: Date = Date()) throws -> ProviderQuotaSnapshot {
        let decoded = try JSONDecoder().decode(UsageResponse.self, from: data)
        let planName = decoded.plan_type?.trimmingCharacters(in: .whitespacesAndNewlines).capitalized

        var weeklyWindow: QuotaWindow?
        var shortTermWindow: QuotaWindow?

        if let rl = decoded.rate_limit {
            let primary = rl.primary_window
            let secondary = rl.secondary_window

            if let secondary, let used = secondary.used_percent {
                weeklyWindow = QuotaWindow(
                    id: "codex-weekly",
                    label: windowLabel(seconds: secondary.limit_window_seconds, defaultLabel: "Weekly"),
                    kind: .weekly,
                    remainingPercent: 100.0 - used,
                    resetsAt: resolveResetDate(window: secondary, now: now)
                )
            }

            if let primary, let used = primary.used_percent {
                let isLongWindow = (primary.limit_window_seconds ?? 0) >= 86_400 * 5
                if isLongWindow && weeklyWindow == nil {
                    weeklyWindow = QuotaWindow(
                        id: "codex-weekly",
                        label: windowLabel(seconds: primary.limit_window_seconds, defaultLabel: "Weekly"),
                        kind: .weekly,
                        remainingPercent: 100.0 - used,
                        resetsAt: resolveResetDate(window: primary, now: now)
                    )
                } else {
                    shortTermWindow = QuotaWindow(
                        id: "codex-short",
                        label: windowLabel(seconds: primary.limit_window_seconds, defaultLabel: "5-hour window"),
                        kind: .shortTerm,
                        remainingPercent: 100.0 - used,
                        resetsAt: resolveResetDate(window: primary, now: now)
                    )
                }
            }
        }

        var extras: [QuotaWindow] = []
        if let additional = decoded.additional_rate_limits {
            for (idx, item) in additional.enumerated() {
                guard let name = item.limit_name, !name.isEmpty,
                      let window = item.rate_limit?.secondary_window ?? item.rate_limit?.primary_window,
                      let used = window.used_percent else { continue }
                extras.append(QuotaWindow(
                    id: "codex-extra-\(idx)",
                    label: name,
                    kind: .modelSpecific,
                    remainingPercent: 100.0 - used,
                    resetsAt: resolveResetDate(window: window, now: now)
                ))
            }
        }

        return ProviderQuotaSnapshot(
            provider: .codex,
            planName: planName,
            weeklyWindow: weeklyWindow,
            shortTermWindow: shortTermWindow,
            extraWindows: extras,
            fetchedAt: now
        )
    }

    private static func resolveResetDate(window: UsageResponse.Window, now: Date) -> Date? {
        if let resetAt = window.reset_at, resetAt > 0 {
            return Date(timeIntervalSince1970: resetAt)
        }
        if let after = window.reset_after_seconds, after > 0 {
            return now.addingTimeInterval(TimeInterval(after))
        }
        return nil
    }

    private static func windowLabel(seconds: Int?, defaultLabel: String) -> String {
        guard let seconds, seconds > 0 else { return defaultLabel }
        if seconds >= 86_400 * 6 {
            return "Weekly"
        }
        let hours = seconds / 3_600
        if hours > 0 {
            return "\(hours)-hour window"
        }
        return defaultLabel
    }

    private func loadAuth() -> (token: String, accountId: String?)? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let codexHome = ProcessInfo.processInfo.environment["CODEX_HOME"]
            .map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".codex")

        let authURL = codexHome.appendingPathComponent("auth.json")
        guard let data = try? Data(contentsOf: authURL),
              let auth = try? JSONDecoder().decode(AuthFile.self, from: data) else {
            return nil
        }

        if let token = auth.tokens?.access_token, !token.isEmpty {
            return (token, auth.tokens?.account_id)
        }
        if let token = auth.access_token, !token.isEmpty {
            return (token, nil)
        }
        return nil
    }
}
