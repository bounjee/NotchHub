import AppKit
import Foundation
import Testing
@testable import NotchHub

private func hook(_ name: String, _ session: String = "s1", _ fields: [String: Any] = [:]) -> HookEvent {
    var object: [String: Any] = ["hook_event_name": name, "session_id": session, "cwd": "/Users/me/code/\(session)"]
    object.merge(fields) { $1 }
    return HookEvent(json: try! JSONSerialization.data(withJSONObject: object))!
}

private var bash: [String: Any] { ["tool_name": "Bash", "tool_input": ["command": "ls"], "tool_use_id": "t1"] }
private var ask: [String: Any] {
    ["tool_name": "AskUserQuestion", "tool_use_id": "q1", "tool_input": ["questions": [["question": "Which one?"]]]]
}

@MainActor @Suite struct InterruptTests {
    let store = ClaudeStore()

    @Test func escEndsTheTurn() {
        store.handle(hook("UserPromptSubmit"))
        store.handle(hook("PreToolUse", "s1", bash))
        let responder = RecordingResponder()
        store.handle(hook("PermissionRequest", "s1", bash), responder: responder)
        store.handle(hook("Interrupt", "s1", ["source": "user", "reason": "permission_denied"]))
        #expect(store.sessions["s1"]?.status == .idle)
        #expect(store.pending.isEmpty)
        #expect(responder.replies.count == 1)
        #expect(store.indicator == nil)
        // The tool's own event may still be on its way.
        store.handle(hook("PostToolUse", "s1", bash))
        #expect(store.sessions["s1"]?.status == .idle)
    }

    @Test func idlePromptWithoutAStopEndsTheTurnToo() {
        store.handle(hook("UserPromptSubmit"))
        store.handle(hook("Notification", "s1", ["notification_type": "idle_prompt"]))
        #expect(store.sessions["s1"]?.status == .idle)
    }

    @Test func aHiddenPermissionDialogAsksInTheTerminal() {
        var peeks: [PeekReason] = []
        store.onPeek = { peeks.append($0) }
        store.handle(hook("UserPromptSubmit"))
        store.handle(hook("Notification", "s1", ["notification_type": "permission_prompt"]))
        #expect(store.sessions["s1"]?.status == .waitingForUser)
        #expect(peeks == [.question("s1")])
    }
}

@MainActor @Suite struct SessionStartTests {
    let store = ClaudeStore()

    @Test func compactingDoesNotWipeTheTurn() {
        store.handle(hook("UserPromptSubmit"))
        store.handle(hook("PreToolUse", "s1", bash))
        store.handle(hook("SessionStart", "s1", ["source": "compact"]))
        #expect(store.sessions["s1"]?.status == .working)
        #expect(store.sessions["s1"]?.toolUses == 1)
    }

    @Test func aLateSessionStartDoesNotUndoThePrompt() {
        store.handle(hook("UserPromptSubmit"))
        store.handle(hook("SessionStart", "s1", ["source": "startup"]))
        #expect(store.sessions["s1"]?.status == .working)
    }

    @Test func resumingAFinishedSessionStartsClean() {
        store.handle(hook("Stop", "s1", ["last_assistant_message": "All good."]))
        store.handle(hook("SessionStart", "s1", ["source": "resume"]))
        #expect(store.sessions["s1"]?.status == .idle)
    }
}

@MainActor @Suite struct BackgroundAgentTests {
    let store = ClaudeStore()

    @Test func agentsKeepTheSessionWorkingUntilTheyReportBack() {
        var peeks: [PeekReason] = []
        store.onPeek = { peeks.append($0) }
        store.handle(hook("UserPromptSubmit"))
        store.handle(hook("PreToolUse", "s1", bash))
        store.handle(hook("Stop", "s1", ["last_assistant_message": "Started.", "background_tasks": [["type": "subagent"], ["type": "shell"]]]))
        #expect(store.sessions["s1"]?.status == .working)
        #expect(store.sessions["s1"]?.currentTool == "1 agent working in the background")
        #expect(peeks.isEmpty)
        // Claude is woken by the agent and finishes for real.
        store.handle(hook("UserPromptSubmit"))
        store.handle(hook("PreToolUse", "s1", bash))
        store.handle(hook("Stop", "s1", ["last_assistant_message": "Done.", "background_tasks": []]))
        #expect(store.sessions["s1"]?.status == .done)
        #expect(peeks == [.claudeDone("s1")])
    }

