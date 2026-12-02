import Foundation
import AppKit
import SoundModel
@testable import EverydayMenu
import PlaybackLifecycle
import PlaybackRuntime
@testable import PlaybackOutput
@testable import tap_n_filter

// PR #39 race checks: editor read counts after read failures, and menu clicks or drags that land
// while an editor read or a release save is in flight.
// Ordering is by gates and completion signals only. The one Task.sleep in this file is inside the
// labelled legacy-predicate demonstration in R15-A, which reproduces the original timed check;
// it orders nothing (the edit-read gate is what holds trigger 2).

private enum HostedError: Error { case setup(String) }

@MainActor private final class HostedSignal {
    private(set) var count = 0
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []
    func send() { count += 1; let ready = waiters.filter { count >= $0.0 }; waiters.removeAll { count >= $0.0 }; for item in ready { item.1.resume() } }
    func wait(_ value: Int) async { if count < value { await withCheckedContinuation { waiters.append((value, $0)) } } }
}
private actor HostedGate {
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var observers: [(Int, CheckedContinuation<Void, Never>)] = []
    private(set) var arrivals = 0
    func pause() async {
        await withCheckedContinuation { continuations.append($0); arrivals += 1
            let ready = observers.filter { arrivals > $0.0 }; observers.removeAll { arrivals > $0.0 }; for o in ready { o.1.resume() }
        }
    }
    func entered(after count: Int = 0) async { if arrivals <= count { await withCheckedContinuation { observers.append((count, $0)) } } }
    func release() { let current = continuations; continuations = []; for c in current { c.resume() } }
}
/// Single-shot hold: the first call after `arm()` parks at `gate`.
private actor HostedArmedGate {
    private var armed = false
    let gate = HostedGate()
    func arm() { armed = true }
    func pauseIfArmed() async { if armed { armed = false; await gate.pause() } }
}
private actor HostedPort: LibraryPersistence {
    var bytes: Data?
    var writes = 0
    var held = false
    let gate = HostedGate()
    init(_ bytes: Data? = nil) { self.bytes = bytes }
    func load() -> Data? { bytes }
    /// Single-shot: the next write parks at `gate` until released.
    func arm() { held = true }
    func commit(_ value: Data) async -> LibraryWriteOutcome {
        writes += 1
        if held { held = false; await gate.pause() }
        bytes = value; return .committed
    }
}

// MARK: - R15 fixture (same construction as Main.swift Fixture, plus an edit-read gate and an atomic counter sample)

private actor HostedCountingReads {
    private(set) var count = 0
    private(set) var owner: SoundLibrarySession?
    private var errors: [String] = []
    private(set) var injectedFailures = 0
    func armFailures(_ messages: [String]) { errors = messages; injectedFailures = 0 }
    func read(_ owner: SoundLibrarySession) async throws -> LibraryMenuState {
        self.owner = owner; count += 1
        if !errors.isEmpty { injectedFailures += 1; throw HostedError.setup(errors.removeFirst()) }
        return try await owner.menuState()
    }
    /// Both counters in one actor turn, so no read can start between them.
    func sample() -> (reads: Int, injected: Int) { (count, injectedFailures) }
}
@MainActor private final class HostedSurface {
    weak var app: LibraryAppSession?
    var view: MenuPresentation?
    var actions: [EverydayMenuAction] = []
    weak var selectedEditor: TNFEditorCommands?
    var fullChanges = 0
    var attentionChanges = 0
    var observedProblems: [String?] = []
    /// Fires on every attention or full notification, so a wait never hangs on the "wrong" kind.
    let notified = HostedSignal()
    func attention() {
        attentionChanges += 1
        observedProblems.append(app?.problem)
        view?.problem = app?.problem == nil ? nil : "Audio Needs Attention…"
        notified.send()
    }
    func full() {
        fullChanges += 1
        defer { notified.send() }
        guard let app, let presentation = app.presentation, let data = app.menuData else { return }
        if view == nil { view = MenuPresentation(presentation: presentation, glyph: NSImage(size: NSSize(width: 1, height: 1)), perform: { [weak self] in self?.actions.append($0); self?.app?.send($0) }) }
        view?.positionContext = app.coordinator.positionContext
        if view?.snapshot != data { view?.snapshot = data }
        selectedEditor?.receiveOwnerChange()
    }
    func positions(_ delta: LibraryMenuDelta, _ context: MenuPositionContext) -> Bool {
        view?.applyPositions(delta, context: context) ?? false
    }
}
@MainActor private struct HostedReadFixture {
    let app: LibraryAppSession
    let surface: HostedSurface
    let reads: HostedCountingReads
    let port: HostedPort
    let editGate: HostedArmedGate
    init() async throws {
        let limits = try LibraryAppSession.normalLimits(), seed = HostedPort()
        guard case .fresh(let seedOwner) = await SoundLibrarySession.open(persistence: seed, limits: limits, builtins: .quickMenu) else { throw HostedError.setup("seed") }
        let definitions = try await seedOwner.snapshot().definitions
        _ = try await seedOwner.select(definitions.first { $0.name == "Everyday" }!.id, on: "com.apple.Safari")
        _ = try await seedOwner.select(definitions.first { $0.name == "Filters" }!.id, on: "test.other")
        _ = try await seedOwner.checkpoint()
        let port = HostedPort(await seed.bytes), reads = HostedCountingReads(), surface = HostedSurface(), editGate = HostedArmedGate()
        let app = LibraryAppSession(changed: { surface.full() }, attentionChanged: { surface.attention() },
            contextChanged: { surface.view?.installPositionContext($0) }, positionsChanged: { surface.positions($0, $1) },
            read: { try await reads.read($0) },
            editRead: { [editGate] owner, handle in await editGate.pauseIfArmed(); return try await owner.inspectEdit(handle) })
        surface.app = app
        await app.start(persistence: port, limits: limits)
        self.app = app; self.surface = surface; self.reads = reads; self.port = port; self.editGate = editGate
    }
    func card(_ target: String = "com.apple.Safari") -> MenuSoundCard { app.menuData!.assignments.first { $0.bundleIdentifier == target }! }
    func slider(_ title: String = "Softer", target: String = "com.apple.Safari") -> MenuSoundControl {
        let card = card(target)
        return (card.controls + card.optionTabs.flatMap(\.controls)).first { $0.title == title }!
    }
}

// MARK: - R26 fixture (same construction as RaceCases.swift RaceFixture)

