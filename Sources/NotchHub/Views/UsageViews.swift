import SwiftUI

extension UsageWindow {
    var level: Color {
        switch usedPercentage {
        case ..<60: .green
        case ..<85: .orange
        default: .red
        }
    }

    func resetText(from now: Date = Date()) -> String {
        let seconds = max(0, Int(resetsAt.timeIntervalSince(now)))
        let days = seconds / 86_400, hours = seconds % 86_400 / 3600, minutes = seconds % 3600 / 60
        if days > 0 { return String(localized: "\(days)d \(hours)h") }
        if hours > 0 { return String(localized: "\(hours)h \(minutes)m") }
        return String(localized: "\(max(1, minutes))m")
    }
}

/// Plan usage in the panel header: "5-hour 42%  Weekly 23%". Pointing at it swaps the numbers
/// for the time until the limits reset; a five-hour limit nearly used up shows both.
struct UsageLine: View {
    let limits: UsageLimits
    @State private var hovering = false

    static let nearlyFull = 80.0

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let current = limits.current(at: context.date)
            HStack(spacing: 12) {
                if let window = current.fiveHour {
                    item(String(localized: "5-hour"), window, now: context.date)
                }
                if let window = current.sevenDay {
                    item(String(localized: "Weekly"), window, now: context.date)
                }
            }
            .font(.system(size: 11.5))
            .fixedSize()
        }
        .contentShape(Rectangle())
        .onHover { isHovering in withAnimation(.snappy(duration: 0.2)) { hovering = isHovering } }
    }

    private func item(_ title: String, _ window: UsageWindow, now: Date) -> some View {
        let sentence = String(localized: "\(title): \(percentText(window.usedPercentage)), resets in \(window.resetText(from: now))")
        return HStack(spacing: 4) {
            Text(verbatim: title).foregroundStyle(.secondary)
            if !hovering {
                Text(percentText(window.usedPercentage))
                    .fontWeight(.semibold)
                    .monospacedDigit()
                    .foregroundStyle(window.usedPercentage < 60 ? Color.white.opacity(0.9) : window.level)
                    .contentTransition(.numericText())
                    .transition(.opacity)
            }
            if hovering || window.usedPercentage >= Self.nearlyFull {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.clockwise").font(.system(size: 9, weight: .semibold))
                    Text(verbatim: window.resetText(from: now)).monospacedDigit()
                }
                .foregroundStyle(.white.opacity(hovering ? 0.9 : 0.5))
                .transition(.opacity)
            }
        }
        .help(sentence)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(sentence)
    }
}

/// "42%" in English, "%42" in Turkish.
func percentText(_ value: Double) -> String {
    String(localized: "\(Int(value.rounded()))%")
}
