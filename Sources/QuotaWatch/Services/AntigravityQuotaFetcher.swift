import Darwin
import Foundation

public struct AntigravityQuotaFetcher: Sendable {
    public enum FetchError: LocalizedError, Sendable {
        case serverNotRunning
        case noListeningPort
        case requestFailed(String)

        public var errorDescription: String? {
            switch self {
            case .serverNotRunning:
                return "Open Antigravity to refresh quota"
            case .noListeningPort:
                return "Antigravity server port not found"
            case .requestFailed(let detail):
                return "Antigravity error: \(detail)"
            }
        }
    }

    private struct DaemonFile: Decodable {
        let pid: Int?
        let httpPort: Int?
        let httpsPort: Int?
        let csrfToken: String?
    }

    private struct EndpointCandidate {
        let scheme: String
        let port: Int
        let csrfToken: String
    }

    private struct ProcessCandidate {
        let pid: Int
        let csrfToken: String
        let extensionPort: Int?
    }

    private struct QuotaSummaryEnvelope: Decodable {
        struct ResponseBody: Decodable {
            struct Group: Decodable {
                struct Bucket: Decodable {
                    let bucketId: String?
                    let displayName: String?
                    let window: String?
                    let remainingFraction: Double?
                    let resetTime: String?
                }
                let displayName: String?
                let buckets: [Bucket]?
            }
            let groups: [Group]?
        }
        let response: ResponseBody?
    }

    private struct GetUserStatusResponse: Decodable {
        struct UserStatus: Decodable {
            struct PlanStatus: Decodable {
                struct PlanInfo: Decodable {
                    let planName: String?
                    let planDisplayName: String?
                }
                let planInfo: PlanInfo?
            }

            struct CascadeModelConfigData: Decodable {
                struct ClientModelConfig: Decodable {
                    struct QuotaInfo: Decodable {
                        let remainingFraction: Double?
                        let resetTime: String?
                    }
                    let label: String?
                    let quotaInfo: QuotaInfo?
                }
                let clientModelConfigs: [ClientModelConfig]?
            }

            let planStatus: PlanStatus?
            let cascadeModelConfigData: CascadeModelConfigData?
        }

        let userStatus: UserStatus?
    }

    public init() {}

    public func fetch() async -> ProviderQuotaSnapshot {
        let session = makeLocalhostSession()
        defer { session.invalidateAndCancel() }

        var lastError: String?

        // Build ordered list of candidate endpoints (Antigravity 2.x daemon files first, then legacy ps+lsof)
        var endpoints = discoverDaemonFileEndpoints()
        if endpoints.isEmpty {
            let candidates = await discoverProcesses()
            for candidate in candidates {
                let ports = await discoverListeningPorts(pid: candidate.pid, hintPort: candidate.extensionPort)
                for port in ports {
                    endpoints.append(EndpointCandidate(scheme: "https", port: port, csrfToken: candidate.csrfToken))
                    endpoints.append(EndpointCandidate(scheme: "http", port: port, csrfToken: candidate.csrfToken))
                }
            }
        }

        guard !endpoints.isEmpty else {
            return ProviderQuotaSnapshot(
                provider: .antigravity,
                errorMessage: FetchError.serverNotRunning.errorDescription
            )
        }

        for endpoint in endpoints {
            // Try RetrieveUserQuotaSummary first (provides both Weekly and 5-hour buckets)
            do {
                let summaryData = try await queryRPC(
                    session: session,
                    endpoint: endpoint,
                    method: "RetrieveUserQuotaSummary"
                )
                // Best-effort plan name from GetUserStatus
                let planName: String? = {
                    return nil
                }()
                let fetchedPlanName = await fetchPlanName(session: session, endpoint: endpoint) ?? planName
                let snapshot = try Self.parseQuotaSummary(data: summaryData, planName: fetchedPlanName)
                if snapshot.hasData {
                    return snapshot
                }
            } catch {
                lastError = error.localizedDescription
            }

            // Fallback to GetUserStatus for older Antigravity versions
            do {
                let statusData = try await queryRPC(
                    session: session,
                    endpoint: endpoint,
                    method: "GetUserStatus"
                )
                let snapshot = try Self.parse(data: statusData)
                if snapshot.hasData {
                    return snapshot
                }
            } catch {
                lastError = error.localizedDescription
            }
        }

        return ProviderQuotaSnapshot(
            provider: .antigravity,
            errorMessage: lastError ?? FetchError.serverNotRunning.errorDescription
        )
    }

