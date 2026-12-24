import AppKit
import Observation
import SwiftUI

enum NotchTab: String, CaseIterable, Identifiable {
    case claude, shelf, clipboard, capture
    var id: Self { self }

    var title: String {
        switch self {
        case .claude: "Claude"
        case .shelf: String(localized: "Shelf")
        case .clipboard: String(localized: "Clipboard")
        case .capture: String(localized: "Capture")
        }
    }

    var symbol: String {
        switch self {
        case .claude: "sparkle"
        case .shelf: "tray.full"
        case .clipboard: "doc.on.clipboard"
        case .capture: "camera.viewfinder"
        }
    }
}

/// Something that briefly shows itself without the pointer.
enum PeekReason: Equatable {
    /// A permission request: opens the panel, since it needs an answer.
    case permission
    /// Opened from the desktop mascot; stays a while for the pointer to arrive.
    case summoned
    /// A session finished: "✓ <project> done" right of the notch.
    case claudeDone(String)
    /// A session asked something and waits for the answer: "? <project> asks you".
    case question(String)
    /// Text copied in another app.
    case copied(String)
    /// A new screenshot (its path) or download (its name) landed on the shelf.
    case screenshot(String)
    case downloaded(String)
    /// Five-hour plan usage reached this percentage.
    case usage(Int)
    /// A screenshot went to the clipboard, or a recording was saved and copied.
    case captured(video: Bool)

    var opensPanel: Bool { self == .permission || self == .summoned }

    /// Announcements about one session; several in a row are shown one after another.
    var isAnnouncement: Bool {
        switch self {
        case .claudeDone, .question: true
        default: false
        }
    }

    var duration: Duration {
        switch self {
        case .copied, .captured: .milliseconds(1600)
        case .claudeDone: .seconds(3)
        case .question: .seconds(4)
        case .screenshot, .downloaded: .milliseconds(3500)
        case .permission, .usage: .seconds(4)
        case .summoned: .seconds(6)
        }
    }

    /// The words beside the icon: short and complete, so they never need cutting.
    var title: String? {
        switch self {
        case .claudeDone(let label), .question(let label): label
        case .copied: String(localized: "Copied")
        case .screenshot: String(localized: "Screenshot")
        case .downloaded(let name): name.count <= 22 ? name : String(localized: "Downloaded file")
        case .usage(let percent): String(localized: "5-hour limit \(percent)% used")
        case .captured(let video): video ? String(localized: "Recording copied") : String(localized: "Screenshot copied")
        case .permission, .summoned: nil
        }
    }

    /// Nothing for Claude's announcements: the icon already says done or question, the name says where.
    var detail: String? {
        switch self {
        case .claudeDone, .question: nil
        case .copied(let text): ClipboardKind.detect(text).name
        case .screenshot, .downloaded: String(localized: "on the shelf")
        case .usage, .captured, .permission, .summoned: nil
        }
    }

    /// Width of the activity's wing right of the notch, measured from its words. Nothing goes on
    /// the left: app menus reach the notch there.
    var wingWidth: CGFloat {
        guard let title else { return 30 }
        func width(_ text: String, _ font: NSFont) -> CGFloat { ceil((text as NSString).size(withAttributes: [.font: font]).width) }
        var total = width(title, .systemFont(ofSize: 11.5, weight: .semibold))
        if let detail { total += 6 + width(detail, .systemFont(ofSize: 11)) }
        // Leading padding, icon and its spacing, trailing padding and the top-corner ear.
        return total + 6 + 26 + 10 + 6 + 4
    }
}

/// What is being dragged over the notch.
enum DragKind: Equatable {
    case files, text
}

/// UI state of the notch: closed, a compact activity, or open.
@MainActor @Observable
final class NotchModel {
    enum Presentation: Equatable { case closed, compact, open }

    let claude: ClaudeStore
    let shelf: Shelf
    let clipboard: ClipboardHistory
    let capture: ScreenCapture

