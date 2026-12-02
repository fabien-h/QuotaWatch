import Foundation
import Security

public struct ClaudeQuotaFetcher: Sendable {
    public enum FetchError: LocalizedError, Sendable {
        case missingCredentials
        case rateLimited
        case unauthorized
        case httpError(Int)
        case invalidPayload

        public var errorDescription: String? {
            switch self {
            case .missingCredentials:
                return "Not signed in to Claude Code"
            case .rateLimited:
                return "Rate limited (429) — backing off"
            case .unauthorized:
                return "Session expired"
            case .httpError(let code):
                return "HTTP \(code) from Anthropic"
            case .invalidPayload:
                return "Unexpected response from Anthropic"
            }
        }
    }

    private struct UsageResponse: Decodable {
        struct Window: Decodable {
            let utilization: Double?
            let resets_at: String?
        }

        let five_hour: Window?
        let seven_day: Window?
        let seven_day_sonnet: Window?
        let seven_day_opus: Window?
    }

    private struct CredentialsPayload: Decodable {
        struct OAuth: Decodable {
            let accessToken: String?
            let subscriptionType: String?
            let rateLimitTier: String?
        }
        let claudeAiOauth: OAuth?
    }

    private struct LoadedCredentials {
        let accessToken: String
        let planName: String?
    }

    public init() {}

    public func fetch() async -> ProviderQuotaSnapshot {
        guard let creds = await loadCredentials() else {
            return ProviderQuotaSnapshot(
                provider: .claude,
                errorMessage: FetchError.missingCredentials.errorDescription,
                needsSignIn: true
            )
        }

        guard let url = URL(string: "https://api.anthropic.com/api/oauth/usage") else {
            return ProviderQuotaSnapshot(provider: .claude, errorMessage: "Invalid URL")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 12
        request.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("claude-code/2.1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return ProviderQuotaSnapshot(provider: .claude, errorMessage: FetchError.invalidPayload.errorDescription)
            }

            switch http.statusCode {
            case 200:
                return try Self.parse(data: data, planName: creds.planName)
            case 401, 403:
                return ProviderQuotaSnapshot(
                    provider: .claude,
                    planName: creds.planName,
                    errorMessage: FetchError.unauthorized.errorDescription,
                    needsSignIn: true
                )
            case 429:
                return ProviderQuotaSnapshot(
                    provider: .claude,
                    planName: creds.planName,
                    errorMessage: FetchError.rateLimited.errorDescription
                )
            default:
                return ProviderQuotaSnapshot(
                    provider: .claude,
                    planName: creds.planName,
                    errorMessage: FetchError.httpError(http.statusCode).errorDescription
                )
            }
        } catch {
            return ProviderQuotaSnapshot(
                provider: .claude,
                planName: creds.planName,
                errorMessage: error.localizedDescription
            )
        }
    }

    public static func parse(data: Data, planName: String? = nil, now: Date = Date()) throws -> ProviderQuotaSnapshot {
        let decoded = try JSONDecoder().decode(UsageResponse.self, from: data)

        let weekly: QuotaWindow? = decoded.seven_day.flatMap { window in
            guard let util = window.utilization else { return nil }
            return QuotaWindow(
                id: "claude-weekly",
                label: "Weekly (All models)",
                kind: .weekly,
                remainingPercent: 100.0 - util,
                resetsAt: DurationFormatter.parseISO8601(window.resets_at)
            )
        }

        let shortTerm: QuotaWindow? = decoded.five_hour.flatMap { window in
            guard let util = window.utilization else { return nil }
            return QuotaWindow(
                id: "claude-5h",
                label: "5-hour window",
                kind: .shortTerm,
                remainingPercent: 100.0 - util,
                resetsAt: DurationFormatter.parseISO8601(window.resets_at)
            )
        }

        var extras: [QuotaWindow] = []
        if let sonnet = decoded.seven_day_sonnet, let util = sonnet.utilization {
            extras.append(QuotaWindow(
                id: "claude-weekly-sonnet",
                label: "Weekly Sonnet",
                kind: .modelSpecific,
                remainingPercent: 100.0 - util,
                resetsAt: DurationFormatter.parseISO8601(sonnet.resets_at)
            ))
        }
        if let opus = decoded.seven_day_opus, let util = opus.utilization {
            extras.append(QuotaWindow(
                id: "claude-weekly-opus",
                label: "Weekly Opus",
                kind: .modelSpecific,
                remainingPercent: 100.0 - util,
                resetsAt: DurationFormatter.parseISO8601(opus.resets_at)
            ))
        }

        return ProviderQuotaSnapshot(
            provider: .claude,
            planName: planName,
            weeklyWindow: weekly,
            shortTermWindow: shortTerm,
            extraWindows: extras,
            fetchedAt: now
        )
    }

    private func loadCredentials() async -> LoadedCredentials? {
        // 1. Try /usr/bin/security first — it is Apple-signed and already trusted
        //    on the "Claude Code-credentials" Keychain ACL, avoiding password prompts
        //    for ad-hoc signed builds.
        let output = await ShellRunner.run(
            executable: "/usr/bin/security",
            arguments: ["find-generic-password", "-s", "Claude Code-credentials", "-w"],
            timeoutSeconds: 15.0
        )
        if output.exitCode == 0 {
            let trimmed = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if let parsed = Self.extractCredentials(from: trimmed) {
                return parsed
            }
        }

        // 2. Fallback to ~/.claude/.credentials.json
        let fileURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/.credentials.json")
        if let raw = try? String(contentsOf: fileURL, encoding: .utf8),
           let parsed = Self.extractCredentials(from: raw.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return parsed
        }

        // 3. Final fallback to native SecItemCopyMatching
        if let raw = readKeychainNative(),
           let parsed = Self.extractCredentials(from: raw) {
            return parsed
        }

        return nil
    }

    private func readKeychainNative() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Claude Code-credentials",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let str = String(data: data, encoding: .utf8) else {
            return nil
        }
        return str.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func extractCredentials(from raw: String) -> LoadedCredentials? {
        guard !raw.isEmpty else { return nil }
        if raw.hasPrefix("{"), let data = raw.data(using: .utf8),
           let payload = try? JSONDecoder().decode(CredentialsPayload.self, from: data),
           let token = payload.claudeAiOauth?.accessToken, !token.isEmpty {
            let plan = formatPlanName(
                subscriptionType: payload.claudeAiOauth?.subscriptionType,
                rateLimitTier: payload.claudeAiOauth?.rateLimitTier
            )
            return LoadedCredentials(accessToken: token, planName: plan)
        }
        if raw.hasPrefix("sk-ant-") {
            return LoadedCredentials(accessToken: raw, planName: nil)
        }
        return nil
    }

    private static func formatPlanName(subscriptionType: String?, rateLimitTier: String?) -> String? {
        if let tier = rateLimitTier?.lowercased() {
            if tier.contains("max_20x") { return "Max 20x" }
            if tier.contains("max_5x") { return "Max 5x" }
            if tier.contains("max") { return "Max" }
            if tier.contains("pro") { return "Pro" }
            if tier.contains("team") { return "Team" }
            if tier.contains("enterprise") { return "Enterprise" }
        }
        if let sub = subscriptionType, !sub.isEmpty {
            return sub.capitalized
        }
        return nil
    }
}
