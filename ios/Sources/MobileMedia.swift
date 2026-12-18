import Foundation
import ReaderCore
import SwiftUI

extension Notification.Name {
    static let mobileSharedReadingReceived = Notification.Name("reader.sharedReadingReceived")
}

/// The shared directory is usable only during an active, verified ReaderSync session.
/// A second scoped grant keeps it alive for on-demand reads after the exchange finishes.
final class MobileMediaGrant: @unchecked Sendable {
    let folder: URL
    let engine: MobileSyncEngine
    let products: Bool
    let speech: Bool
    let media = ReaderSharedMedia()
    private let destination: String
    private let lock = NSLock()
    private var closed = false
    private var finished = Set<String>()
    private var sending = Set<String>()
    private var hits = 0

    private final class Channel: @unchecked Sendable {
        let lock = NSLock()
        var grant: MobileMediaGrant?
    }
    private static let channel = Channel()
    static var current: MobileMediaGrant? { channel.lock.withLock { channel.grant } }
    static func publish(_ grant: MobileMediaGrant?) {
        channel.lock.withLock {
            if let old = channel.grant, old !== grant { old.lock.withLock { old.closed = true } }
            channel.grant = grant
        }
    }
    init(folder: URL, engine: MobileSyncEngine, products: Bool, speech: Bool) throws {
        guard folder.startAccessingSecurityScopedResource() else { throw MobileSyncFolderError.unavailable }
        do {
            destination = try MobileSyncDisk().inspect(folder, device: engine.device)
            guard try engine.mediaDestination == destination else { throw MobileSyncFolderError.changed }
        }
        catch { folder.stopAccessingSecurityScopedResource(); throw error }
        self.folder = folder; self.engine = engine
        self.products = products; self.speech = speech
    }
    deinit { folder.stopAccessingSecurityScopedResource() }
    var active: Bool { lock.withLock { !closed } && MobileSyncLink.engine === engine }
    func verify() throws {
        guard active, try MobileSyncDisk().inspect(folder, device: engine.device, checkLogs: false) == destination, active else {
            throw MobileSyncFolderError.changed
        }
    }
    func restore(_ name: String) throws -> Data? {
        guard speech && active else { return nil }
        try verify()
        return try ReaderSharedMedia.audio(root: folder, name: name, local: nil)
    }
    func restored() { lock.withLock { hits += 1 } }
    var counts: (Int,Int) { lock.withLock { (finished.count, hits) } }
    func sent(_ key: String) -> Bool { lock.withLock { finished.contains(key) } }
    func push(_ key: String, _ name: String, _ file: URL) throws {
        guard speech && active, lock.withLock({ !finished.contains(key) && sending.insert(key).inserted }) else { return }
        defer { lock.withLock { _ = sending.remove(key) } }
        try verify()
        _ = try ReaderSharedMedia.audio(root: folder, name: name, local: file)
        lock.withLock { _ = finished.insert(key) }
    }

    func transfer(_ paper: PreparedPaper) throws -> ReaderSharedMedia.Exchange {
        guard products, !paper.paper.isLocal, MobileSyncLink.uid(paper.id) != nil, let pdf = paper.pdf,
              LibraryFiles.isInside(pdf, paper.directory), LibraryFiles.isInside(paper.directory, ReaderPaths.support.appendingPathComponent("Offline"))
        else { return .init() }
        try verify()
        let originals = Set(paper.paper.markdowns.map(\.lastPathComponent))
        let local = paper.markdowns.filter { !originals.contains($0.lastPathComponent) && LibraryFiles.isInside($0, paper.directory) }
            .max { $0.lastPathComponent < $1.lastPathComponent }
        let summaries = ReaderPaths.support.appendingPathComponent("Digests")
        let digest = summaries.appendingPathComponent(ReaderDigest.sha256(paper.id), isDirectory: true)
        let summary = digest.appendingPathComponent("summary.json")
        guard LibraryFiles.isInside(digest, ReaderPaths.support) else { throw ReaderSharedMedia.Failure.unsafe }
        try FileManager.default.createDirectory(at: summaries, withIntermediateDirectories: true)
        return try media.exchange(root: folder, paper: paper.id, pdf: pdf,
            draft: local, digest: FileManager.default.fileExists(atPath: summary.path)
                && ReaderSharedMedia.canDisplay(summary, paper: paper.id, pdf: pdf) ? summary : nil,
            draftFolder: paper.directory, digestFolder: digest, multiplePDFs: LibraryFiles.cachedMultipleSources(paper))
    }
}

