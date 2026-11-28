import Foundation
import CryptoKit
import SoundModel
import SessionStore

// Keeping the older library before a saved-format raise.
//
// The first write that raises the file's "schema" is preceded by a copy of the file as it was, kept in
// the same folder and named by the rule in `copyURL`. One copy per raise. A write that does not raise,
// a first write to a missing file and an open make no copy and leave the folder as it was. If the copy
// cannot be kept, the raising write does not happen and the save reports one refusal.
//
// The raise used here is the one this build already has: an editor edit that adds a mapping moves a
// schema 5 library to schema 6. The cases only read the schema number and the folder, so they hold for
// any later raise too. Temporary directories only; no app, audio or devices.
public enum LibraryBackupCases {
    static let limits = try! LibraryLimits(maximumBytes: 4_000_000, maximumRevisions: 128)
    static let target = "test.raise"

    /// The copy-name rule under test: `<stem>.schema<old>-<first 8 hex of SHA-256 of the kept bytes>.<ext>`,
    /// next to the library. Kept in one place so a change to the rule is a one-line edit.
    static func copyURL(for library: URL, keeping bytes: Data, schema: Int) -> URL {
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined().prefix(8)
        let stem = library.deletingPathExtension().lastPathComponent
        return library.deletingLastPathComponent()
            .appendingPathComponent("\(stem).schema\(schema)-\(digest).\(library.pathExtension)")
    }
    static func schema(_ data: Data) throws -> Int {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let value = object["schema"] as? Int else { throw CheckFailure.failed("library bytes carry no integer schema") }
        return value
    }
    /// Names of every entry in the library's folder other than the library itself, hidden ones included,
    /// sorted. A leaked temporary file beside the library therefore fails the case that made it.
    static func others(besides library: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(at: library.deletingLastPathComponent(),
            includingPropertiesForKeys: nil, options: [])
            .map(\.lastPathComponent).filter { $0 != library.lastPathComponent }.sorted()
    }
    static func modified(_ url: URL) throws -> Date? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
    }
    static func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    }
    static func store(_ url: URL) -> LibrarySessionFile { LibrarySessionFile(url: url, maximumBytes: limits.maximumBytes) }
    static func refused(_ outcome: LibraryWriteOutcome) -> Bool {
        if case .refused = outcome { return true }
        return false
    }

    /// Writes a library whose saved format can still rise: one empty custom sound assigned to `target`.
    /// The file does not exist before, so these are first writes. Returns the custom sound's ID.
    @discardableResult
    static func writeLowerLibrary(_ url: URL) async throws -> UUID {
        let session = try await SoundLibrarySession(persistence: store(url), limits: limits)
        let created = try await session.createEmpty(name: "Raise fixture")
        try check(created.acceptedReference != nil, "fixture: empty custom sound commits")
        let selected = try await session.select(created.candidate.definition, on: target)
        try check(selected.outcome == .committed, "fixture: assignment commits")
        return created.candidate.definition
    }

    /// Opens the library from disk in a fresh session and stages, without saving, an edit whose save
    /// needs a higher schema (two gain parts driven by a slider through mappings).
    static func stageRaise(_ url: URL) async throws -> (SoundLibrarySession, LibraryEditSnapshot) {
        let session = try await SoundLibrarySession(persistence: store(url), limits: limits)
        let state = try await session.snapshot()
        guard let assignment = state.assignments.first(where: { $0.target == target }),
              let use = state.uses.first(where: { $0.id == assignment.use }) else {
            throw CheckFailure.failed("fixture assignment missing after reopen")
        }
        let binding = LibraryBinding(assignment: assignment.id, use: use.id, target: target)
        var edit = try await session.beginEdit(.use(binding), admission: { _ in })
        func apply(_ command: LibraryEditCommand) async throws {
            edit = try await session.edit(edit.handle, expectedGeneration: edit.generation, command: command)
        }
        // The opening steps of MappingOwnerChecks, which reach schema 6. The gain parts and their base
        // settings do not raise on their own; `addMappings` adds the steps that do.
        try await apply(.addPart(type: "gain", at: 0)); try await apply(.addPart(type: "gain", at: 1))
        let gainA = edit.parts[0].id, gainB = edit.parts[1].id
        try await apply(.mapping(path: [], .settingBase(part: gainA, parameter: "gainDb", normalized: 0.5)))
        try await apply(.mapping(path: [], .settingBase(part: gainB, parameter: "gainDb", normalized: 0.5)))
        return (session, try await addMappings(session, edit))
    }

    /// The four mapping steps, in one place so the fall-then-rise case can undo exactly these and add them
    /// again. The first connection to a setting must come from a choice or carry a selector
    /// (MappingCommands' default branch), so the slider is connected through `connectOptions` first.
    static let mappingSteps = 4
    static func addMappings(_ session: SoundLibrarySession, _ start: LibraryEditSnapshot) async throws -> LibraryEditSnapshot {
        var edit = start
        func map(_ command: LibraryMappingCommand) async throws {
            edit = try await session.edit(edit.handle, expectedGeneration: edit.generation, command: .mapping(path: [], command))
        }
        let gainA = edit.parts[0].id, gainB = edit.parts[1].id
        let amount = UUID(), awning = UUID(), off = UUID(), on = UUID()
        try await map(.create(.slider(id: amount, title: "Amount", initial: 0.5, waypoints: [0, 0.5, 1])))
        try await map(.create(.choice(id: awning, title: "Awning", options: [LibraryOption(id: off, title: "Off", position: 0),
                                                                             LibraryOption(id: on, title: "On", position: 1)], initial: off)))
        try await map(.connectOptions(id: UUID(), source: LibraryMappingSource(amount),
                                      target: .setting(part: gainA, parameter: "gainDb"), selector: awning))
        try await map(.connect(id: UUID(), source: LibraryMappingSource(amount), target: .setting(part: gainB, parameter: "gainDb")))
        return edit
    }

    /// Raise, fall, raise again: each raise keeps its own copy of the file just before it, the save that
    /// lowers the schema and the save after it keep none, and the first copy is left untouched.
    /// The fall undoes the four mapping steps: undo restores the payload saved before them, whose
    /// version was never promoted, while removing bindings one by one would leave the version at 4
    /// (`LibraryPayload.replacing` keeps `canonicalVersion == 4`).
    public static func fallThenRiseKeepsASecondCopy(_ directory: URL) async throws {
        let url = directory.appendingPathComponent("library.json")
        let custom = try await writeLowerLibrary(url)
        let original = try Data(contentsOf: url)
        let low = try schema(original)
        var (session, edit) = try await stageRaise(url)
        let first = try await session.checkpointEdit(edit.handle, expectedGeneration: edit.generation)
        let high = try schema(Data(contentsOf: url))
        try check(first.outcome == .committed && high > low, "precondition: first save raised the schema \(low) -> \(high)")
        let copyA = copyURL(for: url, keeping: original, schema: low)
        try check(try others(besides: url) == [copyA.lastPathComponent], "first raise keeps copy A")
        let dateA = try modified(copyA)

        for _ in 0..<mappingSteps { edit = try await session.undoEdit(edit.handle, expectedGeneration: edit.generation) }
        let fall = try await session.checkpointEdit(edit.handle, expectedGeneration: edit.generation)
        let fallenSchema = try schema(Data(contentsOf: url))
        try check(fall.outcome == .committed && fallenSchema == low,
                  "precondition: with the mappings undone the save falls back to schema \(low)")
        try check(try others(besides: url) == [copyA.lastPathComponent], "a save that lowers the schema keeps no copy")

        let renamed = try await session.renameDefinition(custom, name: "Fallen fixture")
        let beforeRise = try Data(contentsOf: url)
        let renamedSchema = try schema(beforeRise)
        try check(renamed.outcome == .committed && renamedSchema == low, "precondition: a change after the fall commits at schema \(low)")
        try check(try others(besides: url) == [copyA.lastPathComponent], "a save after the fall that does not raise keeps no copy")

        edit = try await addMappings(session, try await session.inspectEdit(edit.handle))
        let second = try await session.checkpointEdit(edit.handle, expectedGeneration: edit.generation)
        let again = try schema(Data(contentsOf: url))
        try check(second.outcome == .committed && again > low, "precondition: the mappings added again raise the schema \(low) -> \(again)")
        let copyB = copyURL(for: url, keeping: beforeRise, schema: low)
        try check(copyB.lastPathComponent != copyA.lastPathComponent, "precondition: the two raises start from different bytes")
        try check(try others(besides: url) == [copyA.lastPathComponent, copyB.lastPathComponent].sorted(),
                  "second raise keeps copy B beside copy A and nothing else")
        try check(try Data(contentsOf: copyB) == beforeRise, "copy B is byte-identical to the file just before the second raise")
        try check(try Data(contentsOf: copyA) == original && (try modified(copyA)) == dateA, "copy A is left untouched")
    }

    /// Raise: exactly one copy, named for the older schema, byte-identical to the file before the write.
    public static func raiseKeepsOneCopy(_ directory: URL) async throws {
        let url = directory.appendingPathComponent("library.json")
        try await writeLowerLibrary(url)
        let before = try Data(contentsOf: url)
        let oldSchema = try schema(before)
        try check(try others(besides: url).isEmpty, "precondition: first writes to a missing file keep no copy")
        let (session, edit) = try await stageRaise(url)
        try check(try Data(contentsOf: url) == before, "staging an unsaved edit writes nothing")
        let commit = try await session.checkpointEdit(edit.handle, expectedGeneration: edit.generation)
        let after = try Data(contentsOf: url)
        let newSchema = try schema(after)
        try check(commit.outcome == .committed && newSchema > oldSchema,
                  "precondition: the edit's save raised the schema \(oldSchema) -> \(newSchema)")
        let expected = copyURL(for: url, keeping: before, schema: oldSchema)
        try check(try others(besides: url) == [expected.lastPathComponent],
                  "raise keeps exactly one copy, named for schema \(oldSchema)")
        try check(try Data(contentsOf: expected) == before, "the copy is byte-identical to the file as it was before the raise")
    }

    /// After a raise, later saves at the same schema (same session, then a fresh reopen) keep no second copy.
    public static func saveAfterRaiseKeepsNoSecondCopy(_ directory: URL) async throws {
        let url = directory.appendingPathComponent("library.json")
        let custom = try await writeLowerLibrary(url)
        let before = try Data(contentsOf: url)
        let oldSchema = try schema(before)
        let (session, edit) = try await stageRaise(url)
        let raise = try await session.checkpointEdit(edit.handle, expectedGeneration: edit.generation)
        let raised = try Data(contentsOf: url)
        let raisedSchema = try schema(raised)
        try check(raise.outcome == .committed && raisedSchema > oldSchema, "precondition: first save raised the schema")
        let expected = copyURL(for: url, keeping: before, schema: oldSchema)
        let kept = try others(besides: url)
        let keptDate = try modified(expected)

        let renamed = try await session.renameDefinition(custom, name: "Raise fixture renamed")
        let second = try Data(contentsOf: url)
        let secondSchema = try schema(second)
        try check(renamed.outcome == .committed && second != raised && secondSchema == raisedSchema,
                  "precondition: second save commits new bytes at the same schema")
        try check(try others(besides: url) == kept, "second save after a raise keeps no second copy")
        try check(try Data(contentsOf: expected) == before && (try modified(expected)) == keptDate,
                  "second save leaves the first copy untouched")

        let reopened = try await SoundLibrarySession(persistence: store(url), limits: limits)
        let again = try await reopened.renameDefinition(custom, name: "Raise fixture again")
        let third = try Data(contentsOf: url)
        let thirdSchema = try schema(third)
        try check(again.outcome == .committed && thirdSchema == raisedSchema, "precondition: save after reopen commits at the same schema")
        try check(try others(besides: url) == kept, "save after reopening a raised library keeps no copy")
    }

    /// Saves that do not raise, including first writes to a missing file, keep no copy.
    public static func nonRaisingSavesKeepNoCopy(_ directory: URL) async throws {
        let url = directory.appendingPathComponent("library.json")
        let custom = try await writeLowerLibrary(url)
        try check(try others(besides: url).isEmpty, "first writes to a missing file keep no copy")
        let before = try Data(contentsOf: url)
        let oldSchema = try schema(before)
        let session = try await SoundLibrarySession(persistence: store(url), limits: limits)
        let renamed = try await session.renameDefinition(custom, name: "Not raised")
        let detached = try await session.select(nil, on: target)
        let after = try Data(contentsOf: url)
        let newSchema = try schema(after)
        try check(renamed.outcome == .committed && detached.outcome == .committed && after != before && newSchema == oldSchema,
                  "precondition: two saves committed new bytes at the same schema \(oldSchema)")
        try check(try others(besides: url).isEmpty, "saves that do not raise keep no copy")
    }

    /// Opening, by either public path, writes nothing: bytes, modification date and folder stay as they were,
    /// both for a lower library and for one that has already been raised.
    public static func openWritesNothing(_ directory: URL) async throws {
        let url = directory.appendingPathComponent("library.json")
        try await writeLowerLibrary(url)
        func expectOpenWritesNothing(_ label: String) async throws {
            let bytes = try Data(contentsOf: url), date = try modified(url), folder = try others(besides: url)
            guard case .existing(let opened) = await SoundLibrarySession.open(persistence: store(url), limits: limits) else {
                throw CheckFailure.failed("\(label) library opens as existing")
            }
            _ = try await opened.snapshot()
            let direct = try await SoundLibrarySession(persistence: store(url), limits: limits)
            _ = try await direct.snapshot()
            try check(try Data(contentsOf: url) == bytes && (try modified(url)) == date && (try others(besides: url)) == folder,
                      "opening a \(label) library writes nothing and keeps no copy")
        }
        try await expectOpenWritesNothing("lower")
        let oldSchema = try schema(Data(contentsOf: url))
        let (session, edit) = try await stageRaise(url)
        let raise = try await session.checkpointEdit(edit.handle, expectedGeneration: edit.generation)
        let raisedSchema = try schema(Data(contentsOf: url))
        try check(raise.outcome == .committed && raisedSchema > oldSchema, "precondition: library raised before the second open")
        try await expectOpenWritesNothing("raised")
    }

    /// The copy cannot be kept (its path is taken by a folder): the raising write does not happen,
    /// the save reports one refusal, and the edit shows the existing refused state.
    public static func copyFailureRefusesTheRaise(_ directory: URL) async throws {
        let url = directory.appendingPathComponent("library.json")
        try await writeLowerLibrary(url)
        let before = try Data(contentsOf: url)
        let oldSchema = try schema(before)
        let expected = copyURL(for: url, keeping: before, schema: oldSchema)
        try FileManager.default.createDirectory(at: expected, withIntermediateDirectories: false)
        let (session, edit) = try await stageRaise(url)
        let commit = try await session.checkpointEdit(edit.handle, expectedGeneration: edit.generation)
        try check(refused(commit.outcome), "a raise whose copy cannot be kept is refused")
        try check(try Data(contentsOf: url) == before, "the refused raise leaves the library byte-identical")
        try check(try others(besides: url) == [expected.lastPathComponent] && isDirectory(expected)
                  && (try FileManager.default.contentsOfDirectory(atPath: expected.path)).isEmpty,
                  "the refused raise leaves no partial copy and does not disturb what holds the path")
        let shown = try await session.inspectEdit(edit.handle)
        guard case .refused = shown.durability else { throw CheckFailure.failed("edit durability is refused after the failed copy") }
        try check(true, "the edit reports the refusal through its existing refused state")
    }

    /// Once the copy's path is free again, saving the same edit keeps the copy and then raises.
    public static func retryAfterCopyFailureRaises(_ directory: URL) async throws {
        let url = directory.appendingPathComponent("library.json")
        try await writeLowerLibrary(url)
        let before = try Data(contentsOf: url)
        let oldSchema = try schema(before)
        let expected = copyURL(for: url, keeping: before, schema: oldSchema)
        try FileManager.default.createDirectory(at: expected, withIntermediateDirectories: false)
        let (session, edit) = try await stageRaise(url)
        let first = try await session.checkpointEdit(edit.handle, expectedGeneration: edit.generation)
        try check(refused(first.outcome) && (try Data(contentsOf: url)) == before, "precondition: first raise refused, library unchanged")
        try FileManager.default.removeItem(at: expected)
        let current = try await session.inspectEdit(edit.handle)
        let retry = try await session.checkpointEdit(current.handle, expectedGeneration: current.generation)
        let after = try Data(contentsOf: url)
        let newSchema = try schema(after)
        try check(retry.outcome == .committed && newSchema > oldSchema, "retry raises once the copy's path is free")
        try check(try others(besides: url) == [expected.lastPathComponent] && (try Data(contentsOf: expected)) == before,
                  "retry keeps exactly one copy of the file as it was")
    }

    /// A different file already holds the copy's name: it is not overwritten, and the raise is refused.
    public static func foreignFileAtCopyNameIsNotOverwritten(_ directory: URL) async throws {
        let url = directory.appendingPathComponent("library.json")
        try await writeLowerLibrary(url)
        let before = try Data(contentsOf: url)
        let oldSchema = try schema(before)
        let expected = copyURL(for: url, keeping: before, schema: oldSchema)
        let foreign = Data("kept by someone else".utf8)
        try foreign.write(to: expected)
        let (session, edit) = try await stageRaise(url)
        let commit = try await session.checkpointEdit(edit.handle, expectedGeneration: edit.generation)
        try check(try Data(contentsOf: expected) == foreign, "an existing file at the copy's name is not overwritten")
        try check(refused(commit.outcome) && (try Data(contentsOf: url)) == before,
                  "with no copy kept, the raise is refused and the library is unchanged")
        try check(try others(besides: url) == [expected.lastPathComponent], "no other copy is written instead")
    }

    /// A different file of exactly the kept file's length holds the copy's name: a size match is not taken
    /// for a match, the file is not overwritten, and the raise is refused.
    public static func sameSizeForeignFileIsNotOverwritten(_ directory: URL) async throws {
        let url = directory.appendingPathComponent("library.json")
        try await writeLowerLibrary(url)
        let before = try Data(contentsOf: url)
        let oldSchema = try schema(before)
        let expected = copyURL(for: url, keeping: before, schema: oldSchema)
        let foreign = Data(repeating: 0x20, count: before.count)
        try check(foreign.count == before.count && foreign != before, "precondition: foreign file has the same length, other bytes")
        try foreign.write(to: expected)
        let (session, edit) = try await stageRaise(url)
        let commit = try await session.checkpointEdit(edit.handle, expectedGeneration: edit.generation)
        try check(try Data(contentsOf: expected) == foreign, "a same-length file at the copy's name is not overwritten")
        try check(refused(commit.outcome) && (try Data(contentsOf: url)) == before,
                  "with no copy kept, the raise is refused and the library is unchanged")
        try check(try others(besides: url) == [expected.lastPathComponent], "no other copy is written instead")
    }

    /// The copy is kept before the library is replaced. The library file is marked immutable while its
    /// folder stays writable, so keeping the copy can succeed and the replacement after it cannot.
    /// If the copy were made after the replacement, or only once it succeeded, no copy would be present.
    public static func copyIsKeptBeforeTheReplacement(_ directory: URL) async throws {
        let url = directory.appendingPathComponent("library.json")
        try await writeLowerLibrary(url)
        let before = try Data(contentsOf: url)
        let oldSchema = try schema(before)
        let expected = copyURL(for: url, keeping: before, schema: oldSchema)
        let (session, edit) = try await stageRaise(url)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: url.path) }
        let marked = try FileManager.default.attributesOfItem(atPath: url.path)[.immutable] as? Bool
        try check(marked == true, "precondition: the library file is marked immutable")
        let commit = try await session.checkpointEdit(edit.handle, expectedGeneration: edit.generation)
        let unresolved: Bool
        if case .unresolved = commit.outcome { unresolved = true } else { unresolved = false }
        try check(refused(commit.outcome) || unresolved, "a replacement that cannot happen is refused or unresolved, as the store reports it")
        try check(try Data(contentsOf: url) == before, "the library is unchanged")
        try check(try others(besides: url) == [expected.lastPathComponent], "the copy was kept before the replacement was tried")
        try check(try Data(contentsOf: expected) == before, "the copy is byte-identical to the file as it was")
    }

    /// The same bytes are already kept under the copy's name: the copy is not rewritten and the raise proceeds.
    public static func identicalCopyAlreadyKeptIsReused(_ directory: URL) async throws {
        let url = directory.appendingPathComponent("library.json")
        try await writeLowerLibrary(url)
        let before = try Data(contentsOf: url)
        let oldSchema = try schema(before)
        let expected = copyURL(for: url, keeping: before, schema: oldSchema)
        try before.write(to: expected)
        let past = Date(timeIntervalSinceReferenceDate: 0)
        try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: expected.path)
        let (session, edit) = try await stageRaise(url)
        let commit = try await session.checkpointEdit(edit.handle, expectedGeneration: edit.generation)
        let newSchema = try schema(Data(contentsOf: url))
        try check(commit.outcome == .committed && newSchema > oldSchema, "a raise proceeds when its copy is already kept")
        try check(try Data(contentsOf: expected) == before && (try modified(expected)) == past
                  && (try others(besides: url)) == [expected.lastPathComponent],
                  "the copy already kept is not rewritten and no second copy appears")
    }
}
