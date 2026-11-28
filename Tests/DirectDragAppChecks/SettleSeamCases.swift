import Foundation
@testable import SoundModel
@testable import EverydayMenu
@testable import tap_n_filter

// Session-level quiescence: behaviour checks for the wait tests use before they read settled state.
// `LibraryAppSession.quiescent()` must not return while the session (or the coordinator on its behalf) still has
// a follow-up scheduled that will request a refresh or issue a save: the wrapper task behind a live command, the
// task that observes a structural command, the debounced save, the menu-open task, and a playback change's task.
// The observable failure is a menu read that starts after `quiescent()` has returned.
// Pure fakes: no App, window, audio or disk. No case depends on a deadline to pass; deadlines only turn a hang
// into a reported failure.

private struct SettleMark: Error, CustomStringConvertible { let description: String }

private actor SettlePort: LibraryPersistence {
    private(set) var data: Data?
    private(set) var writes = 0
    init(_ data: Data?) { self.data = data }
    func load() throws -> Data? { data }
    func commit(_ value: Data) -> LibraryWriteOutcome { writes += 1; data = value; return .committed }
}

/// Counts calls from `@Sendable` closures.
private final class SettleCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func bump() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

/// The debounced save's delay. `held`: the delay waits until `open()`; otherwise it ends the save at once
/// (throws, so no checkpoint is issued). Cancellation ends a held delay as the real sleep would.
private final class SettleGate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened: Bool
    private var entries = 0
    init(held: Bool) { opened = !held }
    func open() { lock.lock(); opened = true; lock.unlock() }
    var entered: Int { lock.lock(); defer { lock.unlock() }; return entries }
    private var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return opened }
    func pass(held: Bool) async throws {
        lock.lock(); entries += 1; lock.unlock()
        guard held else { throw CancellationError() }
        while !isOpen { try await Task.sleep(for: .milliseconds(5)) }
    }
}

@MainActor private final class SettleFlag {
    var done = false
    var readsAtReturn = 0
}

@MainActor private final class SettleFixture {
    let app: LibraryAppSession
    let port: SettlePort
    let reads: SettleCounter
    let gate: SettleGate
    private var names = 0

    private init(app: LibraryAppSession, port: SettlePort, reads: SettleCounter, gate: SettleGate) {
        self.app = app; self.port = port; self.reads = reads; self.gate = gate
    }

    /// `heldSave: true`: a debounced save waits on `gate` until the case opens it.
    /// `heldSave: false`: a debounced save ends at once without writing.
    /// Live moves go through the `move:` override, so a choice click takes `live(positionOnly:)`.
    static func make(heldSave: Bool) async throws -> SettleFixture {
        let limits = try LibraryAppSession.normalLimits(), seed = SettlePort(nil)
        guard case .fresh(let seedOwner) = await SoundLibrarySession.open(persistence: seed, limits: limits, builtins: .quickMenu) else {
            throw SettleMark(description: "setup: seed library did not open fresh")
        }
        let definitions = try await seedOwner.snapshot().definitions
        guard let everyday = definitions.first(where: { $0.name == "Everyday" }) else { throw SettleMark(description: "setup: no Everyday") }
        _ = try await seedOwner.select(everyday.id, on: "com.apple.Safari")
        _ = try await seedOwner.checkpoint()
        let port = SettlePort(await seed.data), reads = SettleCounter(), gate = SettleGate(held: heldSave)
        let ordered: LibraryListeningCoordinator.Move = { _, _, _, _, _ in .changed }
        let app = LibraryAppSession(changed: {},
            read: { reads.bump(); return try await $0.menuState() },
            checkpointDelay: { [gate] in try await gate.pass(held: heldSave) },
            move: ordered)
        await app.start(persistence: port, limits: limits)
        // Setup only: let startup's own follow-ups finish whichever definition of quiescence is in force.
        try? await Task.sleep(for: .milliseconds(200))
        await app.quiescent()
        guard app.isReady else { throw SettleMark(description: "setup: session not ready") }
        return SettleFixture(app: app, port: port, reads: reads, gate: gate)
    }

    func choiceMove() throws -> EverydayMenuAction {
        guard let card = app.menuData?.assignments.first(where: { $0.bundleIdentifier == "com.apple.Safari" }),
              let binding = card.binding,
              let control = card.controls.first(where: { if case .choice = $0.face { return true }; return false }),
              case .choice(let options) = control.face, let option = options.last else {
            throw SettleMark(description: "setup: no choice control on the Safari Everyday card")
        }
        return .libraryMove(binding, control.address, .scalar(option.position))
    }

    /// Starts `quiescent()` in its own task and records reads and writes at the moment it returns.
    func startWait() -> (SettleFlag, Task<Void, Never>) {
        let flag = SettleFlag()
        let task = Task { @MainActor [app, reads] in
            await app.quiescent()
            flag.readsAtReturn = reads.value
            flag.done = true
        }
        return (flag, task)
    }

    /// Reads after the follow-ups have certainly run: a wall-clock margin, then the wait again, then another margin.
    /// The margin is what makes this independent of the definition under test.
    func settledReads() async -> Int {
        try? await Task.sleep(for: .milliseconds(150))
        await app.quiescent()
        try? await Task.sleep(for: .milliseconds(50))
        return reads.value
    }

    func nextName() -> String { names += 1; return "Settle \(names)" }
}