private actor HostedHeldReads {
    var owner: SoundLibrarySession?
    var hold = false
    let gate = HostedGate()
    func arm() { hold = true }
    func read(_ owner: SoundLibrarySession) async throws -> LibraryMenuState {
        self.owner = owner
        if hold { hold = false; await gate.pause() }
        return try await owner.menuState()
    }
}
@MainActor private final class HostedReply {
    var result: String?
    let signal = HostedSignal()
    func finish(_ value: String) { guard result == nil else { return }; result = value; signal.send() }
    func value() async -> String { await signal.wait(1); return result! }
}
@MainActor private final class HostedMenuFixture {
    var app: LibraryAppSession!
    var view: MenuPresentation!
    var actions: [EverydayMenuAction] = []
    let reads = HostedHeldReads(), delay = HostedGate()
    var port: HostedPort!
    /// `seed` runs on the seed owner after Everyday is put on Safari and before the checkpoint.
    init(seed seedOwner: ((SoundLibrarySession, [LibraryDefinitionSummary]) async throws -> Void)? = nil) async throws {
        let limits = try LibraryAppSession.normalLimits(), seed = HostedPort()
        guard case .fresh(let opened) = await SoundLibrarySession.open(persistence: seed, limits: limits, builtins: .quickMenu) else { throw HostedError.setup("seed") }
        let defs = try await opened.snapshot().definitions
        _ = try await opened.select(defs.first { $0.name == "Everyday" }!.id, on: "com.apple.Safari")
        try await seedOwner?(opened, defs)
        _ = try await opened.checkpoint()
        port = HostedPort(await seed.bytes)
        app = LibraryAppSession(changed: { [weak self] in self?.refresh() }, read: { [reads] in try await reads.read($0) },
            checkpointDelay: { [delay] in await delay.pause(); try Task.checkCancellation() })
        await app.start(persistence: port, limits: limits)
        _ = await app.coordinator.attachPlayback { [weak self] snapshot, _, _ in self?.playback.append(snapshot) }
    }
    /// Every program delivered to playback, in order.
    var playback: [ListeningRenderSnapshot] = []
    func refresh() {
        guard let presentation = app.presentation, let data = app.menuData else { return }
        if view == nil { view = MenuPresentation(presentation: presentation, glyph: NSImage(size: NSSize(width: 1, height: 1)), perform: { [weak self] in self?.actions.append($0); self?.app.send($0) }) }
        view.snapshot = data
    }
    var card: MenuSoundCard { app.menuData!.assignments[0] }
    var slider: MenuSoundControl { card.controls.first { $0.title == "Softer" }! }
    var choice: MenuSoundControl { card.controls.first { if case .choice = $0.face { return true }; return false }! }
    func begin() throws -> UUID {
        view.beginGesture()
        guard case .beginMenuGesture(let id) = actions.last else { throw HostedError.setup("begin producer") }
        return id
    }
    /// Sends the action the menu row would send and resolves with the coordinator's reported outcome.
    func move(_ value: Double, token: UUID?, card: MenuSoundCard, control: MenuSoundControl) async -> String {
        let reply = HostedReply()
        app.perfMutationCompleted = { reply.finish(String(describing: $0)) }
        app.perfMutationFailed = { reply.finish("failure") }
        app.coordinator.perfParameterEvaluated = { _, _ in reply.finish("live") }
        if let token { app.send(.gestureMove(token, card.menuIdentity!, card.menuEpoch!, control.address, control.optionGesture, .scalar(value))) }
        else { app.send(.menuMove(card.menuIdentity!, card.menuEpoch!, control.address, control.optionGesture, .scalar(value))) }
        return await reply.value()
    }
    func end() { view.endGesture() }
    func finish() async throws -> LibrarySnapshot {
        _ = await app.flushSave()?.value
        await delay.release()
        let reopened = try await SoundLibrarySession(persistence: HostedPort(await port.bytes), limits: LibraryAppSession.normalLimits())
        return try await reopened.snapshot()
    }
    func close() async { app.close(); await delay.release() }
}

struct PR39HostedRaceCases {
    @MainActor private static var failures = 0
    @MainActor private static func check(_ yes: Bool, _ message: String) {
        if !yes { failures += 1 }
        print("HOSTED \(yes ? "PASS" : "FAIL") \(message)")
    }
    @MainActor static func run(_ selected: String = "all") async throws {
        failures = 0
        func wants(_ name: String) -> Bool {
            selected == "all" || selected == name || (selected == "R15" && name.hasPrefix("R15"))
                || (selected == "R26" && name.hasPrefix("R26")) || (selected == "P1" && name.hasPrefix("P1"))
                || (selected == "Q" && name.hasPrefix("Q-")) || (selected == "E" && name.hasPrefix("E-"))
        }
        if wants("R15-A") { try await r15HeldTrigger() }
        if wants("R15-B") { try await r15SplitSample() }
        for window in ["A", "B"] {
            if wants("R26-\(window)") { try await r26(window, probe: .click) }
            if wants("R26-\(window)-retired-token") { try await r26(window, probe: .retiredToken) }
            if wants("R26-\(window)-retired-epoch") { try await r26(window, probe: .retiredEpoch) }
        }
        for follow in [P1Follow.click, .drag, .retiredToken, .retiredEpoch] where wants("P1-\(follow.rawValue)") {
            try await p1NewerEpochDuringSave(follow)
        }
        if wants("Q-held-shutdown") { try await quitWhileLaneStopping() }
        if wants("Q-B-T1-restart-without-quit") { try await restartWithoutQuit() }
        if wants("Q-B-A2-off-withdraws-restart") { try await offWithdrawsRestart() }
        for act in HostedEditorAct.allCases where wants("E-\(act.rawValue)") { try await editorEditDuringDrag(act) }
        if failures > 0 { throw HostedError.setup("\(failures) hosted race assertions") }
    }

    // MARK: R15

    @MainActor private static func readFixture() async throws -> (HostedReadFixture, TNFEditorCommands) {
        let f = try await HostedReadFixture()
        let commands = TNFEditorCommands(app: f.app)
        try await commands.select(.use(f.card().binding!))
        await f.app.editor.displaySettled()
        try await commands.refresh()
        await f.app.editor.displaySettled()
        f.surface.selectedEditor = commands
        return (f, commands)
    }
    /// Waits for the next surface notification after `before` and returns how many arrived.
    @MainActor private static func awaitNotification(_ f: HostedReadFixture, after before: Int) async {
        await f.surface.notified.wait(before + 1)
    }

    // Requirement: each time the editor asks for its view after a failed read, the app reads exactly once
    // and does not retry on its own, however slowly that read runs. (Event-driven replacement for
    // the original timed read-failure check, which slept 50 ms / 200 ms and sampled its counters in two awaits.)
    @MainActor private static func r15HeldTrigger() async throws {
        let (f, commands) = try await readFixture()
        let publications = f.surface.fullChanges, notices = f.surface.attentionChanges
        let base = await f.reads.sample().reads
        let failures = ["availability-one", "availability-two", "availability-three"]
        await f.reads.armFailures(failures)
        func relative() async -> (reads: Int, injected: Int) { let s = await f.reads.sample(); return (s.reads - base, s.injected) }

        // Trigger 1.
        var seen = f.surface.notified.count
        commands.receiveOwnerChange()
        await awaitNotification(f, after: seen)
        let s1 = await relative()
        check(s1 == (1, 1), "R15-A trigger 1 performs exactly one read: (reads,injected)=\(s1) expected=(1, 1)")
        check(f.surface.attentionChanges == notices + 1 && f.surface.fullChanges == publications,
            "R15-A failure 1 notifies attention without owner publication: attention=+\(f.surface.attentionChanges - notices) full=+\(f.surface.fullChanges - publications)")
        check(f.app.problem?.contains(failures[0]) == true && f.app.coordinator.positionContext == nil,
            "R15-A failure 1 observable: problem=\(String(describing: f.app.problem)) contextPresent=\(f.app.coordinator.positionContext != nil)")

        // Trigger 2, held inside editorQuery's operation, before the counted read.
        await f.editGate.arm()
        seen = f.surface.notified.count
        commands.receiveOwnerChange()
        await f.editGate.gate.entered()
        let held = await relative()
        check(held == (1, 1), "R15-A trigger 2 held before its read: (reads,injected)=\(held) expected=(1, 1)")
        // DEMO, not ordering: the original timed predicate (sleep 200 ms, then two separate awaits).
        try await Task.sleep(for: .milliseconds(200))
        let legacyReads = await f.reads.count - base, legacyInjected = await f.reads.injectedFailures
        let legacyPredicate = legacyReads == 2 && legacyInjected == 2
        print("HOSTED DEMO R15-A legacy predicate (reads == 2 && injected == 2) on sample (\(legacyReads),\(legacyInjected)) -> \(legacyPredicate ? "PASS" : "FAIL")")
        await f.editGate.gate.release()
        await awaitNotification(f, after: seen)
        let s2 = await relative()
        check(s2 == (2, 2), "R15-A trigger 2 after completion performs exactly one read: (reads,injected)=\(s2) expected=(2, 2)")
        check(!legacyPredicate && s2 == (2, 2),
            "R15-A legacy sleep-based predicate reports FAIL (\(legacyReads),\(legacyInjected)) on a run whose read count is correct \(s2): it measures latency, not reads")
        check(f.surface.attentionChanges == notices + 2 && f.surface.fullChanges == publications && f.app.problem?.contains(failures[1]) == true,
            "R15-A failure 2 notifies attention only: attention=+\(f.surface.attentionChanges - notices) full=+\(f.surface.fullChanges - publications) problem=\(String(describing: f.app.problem))")

        // Trigger 3.
        seen = f.surface.notified.count
        commands.receiveOwnerChange()
        await awaitNotification(f, after: seen)
        let s3 = await relative()
        check(s3 == (3, 3), "R15-A trigger 3 performs exactly one read: (reads,injected)=\(s3) expected=(3, 3)")
        check(f.surface.attentionChanges == notices + 3 && f.surface.fullChanges == publications && f.app.problem?.contains(failures[2]) == true
            && f.surface.view?.problem == "Audio Needs Attention…" && f.app.coordinator.positionContext == nil,
            "R15-A failure 3 observable: attention=+\(f.surface.attentionChanges - notices) full=+\(f.surface.fullChanges - publications) viewProblem=\(String(describing: f.surface.view?.problem)) contextPresent=\(f.app.coordinator.positionContext != nil)")

        // Recovery.
        seen = f.surface.notified.count
        commands.receiveOwnerChange()
        await awaitNotification(f, after: seen)
        await f.app.editor.displaySettled()
        let s4 = await relative()
        check(s4 == (4, 3), "R15-A recovery performs exactly one read with no retry: (reads,injected)=\(s4) expected=(4, 3)")
        check(f.app.coordinator.positionContext != nil && commands.projection != nil && f.app.problem == nil && f.surface.view?.problem == nil
            && f.surface.attentionChanges == notices + 4 && f.surface.fullChanges == publications,
            "R15-A recovery restores context quietly: contextPresent=\(f.app.coordinator.positionContext != nil) projection=\(commands.projection != nil) problem=\(String(describing: f.app.problem)) attention=+\(f.surface.attentionChanges - notices) full=+\(f.surface.fullChanges - publications)")
        print("HOSTED READ_FAILURE_COUNTS reads=\(s4.reads) injectedFailures=\(s4.injected) ownerPublications=\(f.surface.fullChanges - publications) attentionNotifications=\(f.surface.attentionChanges - notices)")

        // A fresh drag after recovery is admitted and saved.
        let card = f.card(), control = f.slider()
        f.surface.selectedEditor = nil
        let gesture = f.surface.view!.beginMovement(control, on: card)
        let token = f.surface.actions.compactMap { if case .beginMenuGesture(let id) = $0 { return id }; return nil }.last
        let result = try await f.app.coordinator.submitSliderMove(control.address, expected: card.binding!, to: .scalar(0.9),
            optionGesture: control.optionGesture, menuIdentity: card.menuIdentity, expectedEpoch: card.menuEpoch, gestureIdentity: token).value
        let admitted: Bool
        switch result { case .executed(.superseded), .fenced(.superseded): admitted = false; default: admitted = true }
        check(admitted, "R15-A recovered context admits a fresh drag: result=\(result)")
        gesture.end()
        let outcome = await f.app.gestureSave?.value.outcome
        let reopened = try await SoundLibrarySession(persistence: HostedPort(await f.port.bytes), limits: LibraryAppSession.normalLimits())
        let snapshot = try await reopened.snapshot(), saved = snapshot.uses.first { $0.id == card.binding!.use }!.positions[control.id]
        check(saved == .scalar(0.9) && !snapshot.isEnabled, "R15-A recovered drag saves 0.9 with power still OFF: saveOutcome=\(String(describing: outcome)) reopened=\(String(describing: saved)) enabled=\(snapshot.isEnabled)")
        f.app.close()
    }

