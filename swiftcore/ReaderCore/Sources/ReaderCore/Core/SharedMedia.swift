import Foundation
import CryptoKit
import Darwin
import ImageIO
import UniformTypeIdentifiers

/// Only derived material for an identical library document and an identical PDF.
/// No PDF bytes, source paths, access tokens or service configuration in the wire format.
public final class ReaderSharedMedia: @unchecked Sendable {
    public struct Exchange: Sendable {
        public var sent = 0, received = 0, pending = 0, conflicts = 0
        public init() {}
        public mutating func add(_ other: Exchange) {
            sent += other.sent; received += other.received; pending += other.pending; conflicts += other.conflicts
        }
    }
    public enum Failure: LocalizedError {
        case unsafe, invalid, incomplete, waiting
        public var errorDescription: String? {
            switch self {
            case .unsafe: return "共享文件路径不安全，已保留本机资料。"
            case .invalid: return "共享文件内容或版本不符，已保留本机资料。"
            case .incomplete: return "共享文件还没有准备好，稍后自动重试。"
            case .waiting: return "已有共享语音，等待 iCloud 下载后重试。"
            }
        }
    }
    private struct Product: Codable {
        let version: Int
        let paper, pdf, kind, file: String
        let body: Data
        let images: [String: Data]
    }
    private static let fm = FileManager.default
    private static let bodyLimit = 16_000_000, packetLimit = 80_000_000
    private let lock = NSLock()
    private static let fingerprintLock = NSLock()
    private static var checked: [String:String] = [:]
    private var exports: [String:String] = [:]
    public init() {}
    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    private static func valid(_ id: String) -> Bool {
        PaperLib.idOK(id) && !id.contains("..") && !id.contains("\n")
    }
    private static func attrs(_ file: URL) throws -> stat? {
        var st = stat()
        if lstat(file.path, &st) == 0 {
            let kind = st.st_mode & S_IFMT
            guard kind == S_IFDIR || (kind == S_IFREG && st.st_nlink == 1) else { throw Failure.unsafe }
            return st
        }
        guard errno == ENOENT else { throw Failure.incomplete }
        return nil
    }
    private static func regular(_ file: URL, limit: Int) throws -> stat {
        guard let st = try attrs(file), st.st_mode & S_IFMT == S_IFREG,
              st.st_size > 0 && st.st_size <= limit else { throw Failure.invalid }
        return st
    }
    private static func stamp(_ st: stat) -> String {
        "\(st.st_dev):\(st.st_ino):\(st.st_size):\(st.st_mtimespec.tv_sec):\(st.st_mtimespec.tv_nsec):\(st.st_ctimespec.tv_sec):\(st.st_ctimespec.tv_nsec)"
    }
    private static func folder(_ path: URL, create: Bool) throws -> Bool {
        if try attrs(path) == nil {
            guard create else { return false }
            do { try fm.createDirectory(at: path, withIntermediateDirectories: false) }
            catch { if !fm.fileExists(atPath: path.path) { throw error } }
        }
        guard let st = try attrs(path), st.st_mode & S_IFMT == S_IFDIR else { throw Failure.unsafe }
        let meta = try path.resourceValues(forKeys: [.ubiquitousItemIsSharedKey])
        guard meta.ubiquitousItemIsShared != true else { throw Failure.unsafe }
        return true
    }
    private static func pending(_ file: URL, download: Bool) -> Bool {
        let placeholder = file.deletingLastPathComponent().appendingPathComponent(".\(file.lastPathComponent).icloud")
        let status = try? file.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus
        if fm.fileExists(atPath: placeholder.path) || status == .notDownloaded || status == .downloaded {
            if download { try? fm.startDownloadingUbiquitousItem(at: file) }
            return true
        }
        return false
    }
    private static func read(_ file: URL, max: Int) throws -> Data {
        let st = try regular(file, limit: max)
        guard !pending(file, download: false) else { throw Failure.incomplete }
        let content = try Data(contentsOf: file)
        guard content.count == st.st_size && content.count <= max else { throw Failure.incomplete }
        return content
    }
    private static func pdfKey(_ pdf: URL, display: Bool = false) throws -> String {
        guard pdf.pathExtension.lowercased() == "pdf", !Self.pending(pdf, download: false) else { throw Failure.incomplete }
        let before = try Self.regular(pdf, limit: 2_000_000_000)
        let sig = Self.stamp(before)
        if let digest = fingerprintLock.withLock({ checked[sig] }) { return digest }
        if display && Thread.isMainThread { throw Failure.incomplete }
        let h = try FileHandle(forReadingFrom: pdf)
        defer { try? h.close() }
        var hash = SHA256(), n = 0
        while let data = try h.read(upToCount: 1_048_576), !data.isEmpty {
            n += data.count
            guard n <= before.st_size else { throw Failure.incomplete }
            hash.update(data: data)
        }
        guard n == before.st_size, try Self.stamp(Self.regular(pdf, limit: 2_000_000_000)) == sig else { throw Failure.incomplete }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        fingerprintLock.withLock { checked[sig] = digest }
        return digest
    }