    @Test func aSubagentsToolsDoNotReviveAFinishedSession() {
        store.handle(hook("UserPromptSubmit"))
        store.handle(hook("Stop", "s1", ["last_assistant_message": "Done."]))
        let inside = bash.merging(["agent_id": "agent-1"]) { $1 }
        store.handle(hook("PreToolUse", "s1", inside))
        store.handle(hook("PostToolUse", "s1", inside))
        #expect(store.sessions["s1"]?.status == .done)
    }

    @Test func aLateToolEventDoesNotUndoAClosingQuestion() {
        store.handle(hook("UserPromptSubmit"))
        store.handle(hook("Stop", "s1", ["last_assistant_message": "Shall I push it?"]))
        store.handle(hook("PostToolUse", "s1", bash))
        #expect(store.sessions["s1"]?.status == .waitingForUser)
    }
}

@MainActor @Suite struct SeveralSessionsTests {
    @Test func aQuestionShowsOverWorkElsewhereAndRestsOnceSeen() {
        let store = ClaudeStore()
        store.handle(hook("UserPromptSubmit", "busy"))
        store.handle(hook("UserPromptSubmit", "asks"))
        store.handle(hook("Stop", "asks", ["last_assistant_message": "Which one?"]))
        #expect(store.indicator == ClosedIndicator(kind: .waitingForUser, count: 1))
        #expect(store.headlineStatus == .waitingForUser)
        store.markSeen()
        #expect(store.indicator == ClosedIndicator(kind: .working, count: 1))
        #expect(store.headlineStatus == .working)
    }

    @Test func aQuestionHoldingTheTurnStaysUpEvenWhenSeen() {
        let store = ClaudeStore()
        store.handle(hook("UserPromptSubmit"))
        store.handle(hook("PreToolUse", "s1", ask))
        store.markSeen()
        #expect(store.indicator?.kind == .waitingForUser)
        store.handle(hook("PostToolUse", "s1", ask))
        #expect(store.sessions["s1"]?.status == .working)
        #expect(store.sessions["s1"]?.blocksTurn == false)
    }

    @Test func everyAnnouncementReachesTheMascot() {
        let model = makeModel()
        model.open()
        model.showPeek(.question("web"), hovering: true)
        #expect(model.announcement == .question("web"))
        model.showPeek(.permission, hovering: true)
        #expect(model.announcement == .permission)
        model.showPeek(.copied("x"), hovering: true)
        #expect(model.announcements == 2)
    }
}

@MainActor @Suite struct SessionLifetimeTests {
    private func store(_ status: String) -> ClaudeStore {
        let store = ClaudeStore()
        // This process stands in for Claude Code; its pid is set through the test below.
        store.handle(hook("UserPromptSubmit"), now: Date(timeIntervalSinceNow: -60 * 60))
        if status == "done" { store.handle(hook("Stop"), now: Date(timeIntervalSinceNow: -50 * 60)) }
        return store
    }

    @Test func aKilledTerminalTakesItsSessionAlong() {
        let store = store("working")
        store.setPID(4242, for: "s1")
        store.removeExpiredSessions(isAlive: { _ in true })
        #expect(store.sessions["s1"] != nil)  // an hour-long build
        store.removeExpiredSessions(isAlive: { _ in false })
        #expect(store.sessions.isEmpty)
        #expect(store.headlineStatus == nil)
    }

    @Test func aFinishedAnswerOutlivesItsTerminal() {
        let store = store("done")
        store.setPID(4242, for: "s1")
        store.removeExpiredSessions(isAlive: { _ in false })
        #expect(store.sessions["s1"]?.status == .done)
    }

