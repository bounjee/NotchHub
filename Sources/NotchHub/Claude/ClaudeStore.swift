import Foundation
import Observation

enum SessionStatus: Equatable, Sendable {
    case idle, working, needsApproval, waitingForUser, done, error
}

struct ClaudeSession: Identifiable, Equatable {
    let id: String
    var label: String
    var status: SessionStatus = .idle
    var currentTool: String?
    var lastMessage: String?
    var statusSince = Date()
    var lastEventAt = Date()
    var terminal: TerminalLocation?
    /// When the current turn started working, and how many tools it used.
    var workStartedAt: Date?
    var toolUses = 0
    /// Shells still running in the background after the turn finished.
    var backgroundTasks = 0
    /// Agents still running after the turn finished; the session keeps working through them.
    var backgroundAgents = 0
    /// Claude stopped in the middle of a turn for an answer (a question, a plan, a dialog),
    /// as opposed to a finished turn whose reply ends with a question.
    var blocksTurn = false
    /// Claude Code's process, to notice a terminal that was closed or killed.
    var pid: pid_t?
    /// A finished (or failed) turn the user has not looked at yet.
    var unseen = false

    /// Claude Code and the desktop app run quick helper sessions (titles, suggestions) that
    /// also send hooks. A turn counts as real work if it used a tool or took a few seconds.
    /// A question nobody has looked at yet, or one that holds the turn up.
    var asksForAttention: Bool { status == .waitingForUser && (unseen || blocksTurn) }

    func didRealWork(at now: Date) -> Bool {
        toolUses > 0 || now.timeIntervalSince(workStartedAt ?? now) >= ClaudeStore.minimumWork
    }
}

/// What the closed notch shows: the most urgent kind of activity and how many sessions have it.
struct ClosedIndicator: Equatable {
    var kind: SessionStatus
    var count: Int
}

/// Plan usage from Claude Code's status line (Pro/Max only).
struct UsageLimits: Equatable, Codable {
    var fiveHour: UsageWindow?
    var sevenDay: UsageWindow?

    /// Windows whose reset time has passed no longer mean anything.
    func current(at now: Date = Date()) -> UsageLimits {
        UsageLimits(
            fiveHour: fiveHour.flatMap { $0.resetsAt > now ? $0 : nil },
            sevenDay: sevenDay.flatMap { $0.resetsAt > now ? $0 : nil }
        )
    }

    var isEmpty: Bool { fiveHour == nil && sevenDay == nil }
}

enum PermissionDecision: Sendable {
    case allow, allowAlways, deny, none
}

/// The open hook connection waiting for a PermissionRequest decision.
protocol PermissionReplying: AnyObject, Sendable {
    func reply(_ line: Data)
}

struct PendingPermission: Identifiable {
    let id = UUID()
    let sessionID: String
    let toolName: String
    let toolInputKey: String?
    let summary: String
    var toolUseID: String?
    let suggestions: Data?
    let responder: PermissionReplying
    let createdAt = Date()
}

@MainActor @Observable
final class ClaudeStore {
    private(set) var sessions: [String: ClaudeSession] = [:]
    private(set) var pending: [PendingPermission] = []
    private(set) var lastEventAt: Date?
    /// The most urgent status across sessions, used by the closed notch.
    /// Stored (not computed) so views that read it only update when it actually changes.
    private(set) var headlineStatus: SessionStatus?
    /// Closed-notch summary across sessions; nil when there is nothing worth showing.
    private(set) var indicator: ClosedIndicator?
    /// Whether our hooks are in ~/.claude/settings.json; kept here so views never read the file.
    var hooksInstalled = false
    private(set) var limits = UsageLimits()

    /// Five-hour usage levels that earn a heads-up, once per window.
    static let usageWarnings: [Double] = [80, 95]
    private let limitsURL: URL?

    init(limitsURL: URL? = nil) {
        self.limitsURL = limitsURL
        if let limitsURL, let data = try? Data(contentsOf: limitsURL),
           let saved = try? JSONDecoder().decode(UsageLimits.self, from: data) {
            limits = saved.current()
        }
    }