    // Only images explicitly referenced in the draft can leave the local product directory.
    private static func imageNames(_ md: Data) throws -> Set<String> {
        guard let s = String(data: md, encoding: .utf8), !s.isEmpty else { throw Failure.invalid }
        let regex = try NSRegularExpression(pattern: #"!\[[^\]]*\]\(\s*<?([^\s)>]+)|(?i:<img\b[^>]*?\bsrc\s*=\s*["']([^"']+))"#)
        var result = Set<String>()
        for m in regex.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
            guard let r = Range(m.range(at: m.range(at: 1).location != NSNotFound ? 1 : 2), in: s) else { throw Failure.invalid }
            let ref = String(s[r])
            if ref.hasPrefix("https://") || ref.hasPrefix("http://") { continue }
            guard let name = ref.removingPercentEncoding, safeImage(name) else { throw Failure.unsafe }
            result.insert(name)
        }
        guard result.count <= 512 else { throw Failure.invalid }
        return result
    }
    private static func safeImage(_ name: String) -> Bool {
        let parts = name.components(separatedBy: "/")
        guard parts.count <= 3, let last = parts.last, name.utf8.count < 460,
              ["png","jpg","jpeg","gif","webp","heic"].contains((last as NSString).pathExtension.lowercased()) else { return false }
        return parts.allSatisfy {
            !$0.isEmpty && !$0.hasPrefix(".") && !$0.contains("..") && !$0.contains("\\") && !$0.contains(":")
                && !$0.contains("%") && $0.rangeOfCharacter(from: .controlCharacters) == nil
        }
    }
    private static func imageURL(_ name: String, under dir: URL, create: Bool) throws -> URL {
        guard safeImage(name) else { throw Failure.unsafe }
        let parts = name.components(separatedBy: "/")
        var folder = dir
        for part in parts.dropLast() {
            folder.appendPathComponent(part)
            guard try Self.folder(folder, create: create) else { throw Failure.incomplete }
        }
        return folder.appendingPathComponent(parts.last!)
    }
    private static func validDraft(_ name: String) -> Bool {
        name.utf8.count < 250 && name.hasPrefix("bilingual") && !name.contains("..") &&
        name.range(of: #"^bilingual[A-Za-z0-9._-]*\.md\z"#, options: .regularExpression) != nil
    }
    private static func image(_ data: Data) -> Bool {
        guard !data.isEmpty && data.count <= bodyLimit,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source),
              UTType(type as String)?.conforms(to: .image) == true,
              CGImageSourceGetCount(source) > 0 else { return false }
        return true
    }
    private static func validate(_ p: Product) throws {
        guard p.version == 1, !p.body.isEmpty, p.body.count <= bodyLimit,
              let text = String(data: p.body, encoding: .utf8), !text.hasPrefix("%PDF-") else { throw Failure.invalid }
        // Do not pass through request headers or a provider secret embedded in a
        // service error, even if it was persisted in a digest's provenance.
        let sensitive = #"(?i)\b(?:api[-_ ]?key|access[_-]?token|authorization|secret[_-]?key)["']?\s*[:=]\s*["']?(?:bearer\s+)?[A-Za-z0-9._/+=-]{8,}|\bsk-[A-Za-z0-9_-]{20,}"#
        guard text.range(of: sensitive, options: .regularExpression) == nil else { throw Failure.unsafe }
        if p.kind == "reading" {
            guard validDraft(p.file), try Set(p.images.keys) == imageNames(p.body),
                  p.images.values.allSatisfy(image) else { throw Failure.invalid }
        } else {
            guard p.kind == "digest", p.file == "summary.json", p.images.isEmpty,
                  let obj = try JSONSerialization.jsonObject(with: p.body) as? [String:Any],
                  obj["chapters"] is [[String:Any]] || obj["summary"] is [String:Any] || obj["overview"] is [String:Any]
            else { throw Failure.invalid }
        }
    }
    // Identical policy for Mac and phone. Don't infer a version from a library ID.
    public static func preferredPDF(_ files: [URL], source: String, versions: [(label:String, file:String)]) -> URL? {
        if files.count <= 1 { return files.first }
        let byName = Dictionary(files.map { ($0.lastPathComponent, $0) }, uniquingKeysWith: { a, _ in a })
        if let chosen = byName[(source as NSString).lastPathComponent] { return chosen }
        for v in versions.reversed() {
            if let chosen = byName[v.label + ".pdf"] ?? byName[(v.file as NSString).lastPathComponent] { return chosen }
        }
        let dated = files.map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
        return dated.max { a, b in a.1 == b.1 ? a.0.lastPathComponent < b.0.lastPathComponent : a.1 < b.1 }?.0
    }

