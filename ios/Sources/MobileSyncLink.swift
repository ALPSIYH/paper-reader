import Foundation
import ReaderSync

/// Reader callbacks may originate on the PDF/workspace actors. Only copy the
/// mapping while locked; file I/O and SQLite transactions must run outside it.
enum MobileSyncLink {
    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var engine: MobileSyncEngine?
        var papers: [String:LibraryPaper] = [:]
        var reverse: [String:String] = [:]
        var excludedIDs = Set<String>()
    }
    private static let shared = State()
    static var engine: MobileSyncEngine? { shared.lock.withLock { shared.engine } }
    static var excludedIDs: Set<String> { shared.lock.withLock { shared.excludedIDs } }
    static var paperIDs: [String] { shared.lock.withLock { Array(shared.papers.keys) } }
    static func uid(_ id: String) -> String? {
        shared.lock.withLock { shared.papers[id].map { SyncID.paper($0.id) } }
    }
    static func paperID(_ uid: String) -> String? { shared.lock.withLock { shared.reverse[uid] } }
    static func title(_ id: String) -> String? { shared.lock.withLock { shared.papers[id]?.title } }
    static func markdown(_ id: String) -> URL? { shared.lock.withLock { shared.papers[id]?.latestMarkdown } }
    // Imports use local_<UUID>. The catalog may have already deduplicated a
    // colliding folder name, hiding the original isLocal flag.
    static func isImportID(_ id: String) -> Bool {
        id.hasPrefix("local_") && UUID(uuidString: String(id.dropFirst(6))) != nil
    }
    static func bind(_ engine: MobileSyncEngine?, papers: [LibraryPaper]) {
        // Never use a filename from a private import as a Paper Library ID.
        var catalog: [String:LibraryPaper] = [:], direct: [String:String] = [:]
        let local = Set(papers.filter { $0.isLocal || isImportID($0.id) }.map(\.id))
        for paper in papers where !paper.id.isEmpty && !local.contains(paper.id) {
            let uid = SyncID.paper(paper.id)
            catalog[paper.id] = paper
            direct[uid] = paper.id
        }
        shared.lock.withLock {
            shared.papers = catalog
            shared.reverse = direct
            shared.excludedIDs = local
            shared.engine = engine
        }
    }
    static func changed() {
        Task { @MainActor in MobileSyncController.shared.scheduleLocalWrite() }
    }
    static func failed(_ error: Error) {
        Task { @MainActor in MobileSyncController.shared.recordFailure(error) }
    }
}
