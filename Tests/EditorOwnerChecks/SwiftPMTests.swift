import Foundation
import XCTest

final class EditorOwnerChecksTests: XCTestCase {
    func test_owner_history() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tnf-owner-history-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await EditorOwnerChecks.run(directory, group: "history")
    }

    func test_owner_projection() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tnf-owner-projection-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await EditorOwnerChecks.run(directory, group: "projection")
    }

    func test_owner_adapter() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tnf-owner-adapter-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await EditorOwnerChecks.run(directory, group: "adapter")
    }

    func test_owner_publication() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tnf-owner-publication-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await EditorOwnerChecks.run(directory, group: "publication")
    }

    func test_owner_ports() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tnf-owner-ports-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await EditorOwnerChecks.run(directory, group: "ports")
    }
}
