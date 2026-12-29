import Foundation
import SoundModel
#if SWIFT_PACKAGE
@testable import tap_n_filter
@testable import EditorCheckSupport
#endif

#if !SWIFT_PACKAGE
@main
#endif
struct EditorOwnerChecks {
    static let groups = ["history", "projection", "adapter", "publication", "ports"]
    @MainActor static func main() async {
        do {
            try await run(URL(fileURLWithPath:CommandLine.arguments[1]), group:CommandLine.arguments[2])
        }catch {print("FAIL \(error)");exit(1)}
    }
    @MainActor static func run(_ root: URL, group: String) async throws {
        switch group {
        case "history": try await ownerHistoryCases(root)
        case "projection": try await ownerProjectionCases(root)
        case "adapter": try await ownerAdapterCases(root)
        case "publication": try await ownerPublicationCases(root)
        case "ports": try await ownerPortCases(root)
        default: throw Failure(message:"unknown group")
        }
        print("PASS real editor owner group complete")
    }
}