    // A binding is for the exact product bytes. An edited draft has its own
    // identity and remains readable even if an older audit report is stale.
    private static func proof(_ file: URL, hash: String, kind: String) -> URL {
        file.deletingLastPathComponent().appendingPathComponent(".reader-\(kind)-\(hash).source")
    }
    private static func origin(_ file: URL, hash: String, kind: String, display: Bool) throws -> Data? {
        let path = proof(file, hash: hash, kind: kind)
        if try attrs(path) != nil { return try read(path, max: 512) }
        guard kind == "reading" else { return nil }
        let review = file.appendingPathExtension("review.json")
        guard try attrs(review) != nil else { return nil }
        struct Review: Decodable { let markdownDigest: String, sourceHash: String, paperID: String }
        guard let report = try? JSONDecoder().decode(Review.self, from: read(review, max: packetLimit)),
              report.markdownDigest == hash, report.sourceHash.count == 64, report.sourceHash.allSatisfy(\.isHexDigit) else {
            if display { return nil }
            throw Failure.invalid
        }
        return Data("\(report.paperID):\(report.sourceHash)".utf8)
    }
    public static func canDisplay(_ file: URL, paper: String, pdf: URL?) -> Bool {
        let kind = file.lastPathComponent == "summary.json" ? "digest" : "reading"
        let names = (try? fm.contentsOfDirectory(atPath: file.deletingLastPathComponent().path)) ?? []
        guard names.contains(where: { $0.hasPrefix(".reader-" + kind + "-") && $0.hasSuffix(".source") })
                || names.contains(file.lastPathComponent + ".review.json") else { return true }
        do {
            let digest = hash(try read(file, max: bodyLimit))
            guard let saved = try origin(file, hash: digest, kind: kind, display: true) else { return true }
            guard let pdf else { return true } // standalone reading without a PDF is still allowed
            return try saved == Data("\(paper):\(pdfKey(pdf, display: true))".utf8)
        } catch { return false }
    }
    // Only our local product folders receive sidecars, never the external book library.
    private static func bind(_ p: Product, in directory: URL, requireProof: Bool = false) throws -> Bool {
        let hash = Self.hash(p.body), file = directory.appendingPathComponent(p.file)
        let path = proof(file, hash: hash, kind: p.kind)
        let identity = Data("\(p.paper):\(p.pdf)".utf8)
        if let saved = try origin(file, hash: hash, kind: p.kind, display: false) {
            guard saved == identity else { throw Failure.invalid }
        } else if requireProof { return false }
        if try attrs(path) == nil { try install(identity, to: path) }
        return true
    }
    public static func bindGeneratedDigest(_ bytes: Data, at file: URL, paper: String, pdfHash: String) throws {
        guard file.lastPathComponent == "summary.json", pdfHash.count == 64 else { throw Failure.invalid }
        let packet = Product(version: 1, paper: paper, pdf: pdfHash, kind: "digest", file: "summary.json", body: bytes, images: [:])
        _ = try bind(packet, in: file.deletingLastPathComponent())
    }
    private func publish(paper: String, pdf: String, kind: String, source: URL, folder: URL, requireProof: Bool) throws -> Bool? {
        let sourceStamp = try Self.stamp(Self.regular(source, limit: Self.bodyLimit))
        let key = "\(folder.path):\(pdf):\(kind):\(sourceStamp)"
        if let known = lock.withLock({ exports[key] }), Self.fm.fileExists(atPath: known) { return false }
        let bytes = try Self.read(source, max: Self.bodyLimit)
        var images: [String:Data] = [:], total = bytes.count
        if kind == "reading" {
            for name in try Self.imageNames(bytes) {
                let path = try Self.imageURL(name, under: source.deletingLastPathComponent(), create: false)
                let data = try Self.read(path, max: Self.bodyLimit)
                total += data.count
                guard total <= 58_000_000 else { throw Failure.invalid }
                images[name] = data
            }
        }
        let p = Product(version: 1, paper: paper, pdf: pdf, kind: kind, file: source.lastPathComponent, body: bytes, images: images)
        try Self.validate(p)
        guard try Self.bind(p, in: source.deletingLastPathComponent(), requireProof: requireProof) else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let payload = try encoder.encode(p)
        guard payload.count <= Self.packetLimit else { throw Failure.invalid }
        let target = folder.appendingPathComponent("\(pdf)-\(kind)-\(Self.hash(payload)).json")
        if Self.pending(target, download: false) { return false }
        let exists = try Self.attrs(target) != nil
        if !exists { try Self.install(payload, to: target) }
        lock.withLock { exports[key] = target.path }
        return !exists
    }
    // Rename within one directory, refusing to clobber concurrent writers or local revisions.
    private static func install(_ bytes: Data, to url: URL) throws {
        let scratch = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).partial")
        try bytes.write(to: scratch, options: .withoutOverwriting)
        defer { try? fm.removeItem(at: scratch) }
        try fm.moveItem(at: scratch, to: url)
    }
    private func collect(paper: String, pdf: String, kind: String, folder: URL, names: [String],
                         local: URL?, destination: URL, stats: inout Exchange) throws {
        let prefix = "\(pdf)-\(kind)-"
        var packets: [URL] = []
        for entry in names {
            let mark = entry.hasPrefix(".") && entry.hasSuffix(".icloud")
            let name = mark ? String(entry.dropFirst().dropLast(7)) : entry
            guard name.hasPrefix(prefix), name.hasSuffix(".json"), name.utf8.count == prefix.utf8.count + 69,
                  name.dropFirst(prefix.count).dropLast(5).allSatisfy({ "0123456789abcdef".contains($0) }) else { continue }
            packets.append(folder.appendingPathComponent(name))
        }
        guard !packets.isEmpty else { return }
        let matched = lock.withLock { exports["\(folder.path):\(pdf):\(kind):\(local.flatMap { try? Self.stamp(Self.regular($0, limit: Self.bodyLimit)) } ?? "")"] }
        if let matched {
            packets.removeAll { $0.path == matched }
            if packets.isEmpty { return }
        }
        // Keep a local version if it differs. Sibling versions remain in the immutable cloud archive.
        if local != nil { stats.conflicts += 1; return }
        let latest = packets.max { a, b in
            let x = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let y = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return x != y ? x < y : a.lastPathComponent < b.lastPathComponent
        }!
        if Self.pending(latest, download: true) { stats.pending += 1; return }
        let bytes = try Self.read(latest, max: Self.packetLimit)
        guard latest.lastPathComponent == prefix + Self.hash(bytes) + ".json" else { throw Failure.invalid }
        let p = try JSONDecoder().decode(Product.self, from: bytes)
        guard p.pdf == pdf && p.paper == paper && p.kind == kind else { throw Failure.invalid }
        try Self.validate(p)
        guard try Self.folder(destination, create: true) else { throw Failure.unsafe }
        let target = destination.appendingPathComponent(p.file)
        guard try Self.attrs(target) == nil else { stats.conflicts += 1; return }
        _ = try Self.bind(p, in: destination)
        for (name, contents) in p.images {
            let file = try Self.imageURL(name, under: destination, create: true)
            if try Self.attrs(file) != nil {
                guard try Self.read(file, max: Self.bodyLimit) == contents else { throw Failure.invalid }
            } else { try Self.install(contents, to: file) }
        }
        try Self.install(p.body, to: target)
        let sig = try Self.stamp(Self.regular(target, limit: Self.bodyLimit))
        lock.withLock { exports["\(folder.path):\(pdf):\(kind):\(sig)"] = latest.path }
        stats.received += 1
    }
    public func exchange(root: URL, paper: String, pdf: URL, draft: URL?, digest: URL?,
                         draftFolder: URL, digestFolder: URL, multiplePDFs: Bool = false) throws -> Exchange {
        var stats = Exchange()
        guard Self.valid(paper), try Self.folder(root, create: false) else { throw Failure.unsafe }
        let send = draft != nil || digest != nil
        let base = root.appendingPathComponent("products-v1")
        let directory = base.appendingPathComponent(paper)
        guard try Self.folder(base, create: send), try Self.folder(directory, create: send) else { return stats }
        let source = try Self.pdfKey(pdf)
        for (kind, file) in [("reading",draft), ("digest",digest)] {
            if let file {
                let dir = kind == "reading" ? draftFolder : digestFolder
                guard try Self.folder(dir, create: false),
                      file.deletingLastPathComponent().standardizedFileURL.path == dir.standardizedFileURL.path,
                      kind == "reading" ? Self.validDraft(file.lastPathComponent) : file.lastPathComponent == "summary.json"
                else { throw Failure.unsafe }
                if let wrote = try publish(paper: paper, pdf: source, kind: kind, source: file, folder: directory, requireProof: multiplePDFs) {
                    if wrote { stats.sent += 1 }
                } else { stats.conflicts += 1 }
            }
        }
        let names = try Self.fm.contentsOfDirectory(atPath: directory.path)
        try collect(paper: paper, pdf: source, kind: "reading", folder: directory, names: names, local: draft, destination: draftFolder, stats: &stats)
        try collect(paper: paper, pdf: source, kind: "digest", folder: directory, names: names, local: digest, destination: digestFolder, stats: &stats)
        return stats
    }

    public static func paperIDs(in root: URL) throws -> Set<String> {
        let base = root.appendingPathComponent("products-v1")
        guard try folder(base, create: false) else { return [] }
        return Set(try fm.contentsOfDirectory(atPath: base.path).filter(valid))
    }

    /// Same wire key as the desktop speech engine, including provider/model, voice,
    /// language policy and postprocessing. An arbitrary iOS asset is never relabelled.
    public static func audioName(text: String, voice: String, model: String) -> String {
        let recipe = CoreSpeech.recipeIdOf("plus", voice, [
            ("model", .str(model)), ("instruction", CoreSpeech.defaultCfg["cloud_instruction"]!),
            ("lang_rule", .str(CoreSpeech.langRule)), ("post", .str("t2|N-20"))
        ])
        return CoreSpeech.fileName(recipe: recipe, text: text)
    }
    public static func audio(root: URL, name: String, local: URL?) throws -> Data? {
        guard try folder(root, create: false), let file = SharedAudio.target(root, name: name) else { throw Failure.unsafe }
        let directory = file.deletingLastPathComponent()
        guard try folder(directory.deletingLastPathComponent(), create: local != nil),
              try folder(directory, create: local != nil) else { return nil }
        if pending(file, download: local == nil) {
            if local == nil { throw Failure.waiting }
            return nil
        }
        if try attrs(file) != nil {
            guard local == nil else { return nil }
            return try read(file, max: 32_000_000)
        }
        guard let local else { return nil }
        try install(read(local, max: 32_000_000), to: file)
        return nil
    }
}