    // Requirement (test soundness): a read count sampled in two separate awaits can disagree with itself
    // while the app performs exactly one read; the counters must be sampled together after completion.
    @MainActor private static func r15SplitSample() async throws {
        let (f, commands) = try await readFixture()
        let base = await f.reads.sample().reads
        await f.reads.armFailures(["availability-one", "availability-two", "availability-three"])
        var seen = f.surface.notified.count
        commands.receiveOwnerChange()
        await awaitNotification(f, after: seen)
        let s1 = await f.reads.sample()
        await f.editGate.arm()
        seen = f.surface.notified.count
        commands.receiveOwnerChange()
        await f.editGate.gate.entered()
        let splitReads = await f.reads.count - base
        await f.editGate.gate.release()
        await awaitNotification(f, after: seen)
        let splitInjected = await f.reads.injectedFailures
        let atomic = await f.reads.sample()
        let atomicPair = (atomic.reads - base, atomic.injected)
        print("HOSTED DEMO R15-B split sample (\(splitReads),\(splitInjected)) -> legacy predicate \(splitReads == 2 && splitInjected == 2 ? "PASS" : "FAIL"); atomic sample \(atomicPair)")
        check(s1.reads - base == 1 && s1.injected == 1 && splitReads == 1 && splitInjected == 2 && atomicPair == (2, 2),
            "R15-B split two-await sample gives (\(splitReads),\(splitInjected)) while the atomic sample after completion is \(atomicPair) and trigger 1 was (\(s1.reads - base),\(s1.injected)); expected split=(1,2) atomic=(2, 2)")
        f.app.close()
    }

    // MARK: R26

    private enum Probe { case click, retiredToken, retiredEpoch }

    // R26 Requirement (click): a choice clicked in the menu while the editor is refreshing its view
    //   (an automatic display read, window A, or a follow-up editor query, window B) is applied and saved.
    // R26 Requirement (retired-token): in that same window, a drag that has already ended still cannot
    //   change the slider.
    // R26 Requirement (retired-epoch, rewritten 2026-11-13): a save or a read doesn't make a shown card
    //   stale (table A-K0), so in that same window a keyboard step on the card shown before the save is
    //   admitted and saved (A-N1, A-NR). Only a real barrier makes a card stale; the RC4 controls cover that.
    @MainActor private static func r26(_ window: String, probe: Probe) async throws {
        let name = "R26-\(window)" + (probe == .click ? "" : probe == .retiredToken ? "-retired-token" : "-retired-epoch")
        let f = try await HostedMenuFixture(), card = f.card, slider = f.slider
        guard case .choice(let options) = f.choice.face, options.count >= 2 else { throw HostedError.setup("choice options") }
        let original = f.card.effectiveOption(f.choice)
        guard let target = options.first(where: { $0.id != original?.id }) else { throw HostedError.setup("second choice") }

        // RaceCases.swift editorBarrier("query") through :252, unchanged.
        let commands = TNFEditorCommands(app: f.app)
        try await commands.select(.use(card.binding!)); await f.app.editor.displaySettled()
        try await commands.refresh(); await f.app.editor.displaySettled()
        await f.app.menuOpened().value
        let captured = f.card, token = try f.begin()
        let m1 = await f.move(0.3, token: token, card: captured, control: slider), m2 = await f.move(0.4, token: token, card: captured, control: slider)
        _ = try await f.app.coordinator.editorQuery { try await $0.snapshot() }
        let m3 = await f.move(0.6, token: token, card: captured, control: slider), m4 = await f.move(0.8, token: token, card: captured, control: slider)
        f.end(); _ = await f.app.gestureSave?.value
        let setupMoves = [m1, m2, m3, m4]
        guard setupMoves.allSatisfy({ $0 != "superseded" }) else {
            check(false, "\(name) INVALID setup: identified drag moves were refused before the window opened: \(setupMoves)")
            await f.close(); return
        }

        // Open the window and hold its projection read.
        var followup: Task<Void, Error>?
        if window == "A" {
            await f.app.editor.displaySettled()
            await f.app.coordinator.refresh(mode: .positions)
            await f.reads.arm()
            f.app.editor.requestDisplay()
            await f.reads.gate.entered()
        } else {
            await f.app.menuOpened().value
            await f.reads.arm()
            followup = Task { _ = try await f.app.coordinator.editorQuery { try await $0.snapshot() } }
            await f.reads.gate.entered()
        }
        // The window is open when the read is held; no assertion about internal epochs (A-K0, P-behaviour).
        let shown = f.card
        print("HOSTED WINDOW \(name) setupMoves=\(setupMoves) capturedEpoch=\(String(describing: captured.menuEpoch)) shownEpoch=\(String(describing: shown.menuEpoch)) original=\(String(describing: original?.title)) target=\(target.title)")

        let result: String
        switch probe {
        case .click: result = await f.move(target.position, token: nil, card: shown, control: f.choice)
        case .retiredToken: result = await f.move(0.05, token: token, card: captured, control: slider)
        case .retiredEpoch: result = await f.move(0.05, token: nil, card: captured, control: slider)
        }
        await f.reads.gate.release()
        if let followup { try await followup.value } else { await f.app.editor.displaySettled() }
        let saved = try await f.finish().uses.first { $0.id == card.binding!.use }!
        let savedSlider = saved.positions[slider.id], savedChoice = saved.positions[f.choice.id]
        let values = "result=\(result) savedSlider=\(String(describing: savedSlider)) savedChoice=\(String(describing: savedChoice)) targetChoice=\(target.position) originalChoice=\(String(describing: original?.position))"
        switch probe {
        case .click:
            check(result != "superseded", "\(name) choice click during the held read is admitted: \(values)")
            check(savedChoice == .scalar(target.position), "\(name) reopen shows the clicked choice: \(values)")
            check(savedSlider == .scalar(0.8), "\(name) reopen keeps the drag's 0.8: \(values)")
        case .retiredToken:
            check(result == "superseded", "\(name) ended drag's move during the held read is refused: \(values)")
            check(savedSlider == .scalar(0.8), "\(name) reopen keeps 0.8, not the ended drag's 0.05: \(values)")
        case .retiredEpoch:
            check(result != "superseded", "\(name) keyboard step on the card shown before the save is admitted (no real barrier since): \(values)")
            check(savedSlider == .scalar(0.05), "\(name) reopen shows the keyboard step's 0.05: \(values)")
        }
        await f.close()
    }

