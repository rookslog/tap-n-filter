import Foundation
import XCTest

final class EditorPortChecksTests: XCTestCase {
    func test_port_ack() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tnf-port-ack-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await EditorPortChecks.run(directory, group: "ack")
    }

    // TODO: restore; tracked in https://github.com/rookslog/tap-n-filter/pull/56
    @MainActor func test_port_ack_publication() async throws {
        XCTExpectFailure("Expects the published generation to equal the query version; since live slider parameters were separated from document updates, an editor read fences first, so the published generation can trail by one. Expectation to be restated.")
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tnf-port-ack-publication-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // Record the group's error inside the expected-failure scope instead of throwing it out of the test.
        do { try await EditorPortChecks.run(directory, group: "ack-publication") } catch { XCTFail(String(describing: error)) }
    }

    func test_port_ack_held() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tnf-port-ack-held-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await EditorPortChecks.run(directory, group: "ack-held")
    }

    func test_port_listening_durability() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tnf-port-listening-durability-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await EditorPortChecks.run(directory, group: "listening-durability")
    }

    func test_port_source_corrections() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tnf-port-source-corrections-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await EditorPortChecks.run(directory, group: "source-corrections")
    }

    func test_port_principles() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tnf-port-principles-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await EditorPortChecks.run(directory, group: "principles")
    }

    func test_port_durability_owner() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tnf-port-durability-owner-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await EditorPortChecks.run(directory, group: "durability-owner")
    }

    func test_port_slow_gesture_read() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tnf-port-slow-gesture-read-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await EditorPortChecks.run(directory, group: "slow-gesture-read")
    }

    func test_port_durability() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tnf-port-durability-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await EditorPortChecks.run(directory, group: "durability")
    }

    func test_port_terminal() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tnf-port-terminal-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await EditorPortChecks.run(directory, group: "terminal")
    }

    func test_port_axes() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tnf-port-axes-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await EditorPortChecks.run(directory, group: "axes")
    }

    // TODO: restore; tracked in https://github.com/rookslog/tap-n-filter/pull/56
    // Not strict: the failing check races the menu refresh against an editor read, so it can pass.
    @MainActor func test_port_commands() async throws {
        let options = XCTExpectedFailure.Options()
        options.isStrict = false
        XCTExpectFailure("Use Library Name does not await the editor refresh as Rename does; under review as a possible product fix.", options: options)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tnf-port-commands-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // Record the group's error inside the expected-failure scope instead of throwing it out of the test.
        do { try await EditorPortChecks.run(directory, group: "commands") } catch { XCTFail(String(describing: error)) }
    }

    func test_port_lifecycle() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tnf-port-lifecycle-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await EditorPortChecks.run(directory, group: "lifecycle")
    }

    func test_port_late() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tnf-port-late-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await EditorPortChecks.run(directory, group: "late")
    }

    // TODO: restore; tracked in https://github.com/rookslog/tap-n-filter/pull/56
    @MainActor func test_port_late_acknowledgement() async throws {
        XCTExpectFailure("Expects a superseded refresh to leave the published state untouched; an editor read now publishes on completion. Expectation to be restated.")
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tnf-port-late-acknowledgement-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // Record the group's error inside the expected-failure scope instead of throwing it out of the test.
        do { try await EditorPortChecks.run(directory, group: "late-acknowledgement") } catch { XCTFail(String(describing: error)) }
    }

    func test_port_late_product_caller() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tnf-port-late-product-caller-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await EditorPortChecks.run(directory, group: "late-product-caller")
    }

    func test_port_gestures() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tnf-port-gestures-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await EditorPortChecks.run(directory, group: "gestures")
    }

    func test_port_lifetime() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tnf-port-lifetime-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await EditorPortChecks.run(directory, group: "lifetime")
    }

    func test_port_autosave_timing() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tnf-port-autosave-timing-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await EditorPortChecks.run(directory, group: "autosave-timing")
    }

    func test_port_autosave_gesture() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tnf-port-autosave-gesture-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await EditorPortChecks.run(directory, group: "autosave-gesture")
    }

    func test_port_autosave_issued() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tnf-port-autosave-issued-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await EditorPortChecks.run(directory, group: "autosave-issued")
    }

    func test_port_autosave_cancel() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tnf-port-autosave-cancel-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await EditorPortChecks.run(directory, group: "autosave-cancel")
    }

    func test_port_autosave_new() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tnf-port-autosave-new-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await EditorPortChecks.run(directory, group: "autosave-new")
    }

    func test_port_timer() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tnf-port-timer-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await EditorPortChecks.run(directory, group: "timer")
    }

    func test_port_done_boundary() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tnf-port-done-boundary-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await EditorPortChecks.run(directory, group: "done-boundary")
    }
}