    /// Parses `RetrieveUserQuotaSummary` response containing both weekly and 5-hour buckets per model group.
    public static func parseQuotaSummary(
        data: Data,
        planName: String? = nil,
        now: Date = Date()
    ) throws -> ProviderQuotaSnapshot {
        let decoded = try JSONDecoder().decode(QuotaSummaryEnvelope.self, from: data)
        let groups = decoded.response?.groups ?? []

        // Prefer the Gemini group as the primary group
        let primaryIdx = groups.firstIndex {
            ($0.displayName ?? "").localizedCaseInsensitiveContains("gemini")
        } ?? 0

        var weeklyWindow: QuotaWindow?
        var shortTermWindow: QuotaWindow?
        var extras: [QuotaWindow] = []

        for (idx, group) in groups.enumerated() {
            let groupShort = shortGroupName(group.displayName)
            let buckets = group.buckets ?? []

            let weeklyBucket = buckets.first { ($0.window ?? "").lowercased() == "weekly" }
            let fiveHourBucket = buckets.first {
                let w = ($0.window ?? "").lowercased()
                return w == "5h" || w.contains("5") || w.contains("hour")
            }

            if idx == primaryIdx {
                if let wb = weeklyBucket, let frac = wb.remainingFraction {
                    weeklyWindow = QuotaWindow(
                        id: wb.bucketId ?? "ag-primary-weekly",
                        label: "Weekly (\(groupShort))",
                        kind: .weekly,
                        remainingPercent: frac * 100.0,
                        resetsAt: DurationFormatter.parseISO8601(wb.resetTime)
                    )
                }
                if let fb = fiveHourBucket, let frac = fb.remainingFraction {
                    shortTermWindow = QuotaWindow(
                        id: fb.bucketId ?? "ag-primary-5h",
                        label: "5-hour (\(groupShort))",
                        kind: .shortTerm,
                        remainingPercent: frac * 100.0,
                        resetsAt: DurationFormatter.parseISO8601(fb.resetTime)
                    )
                }
            } else {
                if let wb = weeklyBucket, let frac = wb.remainingFraction {
                    extras.append(QuotaWindow(
                        id: wb.bucketId ?? "ag-extra-weekly-\(idx)",
                        label: "Weekly (\(groupShort))",
                        kind: .modelSpecific,
                        remainingPercent: frac * 100.0,
                        resetsAt: DurationFormatter.parseISO8601(wb.resetTime)
                    ))
                } else if let fb = fiveHourBucket, let frac = fb.remainingFraction {
                    extras.append(QuotaWindow(
                        id: fb.bucketId ?? "ag-extra-5h-\(idx)",
                        label: "5-hour (\(groupShort))",
                        kind: .modelSpecific,
                        remainingPercent: frac * 100.0,
                        resetsAt: DurationFormatter.parseISO8601(fb.resetTime)
                    ))
                }
            }
        }

        return ProviderQuotaSnapshot(
            provider: .antigravity,
            planName: planName,
            weeklyWindow: weeklyWindow,
            shortTermWindow: shortTermWindow,
            extraWindows: extras,
            fetchedAt: now
        )
    }