    // MARK: P1, newer displayed epoch during a held release save

    private enum P1Follow: String { case click, drag, retiredToken = "retired-token", retiredEpoch = "retired-epoch" }

    // P1 Requirement (click / drag): while a slider's release save is still writing, if the menu has been
    //   refreshed and shows a newer card, clicking a choice on that card and then clicking again, or starting
    //   a new drag, all take effect and are still there after reopening.
    // P1 Requirement (retired-token): in that same moment, a move from the drag that already ended still
    //   cannot change the slider.
    // P1 Requirement (retired-epoch, rewritten 2026-11-13): a save doesn't make the card shown before it
    //   stale (A-K0), so a keyboard step on that card is admitted and saved (A-N1).
    @MainActor private static func p1NewerEpochDuringSave(_ follow: P1Follow) async throws {
        let name = "P1-\(follow.rawValue)"
        let f = try await HostedMenuFixture(), card = f.card, slider = f.slider
        guard case .choice(let options) = f.choice.face, options.count >= 3 else { throw HostedError.setup("three choices") }
        let original = f.card.effectiveOption(f.choice)
        let others = options.filter { $0.id != original?.id }
        guard others.count >= 2 else { throw HostedError.setup("two other choices") }
        let first = others[0], second = others[1]

        // Drag G1 to 0.5, release, and hold the release save's write.
        let g1 = try f.begin()
        let m1 = await f.move(0.3, token: g1, card: card, control: slider), m2 = await f.move(0.5, token: g1, card: card, control: slider)
        await f.port.arm(); f.end()
        guard let save1 = f.app.gestureSave else { throw HostedError.setup("release save") }
        await f.port.gate.entered()
        let preSave = f.card

        // An editor read completes during the held save and the menu shows its card. Whether that card's
        // epoch differs is internal (A-K0); the checks below are on admission and the saved values.
        _ = try await f.app.coordinator.editorQuery { try await $0.snapshot() }
        let shown = f.card
        print("HOSTED WINDOW \(name) g1Moves=\(m1),\(m2) preSaveEpoch=\(String(describing: preSave.menuEpoch)) shownEpoch=\(String(describing: shown.menuEpoch)) original=\(String(describing: original?.title)) first=\(first.title) second=\(second.title)")
        guard m1 != "superseded", m2 != "superseded", shown.menuIdentity != nil else {
            check(false, "\(name) INVALID setup: the drag's moves were refused before the save (g1Moves=\(m1),\(m2))")
            await f.port.gate.release(); _ = await save1.value; await f.close(); return
        }

        // Click a choice on the newer card, and hold that click's follow-up refresh read.
        await f.reads.arm()
        let click1 = await f.move(first.position, token: nil, card: shown, control: f.choice)
        await f.reads.gate.entered()
        let onScreen = f.card
        print("HOSTED WINDOW \(name) click1=\(click1) onScreenEpoch=\(String(describing: onScreen.menuEpoch))")

        var outcomes: [String] = []
        var save2: Task<LibraryConsumerCommandResult, Never>?
        switch follow {
        case .click: outcomes.append(await f.move(second.position, token: nil, card: onScreen, control: f.choice))
        case .drag:
            let g2 = try f.begin()
            for value in [0.6, 0.7, 0.8] { outcomes.append(await f.move(value, token: g2, card: onScreen, control: slider)) }
            f.end(); save2 = f.app.gestureSave
        case .retiredToken: outcomes.append(await f.move(0.05, token: g1, card: preSave, control: slider))
        case .retiredEpoch: outcomes.append(await f.move(0.05, token: nil, card: preSave, control: slider))
        }
        await f.reads.gate.release(); await f.port.gate.release()
        _ = await save1.value; _ = await save2?.value
        let saved = try await f.finish().uses.first { $0.id == card.binding!.use }!
        let savedSlider = saved.positions[slider.id], savedChoice = saved.positions[f.choice.id]
        let values = "click1=\(click1) followUp=\(outcomes) savedSlider=\(String(describing: savedSlider)) savedChoice=\(String(describing: savedChoice)) first=\(first.position) second=\(second.position) original=\(String(describing: original?.position))"
        switch follow {
        case .click:
            check(click1 != "superseded", "\(name) click on the newer card during the held save is admitted: \(values)")
            check(outcomes.allSatisfy { $0 != "superseded" }, "\(name) follow-up click while the first click's refresh is held is admitted: \(values)")
            check(savedChoice == .scalar(second.position), "\(name) reopen shows the follow-up click's choice: \(values)")
            check(savedSlider == .scalar(0.5), "\(name) reopen keeps the released drag's 0.5: \(values)")
        case .drag:
            check(click1 != "superseded", "\(name) click on the newer card during the held save is admitted: \(values)")
            check(outcomes.allSatisfy { $0 != "superseded" }, "\(name) every move of a fresh drag while the click's refresh is held is admitted: \(values)")
            check(savedChoice == .scalar(first.position), "\(name) reopen shows the clicked choice: \(values)")
            check(savedSlider == .scalar(0.8), "\(name) reopen shows the fresh drag's 0.8: \(values)")
        case .retiredToken:
            check(outcomes == ["superseded"], "\(name) move from the drag that already ended is refused: \(values)")
            check(savedSlider == .scalar(0.5), "\(name) reopen keeps 0.5, not the ended drag's 0.05: \(values)")
        case .retiredEpoch:
            check(outcomes.allSatisfy { $0 != "superseded" }, "\(name) keyboard step on the card shown before the save is admitted (no real barrier since): \(values)")
            check(savedSlider == .scalar(0.05), "\(name) reopen shows the keyboard step's 0.05: \(values)")
        }
        await f.close()
    }
}

// MARK: - Quit while a lane is stopping (real PlaybackController through its testing-lane seam)

