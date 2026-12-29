import CryptoKit
import Darwin
import Foundation
import SoundModel

public enum LibraryFileError: Error { case tooLarge, notLoaded }

/// Explicit URL, one writer, no App startup selection or multiprocess compare-and-swap.
///
/// Before a write that raises the saved schema above the file on disk, the file as it was is kept beside
/// it as `<stem>.schema<old>-<first 8 hex of its SHA-256>.<ext>`. One copy per raise: once the raise is
/// written, the file on disk carries the new schema and later writes at that schema keep nothing.
public actor LibrarySessionFile: LibraryPersistence {
    private let url: URL
    private let maximumBytes: Int
    private var loaded = false
    private var baseline: Data?
    /// Top-level schema of `baseline`, read from it only when a write first needs it, then carried
    /// across writes. Nil means not read yet, or `baseline` has no integer schema.
    private var baselineSchema: Int?

    public init(url: URL, maximumBytes: Int) {
        self.url = url; self.maximumBytes = maximumBytes
    }
    private func read() throws -> Data? {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            if let size = attributes[.size] as? NSNumber, size.int64Value > Int64(maximumBytes) {
                throw LibraryFileError.tooLarge
            }
            let data = try Data(contentsOf: url)
            guard data.count <= maximumBytes else { throw LibraryFileError.tooLarge }
            return data
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }
    private func setBaseline(_ data: Data?, schema: Int?) {
        baseline = data
        baselineSchema = schema
    }
    public func load() throws -> Data? {
        let data = try read(); setBaseline(data, schema: nil); loaded = true; return data
    }
    public func commit(_ data: Data) -> LibraryWriteOutcome {
        guard loaded else { return .refused(.notLoaded) }
        guard maximumBytes > 0, data.count <= maximumBytes else { return .refused(.byteLimit) }
        var outgoingSchema: Int?
        do {
            let current = try read()
            if current == data { setBaseline(data, schema: nil); return .identical }
            guard current == baseline else { return .refused(.destinationChanged) }
            if let current {
                outgoingSchema = Self.schema(of: data)
                switch keepCopyBeforeRaise(current, outgoingSchema: outgoingSchema) {
                case .notARaise:
                    break
                case .failed:
                    return .refused(.io("original bytes retained"))
                case .kept:
                    // Keeping the copy took time. If the library changed meanwhile, the raise would
                    // replace bytes that were never copied, so refuse it; the kept copy stays.
                    // A failed re-read also refuses, before anything is written.
                    let stillOnDisk = try? read()
                    guard stillOnDisk == current else { return .refused(.destinationChanged) }
                }
            }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        } catch {
            // Replacement might have succeeded before the reported failure. Never invent rollback.
            do {
                let observed = try read()
                if observed == data { setBaseline(data, schema: outgoingSchema); return .committed }
                if observed == baseline { return .refused(.io("original bytes retained")) }
                return .unresolved("I/O failure; readback differs from both candidate and baseline")
            } catch { return .unresolved("I/O failure; readback unavailable") }
        }
        setBaseline(data, schema: outgoingSchema)
        return .committed
    }
}

// MARK: - Keeping the file as it was before a schema raise

private enum LibraryCopyError: Error { case nameTaken }

/// What keeping the copy before a write came to.
private enum LibraryRaiseCopy {
    /// The write does not raise the schema; nothing was copied.
    case notARaise
    /// The write raises the schema and the copy is in place (written now, or already kept).
    case kept
    /// The write raises the schema and the copy could not be kept.
    case failed
}

private struct LibrarySchemaField: Decodable {
    let schema: Int
}

extension LibrarySessionFile {
    /// Reads only the top-level `schema` key; nested keys of the same name are not looked at.
    private static func schema(of data: Data) -> Int? {
        try? JSONDecoder().decode(LibrarySchemaField.self, from: data).schema
    }

    /// Keeps `current` (the bytes on disk) beside the library when the write raises its schema.
    /// Returns `.failed` when a raise cannot keep its copy; the caller then refuses the write.
    ///
    /// When the schema on disk reads as an integer, the write is a raise if the outgoing schema is higher,
    /// or if the outgoing data has no integer schema. When the schema on disk does not read as an integer
    /// (whatever the outgoing data holds), the write is not a raise.
    private func keepCopyBeforeRaise(_ current: Data, outgoingSchema: Int?) -> LibraryRaiseCopy {
        if baselineSchema == nil {
            baselineSchema = Self.schema(of: current)
        }
        guard let oldSchema = baselineSchema else {
            return .notARaise
        }
        if let newSchema = outgoingSchema, newSchema <= oldSchema {
            return .notARaise
        }
        let copy = copyURL(keeping: current, schema: oldSchema)
        do {
            if try isKept(current, at: copy) {
                return .kept
            }
            try writeCopy(current, to: copy)
            return .kept
        } catch {
            return .failed
        }
    }

    private func copyURL(keeping bytes: Data, schema: Int) -> URL {
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined().prefix(8)
        let stem = url.deletingPathExtension().lastPathComponent
        return url.deletingLastPathComponent()
            .appendingPathComponent("\(stem).schema\(schema)-\(digest).\(url.pathExtension)")
    }

    /// True when a regular file holding exactly `bytes` is already at `copy`; false when nothing is there.
    /// Throws when anything else holds the name, which is never overwritten.
    private func isKept(_ bytes: Data, at copy: URL) throws -> Bool {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: copy.path)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return false
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.size] as? NSNumber)?.intValue == bytes.count,
              try Data(contentsOf: copy) == bytes else {
            throw LibraryCopyError.nameTaken
        }
        return true
    }

    /// Writes the copy under a hidden temporary name in the same folder, flushes it to disk, then links it
    /// to `copy`, or, on a volume without hard links, renames it there exclusively. Neither replaces an
    /// existing entry, so the copy's name only ever holds complete bytes.
    /// The temporary name is removed whether or not the copy was kept.
    private func writeCopy(_ bytes: Data, to copy: URL) throws {
        let folder = copy.deletingLastPathComponent()
        let temporary = folder.appendingPathComponent(".\(copy.lastPathComponent).\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try bytes.write(to: temporary, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: temporary)
        defer { try? handle.close() }
        // Flush to the disk itself, not only to the drive's cache; fall back to fsync where unsupported.
        if fcntl(handle.fileDescriptor, F_FULLFSYNC) == -1 {
            try handle.synchronize()
        }
        do {
            try FileManager.default.linkItem(at: temporary, to: copy)
        } catch {
            // When something holds the name, it is reused only if it holds these bytes; anything else
            // refuses. When nothing does, the link failed for another reason (such as a volume without
            // hard links), so move the temporary file there with a rename that never replaces an entry.
            let alreadyKept = try isKept(bytes, at: copy)
            if !alreadyKept {
                guard renamex_np(temporary.path, copy.path, UInt32(RENAME_EXCL)) == 0 else {
                    throw error
                }
            }
        }
        flushFolder(folder)
    }

    /// Best effort: makes the new name itself durable before the raising write starts.
    private func flushFolder(_ folder: URL) {
        let descriptor = open(folder.path, O_RDONLY)
        guard descriptor >= 0 else { return }
        defer { _ = close(descriptor) }
        if fcntl(descriptor, F_FULLFSYNC) == -1 {
            _ = fsync(descriptor)
        }
    }
}