@MainActor final class MobileMedia: ObservableObject {
    static let shared = MobileMedia()
    @Published private(set) var products = false
    @Published private(set) var speech = false
    @Published private(set) var busy = false
    @Published private(set) var message: String?
    @Published private(set) var stats = ReaderSharedMedia.Exchange()
    @Published private(set) var ready = 0
    @Published private(set) var hits = 0
    private var task: Task<Void,Never>?
    private var scope: String?
    private var attempt = UUID()
    private let defaults = UserDefaults.standard
    private let prefix = "reader.media.v1."
    func suspend() {
        attempt = UUID()
        task?.cancel(); task = nil
        busy = false
        MobileMediaGrant.publish(nil)
    }
    func set(products: Bool? = nil, speech: Bool? = nil) {
        guard let scope else { return }
        suspend()
        if let products { self.products = products; defaults.set(products, forKey: scope + ".products") }
        if let speech { self.speech = speech; defaults.set(speech, forKey: scope + ".speech") }
        message = nil
        MobileSyncController.shared.requestRefresh(manual: true)
    }
    func exchange(folder: URL, library: LibraryStore, engine: MobileSyncEngine) async {
        guard MobileSyncLink.engine === engine, !MobileSyncController.shared.paused else { suspend(); return }
        guard let identity = try? engine.mediaDestination else { suspend(); return }
        let id = prefix + engine.device + "." + ReaderDigest.sha256(identity)
        if scope != id {
            suspend()
            scope = id
            stats = .init()
            ready = 0; hits = 0; message = nil
            // This launch flag is supplied only for an explicitly approved personal installation.
            if identity.hasPrefix("icloud/"), ProcessInfo.processInfo.arguments.contains("--share-reader-media-v1"),
               !defaults.bool(forKey: prefix + "setup") {
                defaults.set(true, forKey: id + ".products")
                defaults.set(true, forKey: id + ".speech")
                defaults.set(true, forKey: prefix + "setup")
            }
            products = defaults.bool(forKey: id + ".products")
            speech = defaults.bool(forKey: id + ".speech")
        }
        guard products || speech else { return }
        let grant: MobileMediaGrant
        if let existing = MobileMediaGrant.current, existing.engine === engine && existing.folder == folder && existing.active {
            grant = existing
        } else {
            suspend()
            do {
                let checking = attempt, products = self.products, speech = self.speech
                grant = try await Task.detached(priority: .utility) {
                    try MobileMediaGrant(folder: folder, engine: engine, products: products, speech: speech)
                }.value
                guard checking == attempt, grant.active, !MobileSyncController.shared.paused else { return }
                MobileMediaGrant.publish(grant)
            } catch { message = error.localizedDescription; return }
        }
        guard !busy else { return }
        busy = true
        let token = UUID()
        attempt = token
        task = Task { [weak self] in
            var report = ReaderSharedMedia.Exchange(), errors = 0
            if grant.products {
                // Only already cached documents. New downloads follow the same path when opened.
                let ids = await library.mediaCachedIDs()
                for id in ids {
                    guard !Task.isCancelled, grant.active, self?.attempt == token else { return }
                    do { report.add(try await library.mediaExchange(id, using: grant)) }
                    catch ReaderSharedMedia.Failure.incomplete { report.pending += 1 }
                    catch { errors += 1 }
                }
            }
            if grant.speech {
                errors += await Task.detached(priority: .utility) { SpeechAudioStore.mediaBackfill(grant) }.value
            }
            guard let self, self.attempt == token else { return }
            busy = false
            stats.sent += report.sent; stats.received += report.received
            stats.pending = report.pending; stats.conflicts = report.conflicts
            (ready, hits) = grant.counts
            message = errors > 0 ? "有 \(errors) 项暂时无法共享，原件已保留，下次同步时重试。" : nil
        }
    }
}

