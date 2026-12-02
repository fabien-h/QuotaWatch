import AppKit
import Foundation
import ServiceManagement
import SwiftUI

public enum MenuBarDisplayMode: String, CaseIterable, Identifiable {
    case compactPercentages
    case iconOnly

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .compactPercentages: return "Compact % (C · A · X)"
        case .iconOnly: return "Icon only"
        }
    }
}

@MainActor
public final class QuotaStore: ObservableObject {
    @Published public private(set) var snapshots: [ProviderID: ProviderQuotaSnapshot] = [:]
    @Published public private(set) var isRefreshing: Bool = false
    @Published public private(set) var signingInProviders: Set<ProviderID> = []
    @Published public private(set) var lastRefreshedAt: Date?
    @Published public private(set) var now: Date = Date()

    @Published public var refreshIntervalMinutes: Int {
        didSet {
            UserDefaults.standard.set(refreshIntervalMinutes, forKey: Keys.refreshInterval)
            restartRefreshTimer()
        }
    }

    @Published public var menuBarDisplayMode: MenuBarDisplayMode {
        didSet {
            UserDefaults.standard.set(menuBarDisplayMode.rawValue, forKey: Keys.displayMode)
        }
    }

    @Published public var launchAtLogin: Bool = false

    private enum Keys {
        static let cachedSnapshots = "QuotaWatch.cachedSnapshots.v1"
        static let refreshInterval = "QuotaWatch.refreshIntervalMinutes"
        static let displayMode = "QuotaWatch.menuBarDisplayMode"
    }

    private let claudeFetcher = ClaudeQuotaFetcher()
    private let antigravityFetcher = AntigravityQuotaFetcher()
    private let codexFetcher = CodexQuotaFetcher()

    private var refreshTimer: Timer?
    private var clockTimer: Timer?

    public init() {
        let savedInterval = UserDefaults.standard.integer(forKey: Keys.refreshInterval)
        self.refreshIntervalMinutes = savedInterval > 0 ? savedInterval : 5

        let savedMode = UserDefaults.standard.string(forKey: Keys.displayMode)
            .flatMap(MenuBarDisplayMode.init(rawValue:))
        self.menuBarDisplayMode = savedMode ?? .compactPercentages

        self.launchAtLogin = (SMAppService.mainApp.status == .enabled)

        loadCache()
        startClockTimer()
        restartRefreshTimer()

        Task {
            await refreshAll()
        }
    }

    public func snapshot(for provider: ProviderID) -> ProviderQuotaSnapshot {
        snapshots[provider] ?? ProviderQuotaSnapshot(provider: provider, errorMessage: "Loading…")
    }

    public func refreshAll() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        async let claudeResult = claudeFetcher.fetch()
        async let antigravityResult = antigravityFetcher.fetch()
        async let codexResult = codexFetcher.fetch()

        let results = await [claudeResult, antigravityResult, codexResult]
        for fresh in results {
            if fresh.hasData {
                snapshots[fresh.provider] = fresh
            } else if let previous = snapshots[fresh.provider], previous.hasData {
                // Keep last known good values visible (marked stale) alongside the latest error hint
                snapshots[fresh.provider] = previous.markedStale(
                    withError: fresh.errorMessage ?? "Unable to refresh",
                    needsSignIn: fresh.needsSignIn
                )
            } else {
                snapshots[fresh.provider] = fresh
            }
        }

        let currentTime = Date()
        lastRefreshedAt = currentTime
        now = currentTime
        saveCache()
    }

    public func signIn(provider: ProviderID) async {
        guard !signingInProviders.contains(provider) else { return }
        signingInProviders.insert(provider)
        defer { signingInProviders.remove(provider) }

        switch provider {
        case .claude:
            guard let bin = await ShellRunner.resolveExecutable(named: "claude") else { return }
            _ = await ShellRunner.run(
                executable: bin,
                arguments: ["auth", "login", "--claudeai"],
                timeoutSeconds: 180
            )
            await refreshAll()

        case .codex:
            guard let bin = await ShellRunner.resolveExecutable(named: "codex") else { return }
            _ = await ShellRunner.run(
                executable: bin,
                arguments: ["login"],
                timeoutSeconds: 180
            )
            await refreshAll()

        case .antigravity:
            let appURL = URL(fileURLWithPath: "/Applications/Antigravity.app")
            if FileManager.default.fileExists(atPath: appURL.path) {
                NSWorkspace.shared.open(appURL)
                try? await Task.sleep(for: .seconds(4))
                await refreshAll()
            }
        }
    }

    public func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
        } catch {
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
        }
    }

    private func restartRefreshTimer() {
        refreshTimer?.invalidate()
        let interval = TimeInterval(max(1, refreshIntervalMinutes) * 60)
        refreshTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.refreshAll()
            }
        }
    }

    private func startClockTimer() {
        clockTimer?.invalidate()
        clockTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.now = Date()
            }
        }
    }

    private func loadCache() {
        guard let data = UserDefaults.standard.data(forKey: Keys.cachedSnapshots),
              let decoded = try? JSONDecoder().decode([ProviderID: ProviderQuotaSnapshot].self, from: data) else {
            return
        }
        snapshots = decoded
    }

    private func saveCache() {
        guard let data = try? JSONEncoder().encode(snapshots) else { return }
        UserDefaults.standard.set(data, forKey: Keys.cachedSnapshots)
    }
}