    @Test func aRequestOfADeadSessionIsDropped() {
        let store = ClaudeStore()
        let responder = RecordingResponder()
        store.handle(hook("PermissionRequest", "s1", bash), responder: responder)
        store.setPID(4242, for: "s1")
        store.removeExpiredSessions(isAlive: { _ in false })
        #expect(store.pending.isEmpty)
        #expect(responder.replies.count == 1)
        #expect(store.indicator == nil)
    }
}

@Suite struct AlwaysAllowTests {
    @Test func savesRulesWithoutSwitchingTheMode() throws {
        let both = try JSONSerialization.data(withJSONObject: [["type": "setMode", "mode": "acceptEdits"], ["type": "addRules", "behavior": "allow"]])
        let line = ClaudeStore.replyLine(.allowAlways, suggestions: both)
        let sent = try #require(JSONSerialization.jsonObject(with: line) as? [String: Any])
        let updates = try #require(sent["updatedPermissions"] as? [[String: Any]])
        #expect(updates.map { $0["type"] as? String } == ["addRules"])
        #expect(ClaudeStore.rulesOnly([["type": "setMode"]]).count == 1)
    }
}

@Suite struct ConnectionUpdateTests {
    @Test func interruptIsAddedOnlyForVersionsThatKnowIt() {
        #expect(!HookInstaller.supportsInterrupt(nil))
        #expect(!HookInstaller.supportsInterrupt("2.1.334"))
        #expect(HookInstaller.supportsInterrupt("2.1.335"))
        #expect(HookInstaller.supportsInterrupt("2.2.0"))
        #expect(HookInstaller.supportsInterrupt("2.10.1"))
        #expect(!HookInstaller.installedEvents(in: HookInstaller.installing(into: [:], claudeVersion: "2.1.304")).contains("Interrupt"))
    }

    @Test func anOlderConnectionIsBroughtUpToDate() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("settings-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        // Never connected: left alone.
        try HookInstaller.updateIfNeeded(at: url, claudeVersion: "2.1.358")
        #expect(!FileManager.default.fileExists(atPath: url.path))

        try HookInstaller.install(at: url, claudeVersion: "2.1.304")
        try HookInstaller.updateIfNeeded(at: url, claudeVersion: "2.1.358")
        let settings = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        #expect(HookInstaller.installedEvents(in: settings).contains("Interrupt"))
        #expect(!HookInstaller.needsUpdate(settings, claudeVersion: "2.1.358"))
        #expect(HookInstaller.installedEvents(in: HookInstaller.removing(from: settings)).isEmpty)
    }

    @Test func theStatusLineReportsTheVersion() {
        #expect(hook("NotchHubStatusLine", "s1", ["version": "2.1.358"]).claudeVersion == "2.1.358")
        #expect(hook("Stop", "s1", ["version": "2.1.358"]).claudeVersion == nil)
    }
}

@MainActor @Suite struct ShelfAndDownloadTests {
    @Test func anUnpluggedDriveIsNotADeletedFile() {
        #expect(!Shelf.isGone("/Volumes/NoSuchDrive-\(UUID())/a.txt"))
        #expect(Shelf.isGone("/tmp/no-such-file-\(UUID())"))
        #expect(!Shelf.isGone("/etc/hosts"))
    }

    @Test func aDownloadGrowingInPlaceIsStillNoticed() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dl-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let arrivals = FileArrivals(downloadsURL: folder)
        var arrived: [String] = []
        arrivals.onArrival = { url, _ in arrived.append(url.lastPathComponent) }
        arrivals.start(screenshots: false)
        let file = folder.appendingPathComponent("big.iso")
        try Data("x".utf8).write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        for _ in 0..<20 {
            try handle.write(contentsOf: Data(repeating: 1, count: 1000))
            try await Task.sleep(for: .milliseconds(100))
        }
        try handle.close()
        for _ in 0..<80 where arrived.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
        #expect(arrived == ["big.iso"])
    }

    @Test func theNotchDisplayIsCapturedEvenBesideAnotherMainOne() {
        #expect(ScreenCapture.Shot.screen.arguments(notchDisplay: 7, mainDisplay: 7) == ["-c", "-m"])
        #expect(ScreenCapture.Shot.screen.arguments(notchDisplay: 7, mainDisplay: 8)[1].hasPrefix("-R"))
    }
}