    var notchSize = CGSize(width: 185, height: 32)
    private(set) var presentation: Presentation = .closed
    private(set) var tab: NotchTab = .claude
    private var lastUserTab: NotchTab = .claude
    /// Measured size of the open panel, used for hit testing.
    var openSize = CGSize(width: NotchModel.openWidth, height: 160)
    /// The pointer rests on the closed notch and it is about to open.
    var isHoverPrimed = false
    /// A drag with files or text is near the notch; the panel shows drop zones.
    var drag: DragKind?
    private(set) var peek: PeekReason?
    /// The latest thing a Claude session wanted known and how many there have been. Set even
    /// when the notch shows nothing (panel open, another peek), so the mascot can always say it.
    private(set) var announcement: PeekReason?
    private(set) var announcements = 0
    private var queuedPeeks: [PeekReason] = []
    /// Bumped when something lands on the notch; drives a small bounce.
    private(set) var dropCount = 0

    static let openWidth: CGFloat = 640
    static let maxOpenHeight: CGFloat = 470

    private var peekTask: Task<Void, Never>?

    init(claude: ClaudeStore, shelf: Shelf, clipboard: ClipboardHistory, capture: ScreenCapture = ScreenCapture()) {
        self.claude = claude
        self.shelf = shelf
        self.clipboard = clipboard
        self.capture = capture
    }

    var isOpen: Bool { presentation == .open }
    var isPeeking: Bool { peek != nil }

    /// Something keeps the panel open regardless of the pointer.
    var isPinnedOpen: Bool { shelf.isSharing || drag != nil }

    /// Wing width of the current compact activity.
    var compactWingWidth: CGFloat { peek?.wingWidth ?? 150 }

    func select(_ tab: NotchTab) {
        self.tab = tab
        lastUserTab = tab
    }

    func open(tab requested: NotchTab? = nil) {
        peekTask?.cancel()
        peek = nil
        isHoverPrimed = false
        if presentation != .open { tab = requested ?? defaultTab }
        else if let requested { tab = requested }
        presentation = .open
        queuedPeeks.removeAll()
        claude.markSeen()
    }

    func close() {
        guard !isPinnedOpen else { return }
        peekTask?.cancel()
        peek = nil
        presentation = .closed
    }

    /// Shows a peek for a few seconds. Never interrupts a panel the user opened,
    /// and a compact activity never replaces an open peek.
    func showPeek(_ reason: PeekReason, hovering: Bool) {
        // Copies, screenshots and downloads take the notch over; an old "done" check would only linger.
        switch reason {
        case .copied, .screenshot, .downloaded: claude.markFinishedSeen()
        default: break
        }
        if reason.isAnnouncement || reason == .permission {
            announcement = reason
            announcements += 1
        }
        // Several sessions can finish or ask together: announce each one in turn.
        if reason.isAnnouncement, peek?.isAnnouncement == true { queuedPeeks.append(reason); return }
        guard !hovering, drag == nil else { return }
        if presentation == .open && peek == nil { return }
        if let current = peek, current.opensPanel, !reason.opensPanel { return }

        peekTask?.cancel()
        peek = reason
        if reason.opensPanel {
            tab = .claude
            presentation = .open
            claude.markSeen()
        } else {
            presentation = .compact
        }
        peekTask = Task { [weak self] in
            try? await Task.sleep(for: reason.duration)
            guard !Task.isCancelled, let self, self.peek == reason else { return }
            self.endPeek()
        }
    }

    /// The pointer entered during a peek: keep it open like a normal hover.
    func adoptPeekAsHover() {
        guard peek != nil else { return }
        peekTask?.cancel()
        peek = nil
        presentation = .open
        claude.markSeen()
    }

    func noteDrop() {
        dropCount += 1
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
    }

    /// Peeks end with the same springs as a hover, never with a cut.
    private func endPeek() {
        if !queuedPeeks.isEmpty, presentation == .compact {
            peek = nil
            withAnimation(.notchActivity) { showPeek(queuedPeeks.removeFirst(), hovering: false) }
            return
        }
        queuedPeeks.removeAll()
        withAnimation(.notchClose) {
            peek = nil
            if !isPinnedOpen { presentation = .closed }
        }
    }

    /// Claude while it needs you or was busy lately, else the tab the user last picked.
    private var defaultTab: NotchTab {
        if !claude.pending.isEmpty { return .claude }
        // Recording: the stop button is what you came for.
        if capture.isRecording { return .capture }
        if let last = claude.lastEventAt, Date().timeIntervalSince(last) < 5 * 60 { return .claude }
        return lastUserTab
    }
}
