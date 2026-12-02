import AppKit
import SwiftUI

public struct PopoverContentView: View {
    @ObservedObject var store: QuotaStore
    @State private var showSettings = false

    public init(store: QuotaStore) {
        self.store = store
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerView

            if showSettings {
                settingsView
            } else {
                VStack(spacing: 10) {
                    ForEach(ProviderID.allCases) { provider in
                        ProviderCardView(
                            snapshot: store.snapshot(for: provider),
                            now: store.now,
                            isSigningIn: store.signingInProviders.contains(provider),
                            onSignIn: {
                                Task { await store.signIn(provider: provider) }
                            }
                        )
                    }
                }
            }

            Divider()
            footerView
        }
        .padding(14)
        .frame(width: 340)
    }

    private var headerView: some View {
        HStack(spacing: 8) {
            Image(systemName: "gauge.with.dots.needle.67percent")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.secondary)

            Text("QuotaWatch")
                .font(.system(size: 14, weight: .semibold))

            Spacer()

            Button {
                Task { await store.refreshAll() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 12, weight: .medium))
                    .rotationEffect(.degrees(store.isRefreshing ? 360 : 0))
                    .animation(
                        store.isRefreshing
                            ? .linear(duration: 0.9).repeatForever(autoreverses: false)
                            : .default,
                        value: store.isRefreshing
                    )
            }
            .buttonStyle(.borderless)
            .help("Refresh all quotas")
            .disabled(store.isRefreshing)

            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    showSettings.toggle()
                }
            } label: {
                Image(systemName: showSettings ? "xmark.circle.fill" : "gearshape")
                    .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.borderless)
            .help(showSettings ? "Back to quotas" : "Settings")
        }
    }

    private var settingsView: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Preferences")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Menu bar style")
                        .font(.system(size: 12))
                    Spacer()
                    Picker("", selection: $store.menuBarDisplayMode) {
                        ForEach(MenuBarDisplayMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 170)
                }

                HStack {
                    Text("Auto-refresh")
                        .font(.system(size: 12))
                    Spacer()
                    Picker("", selection: $store.refreshIntervalMinutes) {
                        Text("Every 2 min").tag(2)
                        Text("Every 5 min").tag(5)
                        Text("Every 15 min").tag(15)
                        Text("Every 30 min").tag(30)
                    }
                    .labelsHidden()
                    .frame(width: 170)
                }

                Toggle(
                    "Launch at login",
                    isOn: Binding(
                        get: { store.launchAtLogin },
                        set: { store.setLaunchAtLogin($0) }
                    )
                )
                .font(.system(size: 12))
                .toggleStyle(.switch)
                .controlSize(.small)
            }
            .padding(10)
            .background(Color.primary.opacity(0.04))
            .clipShape(RoundedRectangle(cornerRadius: 8))

            Text("Reads local credentials from Claude Code Keychain, ~/.codex/auth.json, and the running Antigravity server.")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var footerView: some View {
        HStack {
            if let last = store.lastRefreshedAt {
                Text("Updated \(relativeUpdatedString(from: last, now: store.now))")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            } else {
                Text("Not yet refreshed")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button("Quit") {
                NSApplication.shared.terminate(nil)
            }
            .buttonStyle(.borderless)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
        }
    }

    private func relativeUpdatedString(from date: Date, now: Date) -> String {
        let elapsed = Int(now.timeIntervalSince(date))
        if elapsed < 45 { return "just now" }
        let mins = elapsed / 60
        if mins < 60 { return "\(mins)m ago" }
        let hours = mins / 60
        return "\(hours)h ago"
    }
}

private struct ProviderCardView: View {
    let snapshot: ProviderQuotaSnapshot
    let now: Date
    let isSigningIn: Bool
    let onSignIn: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Top row: Provider icon, name, plan badge, and status
            HStack(spacing: 6) {
                Image(systemName: snapshot.provider.symbolName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(snapshot.provider.accentColor)
                    .frame(width: 16)

                Text(snapshot.provider.displayName)
                    .font(.system(size: 13, weight: .semibold))

                if let plan = snapshot.planName, !plan.isEmpty {
                    Text(plan)
                        .font(.system(size: 10, weight: .medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(snapshot.provider.accentColor.opacity(0.14))
                        .foregroundStyle(snapshot.provider.accentColor)
                        .clipShape(Capsule())
                }

                Spacer()

                if snapshot.isStale {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                        .help(snapshot.errorMessage ?? "Showing cached data")
                }
            }

            if snapshot.hasData {
                if let weekly = snapshot.weeklyWindow {
                    QuotaWindowRow(window: weekly, now: now, isPrimary: true)
                }

                let weeklyExtras = snapshot.extraWindows.filter { $0.kind != .shortTerm }
                if !weeklyExtras.isEmpty {
                    VStack(spacing: 6) {
                        ForEach(weeklyExtras) { extra in
                            QuotaWindowRow(window: extra, now: now, isPrimary: false)
                        }
                    }
                    .padding(.top, 2)
                }

                if let error = snapshot.errorMessage, snapshot.isStale {
                    HStack(spacing: 8) {
                        Text("Cached · \(error)")
                            .font(.system(size: 10))
                            .foregroundStyle(.orange)
                            .lineLimit(2)

                        Spacer(minLength: 4)

                        if snapshot.needsSignIn {
                            signInButton
                        }
                    }
                }
            } else {
                HStack(spacing: 8) {
                    Text(snapshot.errorMessage ?? "No quota data available")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)

                    Spacer(minLength: 4)

                    if snapshot.needsSignIn {
                        signInButton
                    }
                }
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.045))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .opacity(snapshot.isStale ? 0.88 : 1.0)
    }

    @ViewBuilder
    private var signInButton: some View {
        Button(action: onSignIn) {
            HStack(spacing: 4) {
                if isSigningIn {
                    ProgressView()
                        .controlSize(.mini)
                    Text("Signing in…")
                } else {
                    Image(systemName: "person.badge.key")
                        .font(.system(size: 10))
                    Text("Sign in")
                }
            }
            .font(.system(size: 10.5, weight: .medium))
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(snapshot.provider.accentColor.opacity(0.18))
            .foregroundStyle(snapshot.provider.accentColor)
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isSigningIn)
    }
}

private struct QuotaWindowRow: View {
    let window: QuotaWindow
    let now: Date
    let isPrimary: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(window.label)
                    .font(.system(size: isPrimary ? 11.5 : 10.5, weight: isPrimary ? .medium : .regular))
                    .foregroundStyle(isPrimary ? .primary : .secondary)
                    .lineLimit(1)

                Spacer()

                Text("\(window.remainingInt)% left")
                    .font(.system(size: isPrimary ? 12 : 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(QuotaColor.forRemaining(window.remainingPercent))
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.1))

                    Capsule()
                        .fill(QuotaColor.forRemaining(window.remainingPercent))
                        .frame(width: max(4, geo.size.width * CGFloat(window.remainingPercent / 100.0)))
                }
            }
            .frame(height: isPrimary ? 6 : 4)

            if let resetsAt = window.resetsAt {
                HStack(spacing: 4) {
                    Text("Resets in \(DurationFormatter.countdown(until: resetsAt, from: now))")
                    if let clock = DurationFormatter.resetClockString(for: resetsAt, from: now) {
                        Text("· \(clock)")
                            .foregroundStyle(.tertiary)
                    }
                }
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            }
        }
    }
}