@MainActor private final class QuitTrace {
    /// Output (sink) starts and capture starts per source bundle.
    var outputStarts: [String: Int] = [:]
    var captureStarts: [String: Int] = [:]
    /// Bundles whose next sink stop parks at that bundle's gate.
    var holdStop: Set<String> = []
    var stopGates: [String: HostedGate] = [:]
    /// Lifecycle `.stopping` observations, in order, with the bundle they belong to.
    private(set) var stoppings: [String] = []
    let stoppingSignal = HostedSignal()
    private(set) var stopCompletions: [UUID: String] = [:]
    let stopSignal = HostedSignal()
    private(set) var startCompletions: [UUID: [String]] = [:]
    let startSignal = HostedSignal()
    let outputSignal = HostedSignal()
    func gate(_ bundle: String) -> HostedGate { if let g = stopGates[bundle] { return g }; let g = HostedGate(); stopGates[bundle] = g; return g }
    func output(_ bundle: String) { outputStarts[bundle, default: 0] += 1; outputSignal.send() }
    func observed(_ bundle: String, _ observation: LifecycleObservation) {
        if case .stopping = observation.event { stoppings.append(bundle); stoppingSignal.send() }
    }
    func stopped(_ id: UUID, _ state: String) {
        stopCompletions[id] = state; stopSignal.send()
        let ready = reportWaiters.filter { $0.lane == id }
        reportWaiters.removeAll { $0.lane == id }
        for waiter in ready { waiter.continuation.resume(returning: true) }
    }
    func started(_ id: UUID, _ state: String) { startCompletions[id, default: []].append(state); startSignal.send() }
    func awaitOutput(_ bundle: String, _ count: Int) async { while outputStarts[bundle, default: 0] < count { await outputSignal.wait(outputSignal.count + 1) } }
    func awaitStopCompletion(_ id: UUID) async { while stopCompletions[id] == nil { await stopSignal.wait(stopSignal.count + 1) } }
    private var reportWaiters: [(id: UUID, lane: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
    /// True once `lane` reports its stop completion. A controller may legitimately drop that report after
    /// Quit (its stop is superseded), so the deadline turns "no report" into false instead of a hang.
    /// A start that the report would announce is still caught by the start counters after shutdown.
    func awaitStopReport(_ lane: UUID, deadline: Duration) async -> Bool {
        if stopCompletions[lane] != nil { return true }
        let id = UUID()
        return await withCheckedContinuation { continuation in
            reportWaiters.append((id, lane, continuation))
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: deadline)
                guard let self, let index = self.reportWaiters.firstIndex(where: { $0.id == id }) else { return }
                self.reportWaiters.remove(at: index).continuation.resume(returning: false)
            }
        }
    }
    func awaitStartCompletions(_ id: UUID, _ count: Int) async { while startCompletions[id, default: []].count < count { await startSignal.wait(startSignal.count + 1) } }
}
@MainActor private struct QuitResolver: ProcessResolving {
    func resolve(binding: AppBinding, preferredPID: Int32?) async throws -> ResolvedProcess { ResolvedProcess(binding: binding, pid: 1, audioProcessID: 1, path: .preferredPID) }
    func revalidate(_ process: ResolvedProcess) async throws {}
}
@MainActor private struct QuitGuard: InputGuardPort {
    func recoverIfStranded() async -> GuardRestoration { .noMarker }
    func engage(settingEnabled: Bool) async -> GuardEngagement { .declined(reason: "inert lifecycle fake") }
    func restore() async -> GuardRestoration { .noMarker }
}
@MainActor private final class QuitCapture: CaptureSession {
    let trace: QuitTrace, bundle: String
    init(_ trace: QuitTrace, bundle: String) { self.trace = trace; self.bundle = bundle }
    func prepare(source: ResolvedProcess) async throws -> CapturePreparation { CapturePreparation(format: try StreamFormat(sampleRate: 48000, channels: 2)) }
    func start() async throws { try Task.checkCancellation(); trace.captureStarts[bundle, default: 0] += 1 }
    func stop() async -> TeardownOutcome { .completed }
}
@MainActor private struct QuitCaptureFactory: CaptureSessionFactory {
    let trace: QuitTrace, bundle: String
    func makeSession() -> any CaptureSession { QuitCapture(trace, bundle: bundle) }
}
@MainActor private final class QuitSink: PlaybackSink {
    let trace: QuitTrace, bundle: String
    init(_ trace: QuitTrace, bundle: String) { self.trace = trace; self.bundle = bundle }
    func prepare(_ capture: CapturePreparation) async throws {}
    func update(_ assignment: ListeningRenderAssignment, original: Bool) throws {}
    func start() throws { trace.output(bundle) }
    func stop() async { if trace.holdStop.remove(bundle) != nil { await trace.gate(bundle).pause() } }
}
@MainActor private struct QuitRig {
    let trace = QuitTrace(), a = UUID(), b = UUID()
    let controller: PlaybackController
    init() {
        let trace = self.trace
        controller = PlaybackController(testingLane: { assignment, observe in
            let bundle = assignment.bundleIdentifier
            let factory = PlaybackCaptureFactory(inner: QuitCaptureFactory(trace: trace, bundle: bundle), assignment: assignment) { value, _ in QuitSink(trace, bundle: value.bundleIdentifier) }
            let runtime = PlaybackRuntime(resolver: QuitResolver(), factory: factory,
                leases: InputGuardLeaseCoordinator(port: QuitGuard(), settingEnabled: false),
                observe: { observation in trace.observed(bundle, observation); observe(observation) })
            return (factory, runtime)
        })
        controller.stoppedForTesting = { trace.stopped($0, $1) }
        controller.startedForTesting = { trace.started($0, $1) }
    }
    func snapshot(power: Bool = true, a aOn: Bool, b bOn: Bool) -> ListeningRenderSnapshot {
        ListeningRenderSnapshot(isEnabled: power, assignments: [
            ListeningRenderAssignment(id: a, bundleIdentifier: "test.A", isEnabled: aOn, parts: []),
            ListeningRenderAssignment(id: b, bundleIdentifier: "test.B", isEnabled: bOn, parts: [])])
    }
    /// Both lanes running; then A is turned OFF (its stop held at A's sink) and back ON, which authorizes
    /// A's restart when that stop completes.
    func aStoppingWithRestartAuthorized() async {
        controller.apply(snapshot(a: true, b: true), original: false)
        await trace.awaitOutput("test.A", 1); await trace.awaitOutput("test.B", 1)
        trace.holdStop.insert("test.A")
        _ = controller.updatePositions(snapshot(a: false, b: true), original: false)
        await trace.gate("test.A").entered()
        controller.apply(snapshot(a: true, b: true), original: false)
    }
    var counts: String { "output=\(trace.outputStarts.sorted { $0.key < $1.key }) capture=\(trace.captureStarts.sorted { $0.key < $1.key })" }
}

extension PR39HostedRaceCases {
    // Requirement: once the user quits (or the app shuts down), no lane starts again and nothing sounds,
    // even if a lane that was turned OFF and back ON was still stopping when Quit began.
    @MainActor fileprivate static func quitWhileLaneStopping() async throws {
        // Shutdown visits lanes in dictionary order, which the test cannot choose. The defect needs shutdown
        // to wait on B before it reaches A, so each attempt uses fresh lane IDs and reports the order it got;
        // the requirement is checked on every attempt.
        var orders: [String] = []
        for attempt in 1...24 {
            let rig = QuitRig(), trace = rig.trace
            await rig.aStoppingWithRestartAuthorized()
            trace.holdStop.insert("test.B")
            let outputBefore = trace.outputStarts, captureBefore = trace.captureStarts, stoppingsBefore = trace.stoppings.count
            let shutdown = Task { await rig.controller.shutdown() }
            await trace.stoppingSignal.wait(trace.stoppingSignal.count + 1)
            let first = trace.stoppings.count > stoppingsBefore ? trace.stoppings[stoppingsBefore] : "none"
            orders.append(first)
            var aCompletion = "not reported"
            if first == "test.B" {
                // Shutdown is waiting on B. Let A's earlier stop finish now.
                let aStartsBefore = trace.startCompletions[rig.a, default: []].count
                await trace.gate("test.A").release()
                let reported = await trace.awaitStopReport(rig.a, deadline: .seconds(10))
                aCompletion = reported ? trace.stopCompletions[rig.a] ?? "missing" : "not reported within 10 s"
                // A restart, if one began, is left to run to its end before shutdown may continue.
                if aCompletion == "starting" { await trace.awaitStartCompletions(rig.a, aStartsBefore + 1) }
                await trace.gate("test.B").release()
            } else {
                // Shutdown reached A first; A's earlier stop is now superseded by shutdown's own.
                await trace.gate("test.A").release()
                await trace.gate("test.B").entered()
                await trace.gate("test.B").release()
            }
            await shutdown.value
            let newOutput = trace.outputStarts.merging(outputBefore) { $0 - $1 }.filter { $0.value != 0 }
            let newCapture = trace.captureStarts.merging(captureBefore) { $0 - $1 }.filter { $0.value != 0 }
            let values = "attempt=\(attempt) shutdownWaitedFirstOn=\(first) aStopCompletion=\(aCompletion) aStartCompletions=\(trace.startCompletions[rig.a] ?? []) newOutputStarts=\(newOutput) newCaptureStarts=\(newCapture) \(rig.counts)"
            check(newOutput.isEmpty && newCapture.isEmpty, "Q-held-shutdown no lane starts output or capture after Quit begins: \(values)")
            if first == "test.B" { print("HOSTED ORDERS Q-held-shutdown \(orders)"); return }
        }
        check(false, "Q-held-shutdown INVALID: shutdown never waited on B before A in 24 attempts, so the held order was not exercised: \(orders)")
    }