@MainActor private func waitUntil(_ deadline: Duration = .seconds(5), _ condition: () async -> Bool) async -> Bool {
    let clock = ContinuousClock(), end = clock.now.advanced(by: deadline)
    while clock.now < end {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}

enum SettleSeamCases {
    @MainActor private static var failures: [String] = []
    @MainActor private static func check(_ yes: Bool, _ id: String, _ message: String) {
        if !yes { failures.append(id) }
        print("SETTLE \(yes ? "PASS" : "FAIL") \(id) \(message)")
    }

    @MainActor static func run() async throws {
        failures = []
        try await q1PendingSaveIsNotQuiet()
        try await q2LiveFollowUpIsNotQuiet()
        try await q3StructuralFollowUpIsNotQuiet()
        try await q4PlaybackChangeIsNotQuiet()
        try await q5MenuOpenIsNotQuiet()
        guard failures.isEmpty else { throw SettleMark(description: "Settle seam failed: \(failures.joined(separator: ", "))") }
        print("PASS settle seam: quiescent() covers the session's scheduled follow-ups")
    }

    /// Q1: a live command's debounced save is pending work. While its delay is held, `quiescent()` stays waiting;
    /// once released, it returns only after the save's checkpoint and the refresh behind it.
    @MainActor static func q1PendingSaveIsNotQuiet() async throws {
        let f = try await SettleFixture.make(heldSave: true)
        let completed = SettleCounter()
        f.app.perfMutationCompleted = { _ in completed.bump() }
        f.app.send(try f.choiceMove())
        guard await waitUntil({ completed.value == 1 && f.gate.entered >= 1 }) else {
            throw SettleMark(description: "setup: the click did not complete and schedule a save (completed=\(completed.value) delays=\(f.gate.entered))")
        }
        f.app.perfMutationCompleted = nil
        // The click's own refresh finishes on the coordinator while the save stays held.
        try? await Task.sleep(for: .milliseconds(100))
        await f.app.coordinator.quiescent()
        let readsBefore = f.reads.value
        let (flag, wait) = f.startWait()
        // Green never returns here (the save is held); red returns within milliseconds.
        let returnedEarly = await waitUntil(.milliseconds(500)) { flag.done }
        check(!returnedEarly, "Q1a", "quiescent() keeps waiting while a debounced save is scheduled: returnedWhileHeld=\(returnedEarly)")
        f.gate.open()
        let returned = await waitUntil(.seconds(20)) { flag.done }
        wait.cancel()
        let settled = await f.settledReads()
        // The released save's checkpoint is followed by a positions refresh (one read); it must precede the return.
        check(returned && flag.readsAtReturn > readsBefore, "Q1b",
            "quiescent() returns after the released save's refresh: returned=\(returned) readsBefore=\(readsBefore) readsAtReturn=\(flag.readsAtReturn)")
        check(returned && settled == flag.readsAtReturn, "Q1c",
            "no menu read starts after quiescent() returned: readsAtReturn=\(flag.readsAtReturn) settled=\(settled)")
    }

    /// Q2: the session task behind a live command requests a refresh after the command finishes. Waiting straight
    /// after `send` must cover it. Repeated, because the red outcome depends on task resumption order.
    @MainActor static func q2LiveFollowUpIsNotQuiet() async throws {
        let f = try await SettleFixture.make(heldSave: false)
        var late = 0, unseen = 0
        let rounds = 20
        for _ in 0..<rounds {
            let completed = SettleCounter()
            f.app.perfMutationCompleted = { _ in completed.bump() }
            f.app.send(try f.choiceMove())
            await f.app.quiescent()
            let atReturn = f.reads.value, seen = completed.value
            f.app.perfMutationCompleted = nil
            let settled = await f.settledReads()
            if settled != atReturn { late += 1 }
            if seen == 0 { unseen += 1 }
        }
        check(unseen == 0, "Q2a", "quiescent() returns only after the live command's session task ran: roundsReturnedBefore=\(unseen)/\(rounds)")
        check(late == 0, "Q2b", "no menu read starts after quiescent() returned: roundsWithLateRead=\(late)/\(rounds)")
    }

    /// Q3: the task that observes a structural command requests a refresh after the command's result.
    @MainActor static func q3StructuralFollowUpIsNotQuiet() async throws {
        let f = try await SettleFixture.make(heldSave: false)
        var late = 0
        let rounds = 5
        for _ in 0..<rounds {
            f.app.createEmpty(name: f.nextName())
            await f.app.quiescent()
            let atReturn = f.reads.value
            if await f.settledReads() != atReturn { late += 1 }
        }
        check(late == 0, "Q3", "no menu read starts after quiescent() returned behind a structural command: roundsWithLateRead=\(late)/\(rounds)")
    }

    /// Q4: a playback change schedules a coordinator task that refreshes positions. Waiting straight after must cover it.
    @MainActor static func q4PlaybackChangeIsNotQuiet() async throws {
        let f = try await SettleFixture.make(heldSave: false)
        f.app.coordinator.playbackDidChange(.lane)
        await f.app.quiescent()
        let atReturn = f.reads.value
        let settled = await f.settledReads()
        check(settled == atReturn, "Q4", "no menu read starts after quiescent() returned behind a playback change: readsAtReturn=\(atReturn) settled=\(settled)")
    }

    /// Q5: `menuOpened()` schedules the menu-open read. Waiting without holding its returned task must cover it.
    @MainActor static func q5MenuOpenIsNotQuiet() async throws {
        let f = try await SettleFixture.make(heldSave: false)
        f.app.menuOpened()
        await f.app.quiescent()
        let atReturn = f.reads.value
        let settled = await f.settledReads()
        check(settled == atReturn, "Q5", "no menu read starts after quiescent() returned behind a menu open: readsAtReturn=\(atReturn) settled=\(settled)")
    }
}
