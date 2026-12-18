import Foundation

/// Media uses independent consent. Large PDFs are never copied to the sync folder
/// and their fingerprints are calculated outside SQLite transactions.
final class SharedMediaJobs: @unchecked Sendable {
    private let queue = DispatchQueue(label: "reader.media.shared", qos: .utility)
    private let lock = NSLock()
    private let media = ReaderSharedMedia()
    private var running = false
    private var generation = 0
    private var report: [String:Int] = [:]
    func stats() -> [String:Int] { lock.withLock { report.merging(["running": running ? 1 : 0]) { _, v in v } } }
    func cancel() {
        lock.withLock { generation += 1; running = false; report.removeAll() }
    }
    private func root(_ app: CoreApp) -> URL? {
        guard PreviewServices.nextBundle, let s = app.sync, (try? s.state()) == .on,
              (try? SyncTables.ctl(s.db, "products_enabled")) == "1",
              (try? SyncTables.ctl(s.db, "recheck")) != "ask",
              let path = try? SyncTables.ctl(s.db, "folder"), path.hasPrefix("/") else { return nil }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        guard (try? NextSyncDestination.verify(folder, db: s.db, checkLogs: false)) != nil else { return nil }
        return folder
    }
    /// A one-time option for an explicitly approved personal installation only.
    /// It cannot connect a directory, resume paused sync, grant paid API access,
    /// override a rejected destination or re-enable a later manual opt-out.
    func enableOnAuthorizedLaunch(_ sync: CoreSync) throws {
        guard PreviewServices.runningNext,
              ProcessInfo.processInfo.arguments.contains("--share-reader-media-v1"),
              sync.files.lib.products != nil,
              try sync.state() == .on, try SyncTables.ctl(sync.db, "recheck") != "ask",
              let token = try SyncTables.ctl(sync.db, NextSyncDestination.consentKey), token.hasPrefix("icloud/"),
              try SyncTables.ctl(sync.db, "media_setup_v1") == nil,
              let path = try SyncTables.ctl(sync.db, "folder"), path.hasPrefix("/") else { return }
        try NextSyncDestination.verify(URL(fileURLWithPath: path, isDirectory: true), db: sync.db)
        let activated: Bool = try sync.db.tx {
            guard try sync.state() == .on, try SyncTables.ctl(sync.db, "recheck") != "ask",
                  try SyncTables.ctl(sync.db, "folder") == path,
                  try SyncTables.ctl(sync.db, NextSyncDestination.consentKey) == token,
                  try SyncTables.ctl(sync.db, "media_setup_v1") == nil else { return false }
            try SyncTables.setCtl(sync.db, "products_enabled", "1")
            try SyncTables.setCtl(sync.db, "audio_enabled", "1")
            try SyncTables.setCtl(sync.db, "media_setup_v1", "1")
            return true
        }
        if activated {
            sync.app.sharedAudio.backfill(sync.app)
            schedule(sync.app)
        }
    }
    func schedule(_ app: CoreApp) {
        guard PreviewServices.nextBundle, (try? SyncTables.ctl(app.db, "products_enabled")) == "1" else { return }
        let ticket: Int? = lock.withLock {
            guard !running else { return nil }
            running = true
            return generation
        }
        guard let ticket else { return }
        queue.async { [weak self, weak app] in
            guard let self, let app else { return }
            var stats = ReaderSharedMedia.Exchange(), failed = 0
            defer {
                self.lock.withLock {
                    guard ticket == self.generation else { return }
                    self.running = false
                    self.report["sent", default: 0] += stats.sent
                    self.report["received", default: 0] += stats.received
                    self.report["pending"] = stats.pending
                    self.report["conflicts"] = stats.conflicts
                    self.report["failed"] = failed
                }
            }
            guard let folder = self.root(app) else { return }
            let lib = CoreFiles.shared(app).lib
            guard let products = lib.products, lib.available() else { return }
            do {
                let localIDs = PLFile.names(products.root.path) ?? []
                let ids = localIDs.union(try ReaderSharedMedia.paperIDs(in: folder))
                for id in ids.sorted() {
                    guard self.lock.withLock({ self.generation == ticket }), self.root(app) == folder else { return }
                    guard PaperLib.idOK(id), !id.hasPrefix("local_"), !id.contains(".."),
                          let source = try? lib.paperDir(id),
                          let pdf = try? lib.pdfPath(id) else { continue }
                    let url = URL(fileURLWithPath: pdf).resolvingSymlinksInPath()
                    let dir = URL(fileURLWithPath: source).resolvingSymlinksInPath()
                    guard dir.path.hasPrefix(URL(fileURLWithPath: lib.papersDir).resolvingSymlinksInPath().path + "/"),
                          url.path.hasPrefix(dir.path + "/") else { continue }
                    do {
                        let local = URL(fileURLWithPath: try products.prepare(id), isDirectory: true)
                        let names = lib.localNames(id)
                        let draft = names.filter { $0.hasPrefix("bilingual") && $0.hasSuffix(".md") }.sorted().last
                        let pdfs = (PLFile.scan(source + "/pdfs") ?? []).filter {
                            $0.isFile && !$0.name.hasPrefix(".") && $0.name.lowercased().hasSuffix(".pdf")
                        }
                        let result = try self.media.exchange(root: folder, paper: id, pdf: url,
                            draft: draft.map { local.appendingPathComponent($0) },
                            digest: names.contains("summary.json") ? local.appendingPathComponent("summary.json") : nil,
                            draftFolder: local, digestFolder: local, multiplePDFs: pdfs.count > 1)
                        stats.add(result)
                    } catch ReaderSharedMedia.Failure.incomplete { stats.pending += 1 }
                    catch { failed += 1 }
                }
                if stats.received > 0 { _ = lib.index(force: true) }
            } catch { failed += 1 }
        }
    }
}