    // Requirement (guard B-T1): without Quit, turning a lane OFF and back ON while it is still stopping
    // starts it again once the stop finishes.
    @MainActor fileprivate static func restartWithoutQuit() async throws {
        let rig = QuitRig(), trace = rig.trace
        await rig.aStoppingWithRestartAuthorized()
        // A's first start completion can be dropped by the OFF that follows it, so count from here.
        let aStartsBefore = trace.startCompletions[rig.a, default: []].count
        await trace.gate("test.A").release()
        await trace.awaitStopCompletion(rig.a)
        let completion = trace.stopCompletions[rig.a] ?? "missing"
        if completion == "starting" { await trace.awaitStartCompletions(rig.a, aStartsBefore + 1) }
        check(completion == "starting" && trace.outputStarts["test.A"] == 2 && trace.captureStarts["test.A"] == 2 && trace.outputStarts["test.B"] == 1,
            "Q-B-T1-restart-without-quit authorized restart starts A once more: aStopCompletion=\(completion) \(rig.counts)")
        await rig.controller.shutdown()
    }

    // Requirement (guard B-A2): turning power OFF while that lane is still stopping cancels the restart;
    // the lane stays silent.
    @MainActor fileprivate static func offWithdrawsRestart() async throws {
        let rig = QuitRig(), trace = rig.trace
        await rig.aStoppingWithRestartAuthorized()
        _ = rig.controller.updatePositions(rig.snapshot(power: false, a: true, b: true), original: false)
        await trace.gate("test.A").release()
        await trace.awaitStopCompletion(rig.a)
        await trace.awaitStopCompletion(rig.b)
        let completion = trace.stopCompletions[rig.a] ?? "missing"
        check(completion == "idle" && trace.outputStarts["test.A"] == 1 && trace.captureStarts["test.A"] == 1,
            "Q-B-A2-off-withdraws-restart OFF during the held stop leaves A idle with no new start: aStopCompletion=\(completion) bStopCompletion=\(trace.stopCompletions[rig.b] ?? "missing") \(rig.counts)")
        await rig.controller.shutdown()
    }
}

// MARK: - Editor edits while a menu slider drag is held (A-SEM)

/// An editor command sent through `TNFEditorCommands` while a menu slider drag is held.
/// `retires`: the command changes which control or option a card position means, so it is a real barrier (A-SEM),
/// as opening an edit already is, and the held drag's later samples are refused. The others change a value or
/// an existing mapping's curve; they are not barriers (A-K0) and the same drag continues.
fileprivate enum HostedEditorAct: String, CaseIterable {
    case create, connect, removeBinding, removeControl, differentForOptions, sameForAll, makeLocal
    case addPart, removePart, reorderParts, applyOption, undo, redo, discard
    case showAtTop, choiceOptions, connectOptions, connectLegacy, repair, makeLocalAndForward
    case moveControl, setPhysical, gesture, lane, point, stretch, useLibraryMove
    case insertPoint, bypassPart, rename, sourceValue, settingBase
    /// A lane edit, then a check of what playback receives for the drag's next admitted sample.
    case curveNextSample
    var retires: Bool {
        switch self {
        case .moveControl, .setPhysical, .gesture, .lane, .point, .stretch, .useLibraryMove,
             .insertPoint, .bypassPart, .rename, .sourceValue, .settingBase, .curveNextSample: return false
        default: return true
        }
    }
    /// The sound on Safari for this act.
    /// `.filters`: legacy mappings and no option-tab controls, which `.connectLegacy`, `.showAtTop` (it adds a legacy
    /// mapping) and option edits require.
    /// `.linked`: a custom sound whose one piece is a reference to Everyday, so the act has a child site.
    var fixture: HostedEditorFixture {
        switch self {
        case .makeLocal, .makeLocalAndForward: return .linked
        case .applyOption, .connectLegacy, .showAtTop: return .filters
        default: return .everyday
        }
    }
}
fileprivate enum HostedEditorFixture { case everyday, filters, linked }
/// The first admission receipt of each menu action (`LibraryAppSession.admissionDecided`); a later `.failed` is the apply.
@MainActor private final class HostedReceipts { var outcomes: [LibraryAppSession.AdmissionOutcome] = [] }

extension PR39HostedRaceCases {
    // Requirement (retiring acts): while a menu slider drag is held, an editor edit that changes which control or
    //   option a card position means retires that drag. Its next samples are refused at admission, so none is applied
    //   through the edited mapping, and none of them is saved.
    // Requirement (ordinary acts): an editor value change, an editor gesture begin/end, a curve edit on an existing
    //   mapping, or a Use-mode editor move of another control does not retire the held drag; it continues and saves.
    @MainActor fileprivate static func editorEditDuringDrag(_ act: HostedEditorAct) async throws {
        let name = "E-\(act.rawValue)"
        let f: HostedMenuFixture
        let seed: ((SoundLibrarySession, [LibraryDefinitionSummary]) async throws -> Void)?
        switch act.fixture {
        case .everyday: seed = nil
        case .filters: seed = filtersSeed
        case .linked: seed = linkedEverydaySeed
        }
        do { f = try await HostedMenuFixture(seed: seed) }
        catch { check(false, "\(name) INVALID fixture: \(error)"); return }
        do { try await editorEditDuringDrag(act, name: name, f) }
        catch { check(false, "\(name) INVALID threw outside the editor command: \(error)") }
        await f.close()
    }

    /// The Safari use becomes a custom sound whose one piece is a reference to Everyday, so `.makeLocal` has a site.
    private static func linkedEverydaySeed(_ owner: SoundLibrarySession, _ definitions: [LibraryDefinitionSummary]) async throws {
        guard let everyday = definitions.first(where: { $0.name == "Everyday" }) else { throw HostedError.setup("Everyday") }
        _ = try await owner.createLinkedBlock(name: "Linked Everyday",
            children: [LibraryReference(definition: everyday.id, revision: everyday.revision)], on: "com.apple.Safari")
    }
    /// Filters replaces Everyday on Safari.
    private static func filtersSeed(_ owner: SoundLibrarySession, _ definitions: [LibraryDefinitionSummary]) async throws {
        guard let filters = definitions.first(where: { $0.name == "Filters" }) else { throw HostedError.setup("Filters") }
        _ = try await owner.select(filters.id, on: "com.apple.Safari")
    }

