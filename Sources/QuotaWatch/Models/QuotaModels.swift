import Foundation
import SwiftUI

public enum ProviderID: String, CaseIterable, Identifiable, Codable, Sendable {
    case claude
    case antigravity
    case codex

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .claude: return "Claude Code"
        case .antigravity: return "Antigravity"
        case .codex: return "Codex"
        }
    }

    public var shortCode: String {
        switch self {
        case .claude: return "C"
        case .antigravity: return "A"
        case .codex: return "X"
        }
    }

    public var symbolName: String {
        switch self {
        case .claude: return "sparkles"
        case .antigravity: return "atom"
        case .codex: return "terminal"
        }
    }

    public var accentColor: Color {
        switch self {
        case .claude: return Color(red: 0.85, green: 0.47, blue: 0.34) // Anthropic terracotta
        case .antigravity: return Color(red: 0.26, green: 0.52, blue: 0.96) // Google blue
        case .codex: return Color(red: 0.16, green: 0.68, blue: 0.54) // OpenAI emerald
        }
    }
}

public enum QuotaWindowKind: String, Codable, Sendable {
    case weekly
    case shortTerm
    case modelSpecific
}

public struct QuotaWindow: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let kind: QuotaWindowKind
    /// Remaining percentage in 0...100
    public let remainingPercent: Double
    public let resetsAt: Date?

    public init(
        id: String,
        label: String,
        kind: QuotaWindowKind,
        remainingPercent: Double,
        resetsAt: Date?
    ) {
        self.id = id
        self.label = label
        self.kind = kind
        self.remainingPercent = max(0, min(100, remainingPercent))
        self.resetsAt = resetsAt
    }

    public var remainingInt: Int {
        Int(remainingPercent.rounded())
    }
}

public struct ProviderQuotaSnapshot: Identifiable, Codable, Equatable, Sendable {
    public var id: ProviderID { provider }
    public let provider: ProviderID
    public let planName: String?
    public let weeklyWindow: QuotaWindow?
    public let shortTermWindow: QuotaWindow?
    public let extraWindows: [QuotaWindow]
    public let fetchedAt: Date
    public let errorMessage: String?
    public let isStale: Bool
    public let needsSignIn: Bool

    public init(
        provider: ProviderID,
        planName: String? = nil,
        weeklyWindow: QuotaWindow? = nil,
        shortTermWindow: QuotaWindow? = nil,
        extraWindows: [QuotaWindow] = [],
        fetchedAt: Date = Date(),
        errorMessage: String? = nil,
        isStale: Bool = false,
        needsSignIn: Bool = false
    ) {
        self.provider = provider
        self.planName = planName
        self.weeklyWindow = weeklyWindow
        self.shortTermWindow = shortTermWindow
        self.extraWindows = extraWindows
        self.fetchedAt = fetchedAt
        self.errorMessage = errorMessage
        self.isStale = isStale
        self.needsSignIn = needsSignIn
    }

    private enum CodingKeys: String, CodingKey {
        case provider, planName, weeklyWindow, shortTermWindow, extraWindows, fetchedAt, errorMessage, isStale, needsSignIn
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.provider = try c.decode(ProviderID.self, forKey: .provider)
        self.planName = try c.decodeIfPresent(String.self, forKey: .planName)
        self.weeklyWindow = try c.decodeIfPresent(QuotaWindow.self, forKey: .weeklyWindow)
        self.shortTermWindow = try c.decodeIfPresent(QuotaWindow.self, forKey: .shortTermWindow)
        self.extraWindows = try c.decodeIfPresent([QuotaWindow].self, forKey: .extraWindows) ?? []
        self.fetchedAt = try c.decodeIfPresent(Date.self, forKey: .fetchedAt) ?? Date()
        self.errorMessage = try c.decodeIfPresent(String.self, forKey: .errorMessage)
        self.isStale = try c.decodeIfPresent(Bool.self, forKey: .isStale) ?? false
        self.needsSignIn = try c.decodeIfPresent(Bool.self, forKey: .needsSignIn) ?? false
    }

    /// Primary headline window shown in the menu bar (prefers weekly, falls back to short-term or first extra).
    public var headlineWindow: QuotaWindow? {
        weeklyWindow ?? shortTermWindow ?? extraWindows.first
    }

    public var hasData: Bool {
        weeklyWindow != nil || shortTermWindow != nil || !extraWindows.isEmpty
    }

    public func markedStale(withError message: String, needsSignIn: Bool = false) -> ProviderQuotaSnapshot {
        ProviderQuotaSnapshot(
            provider: provider,
            planName: planName,
            weeklyWindow: weeklyWindow,
            shortTermWindow: shortTermWindow,
            extraWindows: extraWindows,
            fetchedAt: fetchedAt,
            errorMessage: message,
            isStale: true,
            needsSignIn: needsSignIn
        )
    }
}

public enum QuotaColor {
    public static func forRemaining(_ percent: Double) -> Color {
        switch percent {
        case 50...: return .green
        case 20..<50: return .orange
        default: return .red
        }
    }
}

public enum DurationFormatter {
    /// Formats remaining duration until `targetDate` (e.g., "3d 14h", "4h 22m", "18m", "Resetting...").
    public static func countdown(until targetDate: Date?, from now: Date = Date()) -> String {
        guard let targetDate else { return "—" }
        let seconds = Int(targetDate.timeIntervalSince(now))
        if seconds <= 0 {
            return "Resetting…"
        }
        let days = seconds / 86_400
        let hours = (seconds % 86_400) / 3_600
        let minutes = (seconds % 3_600) / 60

        if days > 0 {
            return hours > 0 ? "\(days)d \(hours)h" : "\(days)d"
        } else if hours > 0 {
            return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h"
        } else if minutes > 0 {
            return "\(minutes)m"
        } else {
            return "<1m"
        }
    }

    /// Formats the exact local reset time (e.g., "Thu 09:00" or "Today 19:30").
    public static func resetClockString(for targetDate: Date?, from now: Date = Date()) -> String? {
        guard let targetDate else { return nil }
        let calendar = Calendar.current
        let formatter = DateFormatter()
        formatter.locale = Locale.current
        if calendar.isDate(targetDate, inSameDayAs: now) {
            formatter.dateFormat = "HH:mm"
            return "Today \(formatter.string(from: targetDate))"
        } else if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
                  calendar.isDate(targetDate, inSameDayAs: tomorrow) {
            formatter.dateFormat = "HH:mm"
            return "Tomorrow \(formatter.string(from: targetDate))"
        } else {
            formatter.dateFormat = "EEE HH:mm"
            return formatter.string(from: targetDate)
        }
    }

    /// Parses ISO 8601 timestamps with or without fractional seconds.
    public static func parseISO8601(_ string: String?) -> Date? {
        guard let string, !string.isEmpty else { return nil }
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFrac.date(from: string) {
            return date
        }
        let basic = ISO8601DateFormatter()
        basic.formatOptions = [.withInternetDateTime]
        return basic.date(from: string)
    }
}