struct MobileMediaSettings: View {
    @ObservedObject private var media = MobileMedia.shared
    @ObservedObject private var sync = MobileSyncController.shared
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var ask: Kind?
    private enum Kind: String, Identifiable {
        case products = "阅读稿与速读稿", speech = "朗读语音"
        var id: String { rawValue }
    }
    var body: some View {
        if sync.connected {
            Section {
                Toggle("共享阅读稿与速读稿", isOn: Binding(get: { media.products }, set: { value in
                    if value { ask = .products } else { media.set(products: false) }
                }))
                Toggle("共享朗读语音", isOn: Binding(get: { media.speech }, set: { value in
                    if value { ask = .speech } else { media.set(speech: false) }
                }))
                if media.products || media.speech {
                    if media.busy { ProgressView("正在核对已下载的内容") }
                    if media.products {
                        transferRow("稿件", icon: "doc.text", first: "共享", value: media.stats.sent,
                                    second: "接收", other: media.stats.received, unit: "份")
                        if media.stats.pending > 0 {
                            Text("\(media.stats.pending) 份稿件等待下载").font(.subheadline).foregroundStyle(.secondary)
                        }
                        if media.stats.conflicts > 0 {
                            Text("\(media.stats.conflicts) 份稿件版本不同，已保留本机版本。")
                                .font(.subheadline).foregroundStyle(ReaderPalette.ochre)
                        }
                    }
                    if media.speech {
                        transferRow("语音", icon: "waveform", first: "核对", value: media.ready,
                                    second: "复用", other: media.hits, unit: "段")
                    }
                    if let message = media.message { Text(message).foregroundStyle(ReaderPalette.ochre) }
                }
            } header: {
                Text("跨设备复用")
            } footer: {
                Text("请在两端开启共享。稿件按原文 PDF 匹配，语音按文本、模型和音色匹配。")
            }
            .disabled(sync.paused || sync.merging)
            .confirmationDialog("开启共享？", isPresented: Binding(get: { ask != nil }, set: { if !$0 { ask = nil } }),
                                titleVisibility: .visible, presenting: ask) { kind in
                Button("共享" + kind.rawValue) {
                    if kind == .speech { media.set(speech: true) } else { media.set(products: true) }
                }
            } message: { kind in
                Text("已有和今后生成的\(kind == .products ? "稿件和配图" : "朗读语音")将写入个人同步目录，有权访问该目录的人也能读取。关闭共享会保留已写入的内容。")
            }
        }
    }

    private func transferRow(_ title: String, icon: String, first: String, value: Int,
                             second: String, other: Int, unit: String) -> some View {
        let left = "\(first) \(value.formatted()) \(unit)"
        let right = "\(second) \(other.formatted()) \(unit)"
        let layout = textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 5))
            : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            HStack(spacing: 6) {
                Image(systemName: icon).foregroundStyle(ReaderPalette.ink)
                Text("本次\(title)")
            }.frame(maxWidth: .infinity, alignment: .leading)
            Text(left).foregroundStyle(ReaderPalette.secondary)
            Text(right).fontWeight(.medium).foregroundStyle(ReaderPalette.ink)
        }
        .fixedSize(horizontal: false, vertical: true)
        .font(.subheadline).monospacedDigit()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("本次\(title)，\(left)，\(right)")
    }

}