    private static func shortGroupName(_ displayName: String?) -> String {
        guard let name = displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
            return "Models"
        }
        let lower = name.lowercased()
        if lower.contains("gemini") { return "Gemini" }
        if lower.contains("claude") && lower.contains("gpt") { return "Claude / GPT" }
        if lower.contains("claude") { return "Claude" }
        if lower.contains("gpt") { return "GPT" }
        return name
    }

    public static func parse(data: Data, now: Date = Date()) throws -> ProviderQuotaSnapshot {
        let decoded = try JSONDecoder().decode(GetUserStatusResponse.self, from: data)
        let userStatus = decoded.userStatus
        let planName = userStatus?.planStatus?.planInfo?.planDisplayName
            ?? userStatus?.planStatus?.planInfo?.planName

        let configs = userStatus?.cascadeModelConfigData?.clientModelConfigs ?? []

        struct PoolGroup {
            var labels: [String]
            let remainingPercent: Double
            let resetsAt: Date?
        }

        var groups: [PoolGroup] = []
        for config in configs {
            guard let qi = config.quotaInfo, let fraction = qi.remainingFraction else { continue }
            let pct = max(0, min(100, fraction * 100.0))
            let resetDate = DurationFormatter.parseISO8601(qi.resetTime)
            let label = config.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Model"

            if let idx = groups.firstIndex(where: { group in
                abs(group.remainingPercent - pct) < 0.05 &&
                abs((group.resetsAt?.timeIntervalSince1970 ?? 0) - (resetDate?.timeIntervalSince1970 ?? 0)) < 5
            }) {
                if !groups[idx].labels.contains(label) {
                    groups[idx].labels.append(label)
                }
            } else {
                groups.append(PoolGroup(labels: [label], remainingPercent: pct, resetsAt: resetDate))
            }
        }

        let poolWindows: [QuotaWindow] = groups.enumerated().map { idx, group in
            let title = summarizePoolLabels(group.labels)
            let isLongWindow: Bool = {
                guard let reset = group.resetsAt else { return true }
                return reset.timeIntervalSince(now) > 12 * 3_600
            }()
            return QuotaWindow(
                id: "ag-pool-\(idx)",
                label: title,
                kind: isLongWindow ? .weekly : .shortTerm,
                remainingPercent: group.remainingPercent,
                resetsAt: group.resetsAt
            )
        }

        let longPools = poolWindows.filter { $0.kind == .weekly }
        let shortPools = poolWindows.filter { $0.kind == .shortTerm }

        let weekly: QuotaWindow?
        let shortTerm: QuotaWindow?
        var extras: [QuotaWindow] = []

        if let firstLong = longPools.first {
            weekly = QuotaWindow(
                id: firstLong.id,
                label: longPools.count == 1 ? "Weekly (\(firstLong.label))" : firstLong.label,
                kind: .weekly,
                remainingPercent: firstLong.remainingPercent,
                resetsAt: firstLong.resetsAt
            )
            extras.append(contentsOf: longPools.dropFirst())
            shortTerm = shortPools.first
            extras.append(contentsOf: shortPools.dropFirst())
        } else {
            let primaryIdx = shortPools.firstIndex(where: { $0.label.localizedCaseInsensitiveContains("gemini") }) ?? 0
            if !shortPools.isEmpty {
                let primary = shortPools[primaryIdx]
                weekly = QuotaWindow(
                    id: primary.id,
                    label: primary.label,
                    kind: .weekly,
                    remainingPercent: primary.remainingPercent,
                    resetsAt: primary.resetsAt
                )
                shortTerm = nil
                for (i, pool) in shortPools.enumerated() where i != primaryIdx {
                    extras.append(QuotaWindow(
                        id: pool.id,
                        label: pool.label,
                        kind: .modelSpecific,
                        remainingPercent: pool.remainingPercent,
                        resetsAt: pool.resetsAt
                    ))
                }
            } else {
                weekly = nil
                shortTerm = nil
            }
        }

        return ProviderQuotaSnapshot(
            provider: .antigravity,
            planName: planName,
            weeklyWindow: weekly,
            shortTermWindow: shortTerm,
            extraWindows: extras,
            fetchedAt: now
        )
    }

    private static func summarizePoolLabels(_ labels: [String]) -> String {
        guard !labels.isEmpty else { return "Models" }
        let hasGemini = labels.contains { $0.localizedCaseInsensitiveContains("gemini") }
        let hasClaude = labels.contains { $0.localizedCaseInsensitiveContains("claude") }
        let hasGPT = labels.contains { $0.localizedCaseInsensitiveContains("gpt") }

        if hasGemini && !hasClaude && !hasGPT {
            if labels.count == 1 { return labels[0] }
            if labels.allSatisfy({ $0.localizedCaseInsensitiveContains("flash") }) {
                return "Gemini Flash"
            }
            return "Gemini"
        }
        if (hasClaude || hasGPT) && !hasGemini {
            if hasClaude && hasGPT { return "Claude / GPT" }
            if hasClaude { return "Claude" }
            return "GPT"
        }
        if labels.count == 1 {
            return labels[0]
        }
        return "\(labels[0]) +\(labels.count - 1)"
    }

    private func fetchPlanName(session: URLSession, endpoint: EndpointCandidate) async -> String? {
        guard let data = try? await queryRPC(session: session, endpoint: endpoint, method: "GetUserStatus"),
              let decoded = try? JSONDecoder().decode(GetUserStatusResponse.self, from: data) else {
            return nil
        }
        return decoded.userStatus?.planStatus?.planInfo?.planDisplayName
            ?? decoded.userStatus?.planStatus?.planInfo?.planName
    }

    private func discoverDaemonFileEndpoints() -> [EndpointCandidate] {
        let daemonDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity/daemon")

        guard let files = try? FileManager.default.contentsOfDirectory(
            at: daemonDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let sorted = files
            .filter { $0.pathExtension == "json" }
            .sorted { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return da > db
            }

        var endpoints: [EndpointCandidate] = []
        for file in sorted {
            guard let data = try? Data(contentsOf: file),
                  let info = try? JSONDecoder().decode(DaemonFile.self, from: data),
                  let token = info.csrfToken, !token.isEmpty else {
                continue
            }

            if let pid = info.pid, pid > 0, !isProcessAlive(pid: pid) {
                continue
            }

            if let httpPort = info.httpPort, httpPort > 0 {
                endpoints.append(EndpointCandidate(scheme: "http", port: httpPort, csrfToken: token))
            }
            if let httpsPort = info.httpsPort, httpsPort > 0 {
                endpoints.append(EndpointCandidate(scheme: "https", port: httpsPort, csrfToken: token))
            }
        }
        return endpoints
    }

    private func isProcessAlive(pid: Int) -> Bool {
        if kill(pid_t(pid), 0) == 0 {
            return true
        }
        return errno == EPERM
    }

    private func discoverProcesses() async -> [ProcessCandidate] {
        let output = await ShellRunner.run(
            executable: "/bin/ps",
            arguments: ["-ax", "-o", "pid=,args="],
            timeoutSeconds: 4.0
        )
        guard output.exitCode == 0 else { return [] }

        var results: [ProcessCandidate] = []
        for line in output.stdout.split(separator: "\n") {
            let str = String(line)
            guard str.contains("language_server") && str.contains("--csrf_token") else { continue }
            let trimmed = str.trimmingCharacters(in: .whitespaces)
            let parts = trimmed.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
            guard parts.count == 2, let pid = Int(parts[0]) else { continue }
            let args = String(parts[1])

            guard let token = extractFlag("--csrf_token", from: args) else { continue }
            let extPort = extractFlag("--extension_server_port", from: args).flatMap(Int.init)

            let candidate = ProcessCandidate(pid: pid, csrfToken: token, extensionPort: extPort)
            if args.localizedCaseInsensitiveContains("antigravity") {
                results.insert(candidate, at: 0)
            } else {
                results.append(candidate)
            }
        }
        return results
    }

    private func extractFlag(_ flag: String, from args: String) -> String? {
        if let range = args.range(of: "\(flag)=") {
            let rest = args[range.upperBound...]
            return String(rest.prefix(while: { !$0.isWhitespace }))
        }
        if let range = args.range(of: "\(flag) ") {
            let rest = args[range.upperBound...].drop(while: { $0.isWhitespace })
            return String(rest.prefix(while: { !$0.isWhitespace }))
        }
        return nil
    }

    private func discoverListeningPorts(pid: Int, hintPort: Int?) async -> [Int] {
        let output = await ShellRunner.run(
            executable: "/usr/sbin/lsof",
            arguments: ["-nP", "-iTCP", "-sTCP:LISTEN", "-a", "-p", "\(pid)"],
            timeoutSeconds: 4.0
        )
        var ports: [Int] = []
        if output.exitCode == 0 {
            let regex = try? NSRegularExpression(pattern: ":(\\d+)\\s*\\(LISTEN\\)")
            for line in output.stdout.split(separator: "\n") {
                let s = String(line)
                let ns = s as NSString
                if let match = regex?.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)),
                   let range = Range(match.range(at: 1), in: s),
                   let port = Int(s[range]),
                   !ports.contains(port) {
                    ports.append(port)
                }
            }
        }
        if let hintPort, !ports.contains(hintPort) {
            ports.append(hintPort)
        }
        return ports
    }

    private func queryRPC(
        session: URLSession,
        endpoint: EndpointCandidate,
        method: String
    ) async throws -> Data {
        guard let url = URL(string: "\(endpoint.scheme)://127.0.0.1:\(endpoint.port)/exa.language_server_pb.LanguageServerService/\(method)") else {
            throw FetchError.requestFailed("Invalid localhost URL")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 3.0
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        request.setValue(endpoint.csrfToken, forHTTPHeaderField: "X-Codeium-Csrf-Token")
        request.setValue(endpoint.csrfToken, forHTTPHeaderField: "x-antigravity-csrf-token")
        request.httpBody = Data("""
        {"metadata":{"ideName":"antigravity","extensionName":"antigravity","locale":"en"}}
        """.utf8)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw FetchError.requestFailed("HTTP \(code)")
        }
        return data
    }

    private func makeLocalhostSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3.0
        config.timeoutIntervalForResource = 5.0
        return URLSession(configuration: config, delegate: LocalhostTrustDelegate(), delegateQueue: nil)
    }
}

private final class LocalhostTrustDelegate: NSObject, URLSessionDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let host = challenge.protectionSpace.host
        if (host == "127.0.0.1" || host == "localhost"),
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}
