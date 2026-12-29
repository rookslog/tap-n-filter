import Foundation
import SessionStoreCheckCore
import XCTest

/// One method per case, so one failure does not hide the others.
final class LibraryBackupTests: XCTestCase {
    private func inTemporaryDirectory(_ body: (URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tnf-library-backup-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await body(directory)
    }
    func test_raise_keeps_one_copy_of_the_file_as_it_was() async throws {
        try await inTemporaryDirectory(LibraryBackupCases.raiseKeepsOneCopy)
    }
    func test_save_after_raise_keeps_no_second_copy() async throws {
        try await inTemporaryDirectory(LibraryBackupCases.saveAfterRaiseKeepsNoSecondCopy)
    }
    func test_saves_that_do_not_raise_keep_no_copy() async throws {
        try await inTemporaryDirectory(LibraryBackupCases.nonRaisingSavesKeepNoCopy)
    }
    func test_open_writes_nothing() async throws {
        try await inTemporaryDirectory(LibraryBackupCases.openWritesNothing)
    }
    func test_copy_failure_refuses_the_raise() async throws {
        try await inTemporaryDirectory(LibraryBackupCases.copyFailureRefusesTheRaise)
    }
    func test_retry_after_copy_failure_raises() async throws {
        try await inTemporaryDirectory(LibraryBackupCases.retryAfterCopyFailureRaises)
    }
    func test_foreign_file_at_copy_name_is_not_overwritten() async throws {
        try await inTemporaryDirectory(LibraryBackupCases.foreignFileAtCopyNameIsNotOverwritten)
    }
    func test_same_size_foreign_file_is_not_overwritten() async throws {
        try await inTemporaryDirectory(LibraryBackupCases.sameSizeForeignFileIsNotOverwritten)
    }
    func test_copy_is_kept_before_the_replacement() async throws {
        try await inTemporaryDirectory(LibraryBackupCases.copyIsKeptBeforeTheReplacement)
    }
    func test_fall_then_rise_keeps_a_second_copy() async throws {
        try await inTemporaryDirectory(LibraryBackupCases.fallThenRiseKeepsASecondCopy)
    }
    func test_identical_copy_already_kept_is_reused() async throws {
        try await inTemporaryDirectory(LibraryBackupCases.identicalCopyAlreadyKeptIsReused)
    }
}