    static var defaultLimitsURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/NotchHub/usage.json")
    }

    /// Called when the panel should briefly open by itself.
    var onPeek: ((PeekReason) -> Void)?
    /// Called when the status line reports a Claude Code version not seen before.
    var onClaudeVersion: ((String) -> Void)?
    private var claudeVersion: String?

    static let doneLifetime: TimeInterval = 60 * 60
    /// How long the notch's green check for unseen finished work stays.
    static let checkLifetime: TimeInterval = 5 * 60
    nonisolated static let minimumWork: TimeInterval = 4
    /// Sessions that went quiet and whose process is unknown are assumed closed after this.
    static let staleLifetime: TimeInterval = 30 * 60
    /// A long build sends no events, so a working session whose process lives is kept longer.
    static let liveLifetime: TimeInterval = 3 * 60 * 60

    /// Recent PreToolUse calls per session, used to find the `tool_use_id` of a permission request.
    private(set) var recentToolUses: [String: [(name: String, inputKey: String?, id: String)]] = [:]
    /// Questions asked in the Claude app's wrap-up box this turn, per session; the turn ends on them.
    private(set) var pendingAsks: [String: String] = [:]
    /// Tool calls that already finished; their ids must never be given to a new request.
    private var finishedToolUseIDs: [String] = []
    /// Sessions run by `claude -p`, with their last event; their events are ignored.
    private(set) var headlessSessions: [String: Date] = [:]

    /// Most urgent first: waiting on you, working, then the most recently finished.
    var sortedSessions: [ClaudeSession] {
        sessions.values.sorted { a, b in
            let (ra, rb) = (Self.urgency(a.status), Self.urgency(b.status))
            if ra != rb { return ra < rb }
            // Working sessions keep their place (newest turn first) instead of reshuffling.
            if a.status == .working { return (a.workStartedAt ?? a.statusSince) > (b.workStartedAt ?? b.statusSince) }
            return a.statusSince > b.statusSince
        }
    }

    /// "my-app · Working" for one session, "2 working · 1 done" for several, most urgent first.
    var statusSummary: String? {
        let all = sortedSessions
        guard let first = all.first else { return nil }
        if all.count == 1 { return "\(Self.shortLabel(first.label)) · \(first.status.title)" }
        var counts: [SessionStatus: Int] = [:]
        for session in all { counts[session.status, default: 0] += 1 }
        return counts.keys.sorted { Self.urgency($0) < Self.urgency($1) }
            .map { "\(counts[$0]!) \($0.title.localizedLowercase)" }
            .joined(separator: " · ")
    }

    static func urgency(_ status: SessionStatus) -> Int {
        switch status {
        case .needsApproval: 0
        case .waitingForUser: 1
        case .working: 2
        case .error: 3
        case .done: 4
        case .idle: 5
        }
    }

    private func refreshHeadline() {
        let statuses = Set(sessions.values.map(\.status))
        let asking = sessions.values.contains(where: \.asksForAttention)
        let headline: SessionStatus? = statuses.contains(.needsApproval) ? .needsApproval
            : asking ? .waitingForUser
            : [SessionStatus.working, .waitingForUser, .error, .done].first { statuses.contains($0) }
        if headline != headlineStatus { headlineStatus = headline }

        func count(_ match: (ClaudeSession) -> Bool) -> Int { sessions.values.filter(match).count }
        let approvals = count { $0.status == .needsApproval }
        let working = count { $0.status == .working }
        // A question outranks work going on elsewhere; once seen, a finished turn's question rests.
        let waiting = count(\.asksForAttention)
        let failed = count { $0.status == .error && $0.unseen }
        let finished = count { $0.status == .done && $0.unseen }
        let next: ClosedIndicator? =
            approvals > 0 ? ClosedIndicator(kind: .needsApproval, count: approvals)
            : waiting > 0 ? ClosedIndicator(kind: .waitingForUser, count: waiting)
            : working > 0 ? ClosedIndicator(kind: .working, count: working)
            : failed > 0 ? ClosedIndicator(kind: .error, count: failed)
            : finished > 0 ? ClosedIndicator(kind: .done, count: finished)
            : nil
        if next != indicator { indicator = next }
    }

    /// Something else happened in the notch: the green check for finished work steps aside.
    /// Errors keep their warning until the panel is opened.
    func markFinishedSeen() {
        let finished = sessions.keys.filter { sessions[$0]?.status == .done && sessions[$0]?.unseen == true }
        guard !finished.isEmpty else { return }
        for id in finished { sessions[id]?.unseen = false }
        refreshHeadline()
    }

    /// The panel was opened: finished turns count as seen.
    func markSeen() {
        guard sessions.values.contains(where: \.unseen) else { return }
        for id in sessions.keys where sessions[id]?.unseen == true { sessions[id]?.unseen = false }
        refreshHeadline()
    }

    func handle(_ event: HookEvent, responder: PermissionReplying? = nil, now: Date = Date()) {
        if event.isStatusLine {
            updateLimits(event, now: now)
            locateTerminal(event)
            if let version = event.claudeVersion, version != claudeVersion {
                claudeVersion = version
                onClaudeVersion?(version)
            }
            return
        }
        if event.isHeadless || headlessSessions[event.sessionID] != nil { headlessSessions[event.sessionID] = now }
        if headlessSessions[event.sessionID] != nil {
            // Never leave a hook waiting, and forget anything shown before we knew.
            responder?.reply(Self.replyLine(.none, suggestions: nil))
            if sessions.removeValue(forKey: event.sessionID) != nil { refreshHeadline() }
            if event.name == "SessionEnd" { headlessSessions[event.sessionID] = nil }
            return
        }
        defer { refreshHeadline() }
        defer { locateTerminal(event) }
        defer {
            log.debug("hook \(event.name, privacy: .public) session=\(String(event.sessionID.prefix(8)), privacy: .public) label=\(self.sessions[event.sessionID]?.label ?? "-", privacy: .public) type=\(event.notificationType ?? "-", privacy: .public) pending=\(self.pending.count) status=\(String(describing: self.sessions[event.sessionID]?.status), privacy: .public)")
        }
        lastEventAt = now
        let sid = event.sessionID

        switch event.name {
        case "SessionStart":
            // Compaction restarts the session in the middle of a turn, and as an async hook this
            // event can come after the first prompt: neither may wipe a turn under way.
            if let status = sessions[sid]?.status,
               event.source == "compact" || [.working, .needsApproval, .waitingForUser].contains(status) {
                touch(sid, now)
                return
            }
            sessions[sid] = ClaudeSession(id: sid, label: label(for: event), statusSince: now, lastEventAt: now)

        case "UserPromptSubmit":
            resolvePending(in: sid, with: .none)
            pendingAsks[sid] = nil
            update(sid, event, now) {
                $0.status = .working
                $0.currentTool = nil
                $0.backgroundTasks = 0
                $0.backgroundAgents = 0
            }

        case "PreToolUse":
            if let name = event.toolName, let id = event.toolUseID {
                var list = recentToolUses[sid, default: []]
                list.append((name, event.toolInputKey, id))
                recentToolUses[sid] = Array(list.suffix(16))
                // Async hooks may deliver PreToolUse after its PermissionRequest; that request
                // has no id yet, or got the id of an earlier identical call that already finished.
                if let index = pending.firstIndex(where: {
                    $0.sessionID == sid && $0.toolName == name && $0.toolInputKey == event.toolInputKey
                        && ($0.toolUseID == nil || finishedToolUseIDs.contains($0.toolUseID!))
                }) {
                    pending[index].toolUseID = id
                }
            }
            // A background agent's tools must not put a finished or waiting session back to work.
            if event.isSubagent, let status = sessions[sid]?.status, status != .working, status != .needsApproval {
                touch(sid, now)
                return
            }
            if let question = event.askedQuestion { pendingAsks[sid] = question }
            if let name = event.toolName, Self.questionTools.contains(name) {
                askUser(sid, event, now)
                return
            }
            update(sid, event, now) {
                $0.status = self.hasPending(sid) ? .needsApproval : .working
                $0.currentTool = Self.toolLine(event)
            }

        case "PermissionRequest":
            guard let responder else { return }
            let name = event.toolName ?? "?"
            // A question or a plan needs a real answer, which only the terminal can give.
            if Self.questionTools.contains(name) {
                responder.reply(Self.replyLine(.none, suggestions: nil))
                if sessions[sid]?.status != .waitingForUser { askUser(sid, event, now) }
                else { sessions[sid]?.blocksTurn = true }
                return
            }
            let taken = Set(pending.compactMap(\.toolUseID))
            let match = recentToolUses[sid]?.last {
                $0.name == name && $0.inputKey == event.toolInputKey && !taken.contains($0.id) && !finishedToolUseIDs.contains($0.id)
            }
            pending.append(PendingPermission(
                sessionID: sid, toolName: name, toolInputKey: event.toolInputKey,
                summary: event.toolSummary ?? "", toolUseID: match?.id,
                suggestions: event.permissionSuggestions, responder: responder
            ))
            update(sid, event, now) { $0.status = .needsApproval; $0.currentTool = Self.toolLine(event) }
            onPeek?(.permission)

        case "PostToolUse", "PostToolUseFailure":
            // The tool ran, so any matching request was answered in the terminal.
            if let index = pending.firstIndex(where: { $0.sessionID == sid && matches($0, event) }) {
                let request = pending.remove(at: index)
                request.responder.reply(Self.replyLine(.none, suggestions: nil))
            }
            if let id = event.toolUseID {
                recentToolUses[sid]?.removeAll { $0.id == id }
                finishedToolUseIDs = Array((finishedToolUseIDs + [id]).suffix(64))
            }
            // A late async PostToolUse must not revive a turn that ended; only an answered
            // question that held the turn up goes back to work.
            if let session = sessions[sid] {
                let ended = [.done, .error, .idle].contains(session.status)
                    || (session.status == .waitingForUser && (!session.blocksTurn || event.isSubagent))
                if ended { touch(sid, now); return }
            }
            update(sid, event, now) { $0.status = self.hasPending(sid) ? .needsApproval : .working }

        case "Notification":
            guard sessions[sid]?.status == .working else { touch(sid, now); return }
            switch event.notificationType {
            case "agent_needs_input", "elicitation_dialog", "permission_prompt":
                // `permission_prompt` without a PermissionRequest is a dialog hooks never see
                // (a sandboxed command's network access); the terminal is waiting all the same.
                askUser(sid, event, now)
            case "idle_prompt" where sessions[sid]?.backgroundAgents == 0:
                // Claude sits at its prompt although no Stop came: the turn was interrupted.
                endInterruptedTurn(sid, event, now)
            default:
                touch(sid, now)
            }

        case "Interrupt":
            resolvePending(in: sid, with: .none)
            endInterruptedTurn(sid, event, now)

        case "Stop":
            resolvePending(in: sid, with: .none)
            let worked = sessions[sid]?.didRealWork(at: now) ?? false
            // A turn that ends on a question is waiting for the user, not done.
            let boxQuestion = pendingAsks.removeValue(forKey: sid)
            let asks = boxQuestion != nil || Self.asksQuestion(event.lastAssistantMessage ?? "")
            // A shell left running (a dev server, a watcher) does not keep the turn from being
            // done. Agents do: they are the work, and Claude picks it up again when they finish.
            let agents = event.backgroundAgentCount
            update(sid, event, now) {
                $0.status = asks ? .waitingForUser : agents > 0 ? .working : .done
                $0.currentTool = asks ? boxQuestion
                    : agents > 0 ? (agents == 1 ? String(localized: "1 agent working in the background")
                        : String(localized: "\(agents) agents working in the background")) : nil
                $0.backgroundTasks = event.backgroundTaskCount
                $0.backgroundAgents = agents
                if let message = event.lastAssistantMessage, !message.isEmpty { $0.lastMessage = message }
                if asks || (worked && agents == 0) { $0.unseen = true }
            }
            let label = Self.shortLabel(sessions[sid]?.label ?? "Claude")
            if asks { onPeek?(.question(label)) }
            else if worked, agents == 0 { onPeek?(.claudeDone(label)) }

        case "StopFailure":
            resolvePending(in: sid, with: .none)
            update(sid, event, now) {
                $0.status = .error
                $0.currentTool = nil
                $0.unseen = true
                $0.lastMessage = event.lastAssistantMessage ?? event.errorMessage ?? $0.lastMessage
            }

        case "SessionEnd":
            resolvePending(in: sid, with: .none)
            recentToolUses[sid] = nil
            pendingAsks[sid] = nil
            // `claude -p` ends right after Stop; keep its answer visible until it expires,
            // but let helper sessions that never really worked disappear.
            if let session = sessions[sid], session.status == .done, session.didRealWork(at: session.statusSince) {
                break
            }
            sessions[sid] = nil

        default:
            break
        }
    }

    private func updateLimits(_ event: HookEvent, now: Date) {
        guard event.fiveHour != nil || event.sevenDay != nil else { return }
        let previous = limits.current(at: now).fiveHour
        var updated = limits
        if let window = event.fiveHour { updated.fiveHour = window }
        if let window = event.sevenDay { updated.sevenDay = window }
        guard updated != limits else { return }
        limits = updated

        if let window = updated.fiveHour {
            // A new window starts from zero, so compare only within the same one.
            let before = previous?.resetsAt == window.resetsAt ? previous!.usedPercentage : 0
            if let crossed = Self.usageWarnings.last(where: { before < $0 && window.usedPercentage >= $0 }) {
                onPeek?(.usage(Int(crossed)))
            }
        }
        if let limitsURL, let data = try? JSONEncoder().encode(updated) {
            try? FileManager.default.createDirectory(at: limitsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: limitsURL, options: .atomic)
        }
    }

    private func locateTerminal(_ event: HookEvent) {
        guard var session = sessions[event.sessionID], session.terminal == nil || session.pid == nil else { return }
        // Tool events skip the process walk to stay cheap; do it once here if still unknown.
        let ancestors = event.ancestors.isEmpty ? event.parentPID.map { ProcessTree.ancestors(of: $0) } ?? [] : event.ancestors
        guard !ancestors.isEmpty else { return }
        if session.pid == nil { session.pid = ProcessTree.claudePID(ancestors) }
        if session.terminal == nil { session.terminal = TerminalJump.locate(ancestors: ancestors, cwd: event.cwd) }
        if session != sessions[event.sessionID] { sessions[event.sessionID] = session }
    }

    /// For tests: there is no Claude Code process behind their events.
    func setPID(_ pid: pid_t, for id: ClaudeSession.ID) { sessions[id]?.pid = pid }

    func jumpToTerminal(_ id: ClaudeSession.ID) {
        guard let location = sessions[id]?.terminal else { return }
        TerminalJump.jump(to: location)
    }

    /// Answers a pending request from the panel.
    func answer(_ id: PendingPermission.ID, _ decision: PermissionDecision, now: Date = Date()) {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return }
        let request = pending.remove(at: index)
        defer { refreshHeadline() }
        log.debug("answered \(String(describing: decision), privacy: .public)")
        request.responder.reply(Self.replyLine(decision, suggestions: request.suggestions))
        if var session = sessions[request.sessionID], session.status == .needsApproval, !hasPending(request.sessionID) {
            session.status = .working
            session.statusSince = now
            sessions[request.sessionID] = session
        }
    }

    /// The hook process went away (answered in the terminal, cancelled or timed out).
    func responderClosed(_ responder: PermissionReplying) {
        guard let index = pending.firstIndex(where: { $0.responder === responder }) else { return }
        let request = pending.remove(at: index)
        defer { refreshHeadline() }
        log.debug("hook connection closed, request dropped")
        if var session = sessions[request.sessionID], session.status == .needsApproval, !hasPending(request.sessionID) {
            session.status = .working
            sessions[request.sessionID] = session
        }
    }

    func removeExpiredSessions(now: Date = Date(), isAlive: (pid_t) -> Bool = ProcessTree.isAlive) {
        defer { refreshHeadline() }
        // The notch's check fades after a few minutes; the session stays listed for an hour.
        for (id, session) in sessions where session.status == .done && session.unseen
            && now.timeIntervalSince(session.statusSince) >= Self.checkLifetime {
            sessions[id]?.unseen = false
        }
        sessions = sessions.filter { _, session in
            // How a turn ended stays readable for an hour, even after its terminal is closed.
            if session.status == .done || session.status == .error {
                return now.timeIntervalSince(session.statusSince) < Self.doneLifetime
            }
            let quiet = now.timeIntervalSince(session.lastEventAt)
            guard let pid = session.pid else { return session.status == .needsApproval || quiet < Self.staleLifetime }
            // Closed or killed without a SessionEnd: gone right away. Still there: a long build
            // or an unanswered question is quiet, not over.
            guard isAlive(pid) else { return false }
            if session.status == .needsApproval { return true }
            return quiet < (session.status == .idle ? Self.staleLifetime : Self.liveLifetime)
        }
        // Requests of sessions that are gone would otherwise keep the notch glowing.
        for sid in Set(pending.map(\.sessionID)) where sessions[sid] == nil { resolvePending(in: sid, with: .none) }
        // Sessions killed without SessionEnd leave bookkeeping behind; drop it with them.
        recentToolUses = recentToolUses.filter { sessions[$0.key] != nil }
        pendingAsks = pendingAsks.filter { sessions[$0.key] != nil }
        headlessSessions = headlessSessions.filter { now.timeIntervalSince($0.value) < Self.staleLifetime }
    }

    func dismiss(_ id: ClaudeSession.ID) {
        defer { refreshHeadline() }
        resolvePending(in: id, with: .none)
        sessions[id] = nil
        recentToolUses[id] = nil
        pendingAsks[id] = nil
    }

    // MARK: - Helpers

    nonisolated static func replyLine(_ decision: PermissionDecision, suggestions: Data?) -> Data {
        var object: [String: Any]
        switch decision {
        case .allow: object = ["decision": "allow"]
        case .allowAlways:
            object = ["decision": "allow"]
            if let suggestions, let updates = try? JSONSerialization.jsonObject(with: suggestions) as? [Any] {
                object["updatedPermissions"] = rulesOnly(updates)
            }
        case .deny: object = ["decision": "deny"]
        case .none: object = ["decision": "none"]
        }
        var data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data(#"{"decision":"none"}"#.utf8)
        data.append(0x0A)
        return data
    }

    /// "Always allow" saves the suggested rules. Suggestions can also switch the whole session's
    /// permission mode; that is sent only when there is no rule to save instead.
    nonisolated static func rulesOnly(_ updates: [Any]) -> [Any] {
        let rules = updates.filter { (($0 as? [String: Any])?["type"] as? String) != "setMode" }
        return rules.isEmpty ? updates : rules
    }

    /// A session's name short enough for the notch and the mascot's bubble: whole words up to
    /// `max` characters ("NotchHub macOS uygulaması" -> "NotchHub macOS"), never cut with "…".
    nonisolated static func shortLabel(_ label: String, max: Int = 16) -> String {
        guard label.count > max else { return label }
        var result = ""
        for word in label.split(separator: " ") {
            let next = result.isEmpty ? String(word) : result + " " + word
            if next.count > max { break }
            result = next
        }
        // A single word longer than the limit keeps its start.
        return result.isEmpty ? String(label.prefix(max)) : result
    }

    /// Tools that stop and wait for the user's answer in the terminal.
    nonisolated static let questionTools: Set<String> = ["AskUserQuestion", "ExitPlanMode"]

    /// Whether a reply ends by asking the user something: its last line ends with a question mark.
    nonisolated static func asksQuestion(_ message: String) -> Bool {
        // Prose only: a code block's last line is not the reply asking anything.
        var inCode = false
        var prose: [String] = []
        for line in message.components(separatedBy: .newlines).map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if line.hasPrefix("```") { inCode.toggle(); continue }
            if !inCode, !line.isEmpty { prose.append(line) }
        }
        guard let last = prose.last else { return false }
        let stripped = last.trimmingCharacters(in: CharacterSet(charactersIn: "*_)\"'”’`. ").union(.whitespaces))
        return stripped.hasSuffix("?") || stripped.hasSuffix("？")
    }

    /// The turn stopped without finishing (Esc, a denied permission): back at the prompt.
    private func endInterruptedTurn(_ sid: String, _ event: HookEvent, _ now: Date) {
        pendingAsks[sid] = nil
        update(sid, event, now) {
            $0.status = .idle
            $0.currentTool = nil
            $0.backgroundAgents = 0
        }
    }

    /// Claude asked a question (or showed a plan) and waits for the answer in the terminal.
    private func askUser(_ sid: String, _ event: HookEvent, _ now: Date) {
        let question = event.toolName == "ExitPlanMode" ? String(localized: "Plan ready for your review")
            : event.toolName == nil ? String(localized: "Needs an answer in the terminal") : event.toolSummary
        update(sid, event, now) {
            $0.status = .waitingForUser
            $0.currentTool = question.flatMap { $0.isEmpty ? nil : $0 }
            $0.unseen = true
            $0.blocksTurn = true
        }
        onPeek?(.question(Self.shortLabel(sessions[sid]?.label ?? "Claude")))
    }

    nonisolated static func toolLine(_ event: HookEvent) -> String? {
        guard var name = event.toolName else { return nil }
        // mcp__server__tool -> server · tool
        let parts = name.components(separatedBy: "__")
        if parts.count == 3, parts[0] == "mcp" { name = "\(parts[1]) · \(parts[2])" }
        let summary = (event.toolSummary ?? "").replacingOccurrences(of: "\n", with: " ")
        return summary.isEmpty ? name : "\(name): \(summary)"
    }

    /// The project name from notch-hook; for scratch and temporary folders the session title.
    private func label(for event: HookEvent) -> String {
        if let project = event.project { return project }
        if let title = event.sessionTitle { return title }
        let cwd = event.cwd
        let temporary = cwd.contains("/scratch-workspaces/") || ["/private/tmp/", "/tmp/", "/private/var/folders/", "/var/folders/"].contains(where: cwd.hasPrefix)
        let name = URL(fileURLWithPath: cwd).lastPathComponent
        return name.isEmpty || cwd.isEmpty || temporary ? "Claude" : name
    }

    private func hasPending(_ sid: String) -> Bool {
        pending.contains { $0.sessionID == sid }
    }

    private func matches(_ request: PendingPermission, _ event: HookEvent) -> Bool {
        if let id = request.toolUseID, let eventID = event.toolUseID { return id == eventID }
        return request.toolName == event.toolName && request.toolInputKey == event.toolInputKey
    }

    private func resolvePending(in sid: String, with decision: PermissionDecision) {
        let (closing, keeping) = pending.reduce(into: ([PendingPermission](), [PendingPermission]())) {
            if $1.sessionID == sid { $0.0.append($1) } else { $0.1.append($1) }
        }
        guard !closing.isEmpty else { return }
        pending = keeping
        for request in closing { request.responder.reply(Self.replyLine(decision, suggestions: nil)) }
    }

    private func touch(_ sid: String, _ now: Date) {
        sessions[sid]?.lastEventAt = now
    }

    /// Applies a change to a session, creating it if a hook arrives before SessionStart.
    private func update(_ sid: String, _ event: HookEvent, _ now: Date, _ change: (inout ClaudeSession) -> Void) {
        var session = sessions[sid] ?? ClaudeSession(id: sid, label: label(for: event), statusSince: now, lastEventAt: now)
        // A session first seen through a tool event has only the folder name; improve it later.
        if let project = event.project { session.label = project }
        else if session.label == "Claude", let title = event.sessionTitle { session.label = title }
        let previous = session.status
        change(&session)
        if session.status != previous { session.statusSince = now }
        // Only a question that is still open holds the turn up.
        if session.status != .waitingForUser || event.name == "Stop" { session.blocksTurn = false }
        if event.name == "UserPromptSubmit" {
            session.workStartedAt = now
            session.toolUses = 0
            session.unseen = false
        } else if session.workStartedAt == nil, session.status == .working {
            session.workStartedAt = now
        }
        if event.name == "PreToolUse" { session.toolUses += 1 }
        session.lastEventAt = now
        sessions[sid] = session
    }
}
