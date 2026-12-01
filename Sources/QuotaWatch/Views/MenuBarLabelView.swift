import SwiftUI

public struct MenuBarLabelView: View {
    @ObservedObject var store: QuotaStore

    public init(store: QuotaStore) {
        self.store = store
    }

    public var body: some View {
        switch store.menuBarDisplayMode {
        case .iconOnly:
            Image(systemName: lowestPercentIcon)
                .symbolRenderingMode(.hierarchical)
        case .compactPercentages:
            HStack(spacing: 4) {
                Text(summaryString)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
            }
        }
    }

    private var summaryString: String {
        ProviderID.allCases.map { provider in
            let snap = store.snapshot(for: provider)
            if let headline = snap.headlineWindow {
                return "\(provider.shortCode) \(headline.remainingInt)%"
            } else {
                return "\(provider.shortCode) —"
            }
        }
        .joined(separator: " · ")
    }

    private var lowestPercentIcon: String {
        let percentages = ProviderID.allCases.compactMap { store.snapshot(for: $0).headlineWindow?.remainingPercent }
        guard let lowest = percentages.min() else { return "gauge.with.dots.needle.50percent" }
        switch lowest {
        case 67...: return "gauge.with.dots.needle.100percent"
        case 34..<67: return "gauge.with.dots.needle.50percent"
        case 1..<34: return "gauge.with.dots.needle.33percent"
        default: return "gauge.with.dots.needle.0percent"
        }
    }
}
