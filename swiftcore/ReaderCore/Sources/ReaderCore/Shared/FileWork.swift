import Foundation
import CryptoKit

/// One actor-backed serial lane. Awaiting callers retain ordering across async file operations.
/// Cancellation does not discard queued writes: callers decide where cancellation is safe.
actor FileWork {
    private var occupied = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    var waitingCount: Int { waiters.count }

    private func acquire() async {
        if !occupied { occupied = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty { occupied = false }
        else { waiters.removeFirst().resume() }
    }

    func run<T>(_ operation: @Sendable () throws -> T) async rethrows -> T {
        await acquire()
        defer { release() }
        return try operation()
    }

    func withAccess<T>(_ operation: @Sendable () async throws -> T) async rethrows -> T {
        await acquire()
        defer { release() }
        return try await operation()
    }
}

/// Reuses the digest only while the same canonical file keeps its size and modification time.
/// There is no suspension during stat/read/hash/stat, so concurrent requests share one calculation.
actor PDFHashCache {
    static let shared = PDFHashCache()

    private struct Signature: Equatable {
        var size: Int64
        var modified: Date
    }
    private struct Entry {
        var signature: Signature
        var digest: String
    }
    private var entries: [String: Entry] = [:]
    private let read: @Sendable (URL) throws -> Data
    private(set) var calculationCount = 0

    init(read: @escaping @Sendable (URL) throws -> Data = { try Data(contentsOf: $0) }) {
        self.read = read
    }

    private func signature(_ url: URL) throws -> Signature {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let size = attributes[.size] as? NSNumber, let modified = attributes[.modificationDate] as? Date else {
            throw CocoaError(.fileReadUnknown)
        }
        return Signature(size: size.int64Value, modified: modified)
    }

    func sha256(_ source: URL) throws -> String {
        let url = source.standardizedFileURL.resolvingSymlinksInPath()
        let path = url.path
        for _ in 0..<3 {
            let before = try signature(url)
            if let entry = entries[path], entry.signature == before { return entry.digest }
            let bytes = try read(url)
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            calculationCount += 1
            let after = try signature(url)
            if before == after && Int64(bytes.count) == after.size {
                entries[path] = Entry(signature: after, digest: digest)
                return digest
            }
            entries.removeValue(forKey: path)
        }
        // Do not certify/cache a moving source as though it were the same PDF.
        throw CocoaError(.fileReadUnknown)
    }
}