    @MainActor private static func editorEditDuringDrag(_ act: HostedEditorAct, name: String, _ f: HostedMenuFixture) async throws {
        func all(_ card: MenuSoundCard) -> [MenuSoundControl] { card.controls + card.optionTabs.flatMap(\.controls) }
        func isSlider(_ control: MenuSoundControl) -> Bool { if case .slider = control.face { return true }; return false }
        func invalid(_ why: String) { check(false, "\(name) INVALID setup: \(why)") }

        // Controls are read once from the card shown before any edit.
        guard let opening = f.app.menuData?.assignments.first, let binding = opening.binding else { invalid("no Safari card"); return }
        let volume = all(opening).first { $0.title == "Volume" }
        let choice = opening.controls.first { if case .choice = $0.face { return true }; return false }
        let extra = UUID(), link = UUID()
        // The linked card shows no slider of its own, so its root gets one in setup (`extra`) and that is dragged.
        let draggedAddress: LibraryControlAddress
        switch act.fixture {
        case .everyday:
            guard let softer = all(opening).first(where: { $0.title == "Softer" }) else { invalid("no Softer slider on the card"); return }
            draggedAddress = softer.address
        case .filters:
            guard let slider = all(opening).first(where: isSlider) else { invalid("no slider on the Filters card"); return }
            draggedAddress = slider.address
        case .linked: draggedAddress = LibraryControlAddress(path: [], control: extra)
        }
        let draggedID = draggedAddress.control

        let commands = TNFEditorCommands(app: f.app)
        try await commands.select(.use(binding)); await f.app.editor.displaySettled()
        try await commands.refresh(); await f.app.editor.displaySettled()
        if act != .useLibraryMove { try commands.startEditing() }

        func mapEdit(_ command: LibraryMappingCommand, path: [UUID] = []) async throws { try await commands.mapping(command, path: path) }
        func insertableKind() -> String? {
            commands.edit?.kinds.first(where: { $0.type == "gain" && $0.canInsert })?.type ?? commands.edit?.kinds.first(where: \.canInsert)?.type
        }
        func addNewPart() async throws -> UUID? {
            guard let type = insertableKind() else { return nil }
            let before = Set(commands.edit?.parts.map(\.id) ?? [])
            try await commands.command(.addPart(type: type, at: 0))
            return commands.edit?.parts.map(\.id).first { !before.contains($0) }
        }
        func createExtra() async throws { try await mapEdit(.create(.slider(id: extra, title: "Extra", initial: 0.5, waypoints: [0, 0.5, 1]))) }
        func connectExtra() async throws {
            guard let volume else { throw HostedError.setup("no Volume control") }
            try await mapEdit(.connect(id: link, source: LibraryMappingSource(extra), target: .control(site: nil, control: volume.id, axis: .value)))
        }
        /// A continuous setting; `free` prefers one no control drives yet.
        func continuousSetting(free: Bool = false) -> (part: UUID, setting: LibraryEditSetting)? {
            let candidates = (commands.edit?.parts ?? []).flatMap { part in
                part.settings.filter { !$0.specification.discrete }.map { (part: part.id, setting: $0) }
            }
            return (free ? candidates.first(where: { $0.setting.sourceControls.isEmpty }) : nil) ?? candidates.first
        }
        let choiceLink = UUID(), door = UUID()
        func siteOfReference() -> UUID? {
            commands.edit?.pieces.lazy.compactMap { piece -> UUID? in
                if case .reference(let value, _, _) = piece { return value }; return nil
            }.first
        }

        // Setup edits finish before the menu reopens and the drag begins, so a setup edit that is itself a barrier
        // retires nothing under test.
        var part: UUID?, site: UUID?, curve: LibraryMappingSummary?, forwardTarget: LibraryControlAddress?
        do {
            switch act {
            case .connect, .removeControl, .connectOptions, .connectLegacy: try await createExtra()
            case .removeBinding, .repair: try await createExtra(); try await connectExtra()
            case .sourceValue:
                // A choice source gives the binding per-option source values.
                guard let choice else { invalid("no choice control"); return }
                try await createExtra()
                try await mapEdit(.connect(id: choiceLink, source: LibraryMappingSource(choice.id), target: .control(site: nil, control: extra, axis: .value)))
            case .makeLocalAndForward:
                site = siteOfReference()
                guard let site else { invalid("linked sound has no reference piece"); return }
                try await createExtra(); try await commands.refresh()
                // A slider inside the referenced Everyday, which the root slider will be forwarded to.
                forwardTarget = commands.projection?.mappings.descriptors.first { descriptor in
                    guard descriptor.address.path == [site], let face = descriptor.presentation?.face, case .slider = face else { return false }
                    return true
                }?.address
                guard forwardTarget != nil else { invalid("no child slider inside the referenced sound"); return }
            case .sameForAll:
                guard let choice else { invalid("no choice control"); return }
                try await mapEdit(.differentForOptions(source: draggedID, selector: choice.id))
            case .removePart, .undo, .discard:
                part = try await addNewPart()
                guard part != nil else { invalid("no insertable part kind"); return }
            case .redo:
                part = try await addNewPart()
                guard part != nil else { invalid("no insertable part kind"); return }
                try await commands.history(redo: false)
            case .makeLocal:
                site = siteOfReference()
                guard site != nil else { invalid("linked sound has no reference piece"); return }
                try await createExtra()
            case .applyOption:
                // A choice made here: option edits are refused on a sound with option-tab controls, as Everyday has.
                let options = [LibraryOption(id: UUID(), title: "A", position: 0), LibraryOption(id: UUID(), title: "B", position: 0.5),
                    LibraryOption(id: UUID(), title: "C", position: 1)]
                try await mapEdit(.create(.choice(id: door, title: "Door", options: options, initial: options[0].id)))
            case .lane, .point, .stretch, .insertPoint, .curveNextSample:
                // The dragged slider's own curve. Quick-menu Everyday already keeps its mappings as bindings.
                try await createExtra(); try await connectExtra(); try await commands.refresh()
                curve = commands.projection?.mappings.bindings.first { $0.source.control == draggedID && $0.selector == nil && $0.lane != nil }
                guard curve != nil else { invalid("no curve from the dragged slider after promotion"); return }
            default: break
            }
        } catch { invalid("setup edit threw: \(error)"); return }

        await f.app.editor.displaySettled()
        await f.app.menuOpened().value
        guard let card = f.app.menuData?.assignments.first, let control = all(card).first(where: { $0.address == draggedAddress }) else {
            invalid("card or dragged control missing after setup"); return
        }
        let receipts = HostedReceipts()
        f.app.admissionDecided = { [receipts] _, outcome in receipts.outcomes.append(outcome) }
        let token = try f.begin()
        func sample(_ value: Double) async -> (result: String, receipt: LibraryAppSession.AdmissionOutcome?) {
            receipts.outcomes = []
            let result = await f.move(value, token: token, card: card, control: control)
            return (result, receipts.outcomes.first)
        }
        func refused(_ s: (result: String, receipt: LibraryAppSession.AdmissionOutcome?)) -> Bool { s.receipt == .superseded && s.result == "superseded" }
        func applied(_ s: (result: String, receipt: LibraryAppSession.AdmissionOutcome?)) -> Bool {
            s.receipt == .admitted && s.result != "superseded" && s.result != "failure"
        }
        let first = await sample(0.3), second = await sample(0.4)
        guard applied(first), applied(second) else {
            invalid("pre-edit drag samples were not applied: \(first) \(second)"); f.end(); _ = await f.app.gestureSave?.value; return
        }

        // The owner's complete program now. A read flushes the drag's latest value first and is not a barrier (A-K0).
        func program() async throws -> ListeningRenderSnapshot {
            ListeningRenderSnapshot(library: try await f.app.coordinator.editorQuery { try await $0.snapshot() }.0)
        }
        var preEdit: ListeningRenderSnapshot?
        if act == .curveNextSample { preEdit = try await program() }

        // The editor command under test, through the real editor entry.
        var libraryMoveReceipt: LibraryAppSession.AdmissionOutcome?
        let outcome: String
        do {
            switch act {
            case .create: try await mapEdit(.create(.slider(id: UUID(), title: "Extra", initial: 0.5, waypoints: [0, 0.5, 1])))
            case .connect: try await connectExtra()
            case .removeBinding: try await mapEdit(.removeBinding(link))
            case .removeControl: try await mapEdit(.removeControl(extra))
            case .differentForOptions:
                guard let choice else { throw HostedError.setup("no choice control") }
                try await mapEdit(.differentForOptions(source: draggedID, selector: choice.id))
            case .sameForAll:
                // Preview after the last pre-edit sample and apply at once: the preview is bound to the editor's sequence.
                try await commands.previewSameForAll(path: [], source: draggedID)
                try await commands.applySameForAll()
            case .makeLocal:
                guard let site else { throw HostedError.setup("no site") }
                try await mapEdit(.makeLocal(path: [site]))
            case .addPart:
                guard let type = insertableKind() else { throw HostedError.setup("no insertable part kind") }
                try await commands.command(.addPart(type: type, at: 0))
            case .removePart:
                guard let part else { throw HostedError.setup("no part") }
                try await commands.command(.removePart(part))
            case .reorderParts:
                let ids = commands.edit?.parts.map(\.id) ?? []
                guard ids.count >= 2 else { throw HostedError.setup("fewer than two parts") }
                try await commands.command(.reorderParts(Array(ids.reversed())))
            case .applyOption:
                // The Door choice made in setup has three options.
                try await commands.previewOption(LibraryControlAddress(path: [], control: door), mutation: .add(id: UUID(), title: "Extra option", at: 3))
                try await commands.applyOption()
            case .undo: try await commands.history(redo: false)
            case .redo: try await commands.history(redo: true)
            case .discard: try await commands.discard()
            case .moveControl:
                guard let volume else { throw HostedError.setup("no Volume control") }
                try await commands.move(volume.address, to: 0.3)
            case .setPhysical:
                guard let target = commands.edit?.parts.lazy.compactMap({ part -> (UUID, LibraryEditSetting)? in
                    part.settings.first { !$0.specification.discrete }.map { (part.id, $0) }
                }).first else { throw HostedError.setup("no continuous setting") }
                let value = try target.1.specification.physical(0.5)
                try await commands.consume(commands.admitPhysical(part: target.0, parameter: target.1.parameter, value: value))
            case .gesture:
                guard let volume else { throw HostedError.setup("no Volume control") }
                try commands.beginPositionGesture(volume.address)
                try await commands.move(volume.address, to: 0.3)
                try await commands.endPositionGesture()
            case .lane, .curveNextSample:
                guard let curve, let lane = curve.lane else { throw HostedError.setup("no curve") }
                let flipped = try LibraryMappingLane(points: lane.points.map { LibraryLanePoint($0.position, 1 - $0.value) },
                    stretches: try lane.stretches().map(\.kind))
                try await mapEdit(.lane(binding: curve.id, option: nil, lane: flipped), path: curve.path)
            case .point:
                guard let curve, let last = curve.lane?.points.last else { throw HostedError.setup("no curve point") }
                try await mapEdit(.point(binding: curve.id, option: nil, position: last.position, value: last.value > 0.5 ? 0.25 : 0.75), path: curve.path)
            case .stretch:
                guard let curve, let lane = curve.lane, let kind = try lane.stretches().first?.kind else { throw HostedError.setup("no stretch") }
                try await mapEdit(.stretch(binding: curve.id, option: nil, index: 0, shape: kind == .curve ? .straight : .curve, jump: 0), path: curve.path)
            case .showAtTop:
                guard let target = (commands.edit?.parts ?? []).lazy.compactMap({ part -> (UUID, String)? in
                    part.settings.first { !$0.isShownAtTop && !$0.specification.discrete }.map { (part.id, $0.parameter) }
                }).first else { throw HostedError.setup("no setting that is not already shown") }
                try await commands.command(.showAtTop(part: target.0, parameter: target.1, title: "Shown"))
            case .choiceOptions:
                // Same options in reverse order: each option now sits at another position on the card.
                guard let choice, case .choice(let options) = choice.face, options.count >= 2 else { throw HostedError.setup("no choice with two options") }
                let reordered = zip(options.reversed(), options).map { LibraryOption(id: $0.id, title: $0.title, position: $1.position) }
                try await mapEdit(.choiceOptions(control: choice.id, options: reordered, tables: [:]), path: choice.address.path)
            case .connectOptions:
                guard let volume, let choice else { throw HostedError.setup("no Volume or choice control") }
                try await mapEdit(.connectOptions(id: link, source: LibraryMappingSource(extra),
                    target: .control(site: nil, control: volume.id, axis: .value), selector: choice.id))
            case .connectLegacy:
                guard let target = continuousSetting(free: true) else { throw HostedError.setup("no continuous setting") }
                try await mapEdit(.connectLegacy(source: LibraryMappingSource(extra), part: target.part, parameter: target.setting.parameter))
            case .repair:
                guard let target = continuousSetting(free: true) else { throw HostedError.setup("no continuous setting") }
                try await mapEdit(.repair(binding: link, target: .setting(part: target.part, parameter: target.setting.parameter)))
            case .makeLocalAndForward:
                guard let forwardTarget else { throw HostedError.setup("no child slider") }
                try await mapEdit(.makeLocalAndForward(source: LibraryMappingSource(extra), target: forwardTarget, axis: .value))
            case .insertPoint:
                guard let curve, let points = curve.lane?.points, points.count >= 2 else { throw HostedError.setup("no curve with two points") }
                try await mapEdit(.insertPoint(binding: curve.id, option: nil, position: (points[0].position + points[1].position) / 2), path: curve.path)
            case .bypassPart:
                guard let part = commands.edit?.parts.first?.id else { throw HostedError.setup("no part") }
                try await commands.quickBypass(part, bypassed: true)
            case .rename:
                guard let volume, let token = commands.adapter.token else { throw HostedError.setup("no Volume control or editor token") }
                try await commands.renameControl(token, path: volume.address.path, control: volume.id, title: "Loudness")
            case .sourceValue:
                guard let choice, case .choice(let options) = choice.face, let option = options.first else { throw HostedError.setup("no choice option") }
                try await mapEdit(.sourceValue(binding: choiceLink, selectorOption: nil, sourceOption: option.id, value: 0.7))
            case .settingBase:
                guard let target = continuousSetting() else { throw HostedError.setup("no continuous setting") }
                try await mapEdit(.settingBase(part: target.part, parameter: target.setting.parameter, normalized: 0.5))
            case .useLibraryMove:
                // Not editing: the editor sends `.libraryMove`, a move with no card (card nil).
                guard let volume else { throw HostedError.setup("no Volume control") }
                receipts.outcomes = []
                try await commands.move(volume.address, to: 0.3)
                libraryMoveReceipt = receipts.outcomes.first
            }
            outcome = "applied"
        } catch let failure as TNFEditorActionFailure {
            outcome = "refused by the model: \(failure.underlying)"
        } catch { outcome = "not run: \(error)" }
        guard outcome == "applied" else {
            check(false, "\(name) INVALID the editor command did not apply (\(outcome))")
            f.end(); _ = await f.app.gestureSave?.value; return
        }

        // curveNextSample: `postEdit` is the held value through the new curve. Every program playback receives for the
        // next sample must be that or the new value through the new curve (`nextSample`); one through the old curve is neither.
        var postEdit: ListeningRenderSnapshot?, nextSample: ListeningRenderSnapshot?, delivered: [ListeningRenderSnapshot] = []
        if act == .curveNextSample {
            postEdit = try await program()
            await f.app.coordinator.refresh(mode: .positions)
            guard postEdit != preEdit else {
                invalid("the curve edit changed no program at the held value, so the next sample cannot show which curve applies")
                f.end(); _ = await f.app.gestureSave?.value; return
            }
        }
        let deliveredBefore = f.playback.count
        let third = await sample(0.6)
        if act == .curveNextSample {
            await f.app.coordinator.refresh(mode: .positions)
            nextSample = try await program()
            delivered = Array(f.playback[deliveredBefore...])
        }
        let fourth = await sample(0.8)
        f.end(); _ = await f.app.gestureSave?.value
        let saved = try await f.finish().uses.first { $0.id == binding.use }?.positions[draggedID]
        let values = "pre=\(first),\(second) post=\(third),\(fourth) libraryMove=\(String(describing: libraryMoveReceipt)) saved=\(String(describing: saved))"
        if act.retires {
            check(refused(third) && refused(fourth), "\(name) the editor edit retires the held drag; later samples are refused at admission: \(values)")
            // A child control's position is not keyed by its bare id in the snapshot; the admission check carries makeLocal.
            if act.fixture != .linked {
                check(saved != .scalar(0.6) && saved != .scalar(0.8), "\(name) reopen holds no sample sent after the edit: \(values)")
            }
        } else {
            check(applied(third) && applied(fourth) && (act != .useLibraryMove || libraryMoveReceipt == .admitted),
                "\(name) the same drag continues after a value change: \(values)")
            check(saved == .scalar(0.8), "\(name) reopen shows the drag's last sample 0.8: \(values)")
        }
        if act == .curveNextSample, let postEdit, let nextSample {
            let throughNew = delivered.filter { $0 == nextSample }.count, held = delivered.filter { $0 == postEdit }.count
            check(nextSample != postEdit && delivered.last == nextSample && throughNew + held == delivered.count,
                "\(name) the drag's next sample after a curve edit reaches playback through the new curve: delivered=\(delivered.count) throughNewCurve=\(throughNew) heldValue=\(held) other=\(delivered.count - throughNew - held) sampleMoved=\(nextSample != postEdit)")
        }
    }
}
