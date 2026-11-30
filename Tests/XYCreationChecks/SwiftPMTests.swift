import Foundation
import XCTest

final class XYCreationChecksTests: XCTestCase {
    func test_xy_independent_axes() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tnf-xy-independent-axes-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await XYCreationChecks.run(directory)
    }
}
