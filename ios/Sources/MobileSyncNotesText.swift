import Foundation
import JavaScriptCore
import ReaderSync

/// Only keep body data for open readers. A seed reads local files one at a time
/// and never requests a download. Keep the same block numbers as reader-core.js.
enum MobileSyncText {
    struct Body: Sendable {
        let draft: String
        let blocks: [SyncAnchor.Block]

        init(_ markdown: String) throws {
            let context = try ReaderDigestSource.parser()
            let raw = try ReaderDigestSource.blocks(markdown, context: context).map {
                (kind: $0["kind"] as? String ?? "", text: $0["text"] as? String ?? "")
            }
            draft = SyncID.draft(raw)
            // Same pairing as Mac NotesRemap.partner and DocsChunks.anchor.
            let shown = try Self.visibleText(markdown, context: context, count: raw.count)
            let chinese = raw.map { b in
                let letters = b.text.unicodeScalars.filter { $0.properties.isAlphabetic }
                let han = letters.filter { (0x3400...0x9fff).contains($0.value) }.count
                return han > 0 && han * 5 >= letters.count
            }
            let markers = raw.map { ["**中文**", "中文", "**译文**"].contains(ReaderNoteRules.squeeze($0.text)) }
            var pairs: [Int: Int] = [:]
            for i in raw.indices where chinese[i] {
                for direction in [-1, 1] {
                    var j = i + direction
                    while raw.indices.contains(j), markers[j] { j += direction }
                    guard raw.indices.contains(j), !chinese[j],
                          shown[j].filter({ $0.isLetter || $0.isNumber }).count >= 12 else { continue }
                    pairs[i] = j
                    if pairs[j] == nil { pairs[j] = i }
                    break
                }
            }
            blocks = raw.indices.map { i in
                .init(raw[i].text, shown: shown[i] == raw[i].text ? nil : shown[i], pair: pairs[i])
            }
        }

        // WebKit measures selections in element.textContent. Markdown offsets
        // would drift after bold text, footnotes, links, and bilingual headings.
        // Use the renderer itself. The draft hash still uses the unmodified blocks.
        private static func visibleText(_ markdown: String, context: JSContext, count: Int) throws -> [String] {
            let render = context.evaluateScript(#"""
            (md, count) => {
              const p = createParser({R: normalizeRules({}), lang: 'all'});
              const out = new Array(count);
              const html = p.parseMD(md).html;
              const blocks = /<(p|h[1-6]|li|table|pre)\b[^>]* data-b="(\d+)"[^>]*>([\s\S]*?)<\/\1>/g;
              for (const m of html.matchAll(blocks)) {
                const i = +m[2];
                if (i < count && out[i] == null) {
                  out[i] = m[3].replace(/<[^>]+>/g,'').replace(/&gt;/g,'>').replace(/&lt;/g,'<').replace(/&amp;/g,'&');
                }
              }
              return Array.from(out, t => t ?? '');
            }
            """#)
            guard let text = render?.call(withArguments: [markdown, count])?.toArray() as? [String],
                  context.exception == nil, text.count == count else { throw ReaderError.message("阅读稿无法定位引文") }
            return text
        }

        func resolver(display: Bool = false) -> SyncAnchor {
            let source = display ? blocks.map { SyncAnchor.Block($0.shown ?? $0.text, pair: $0.pair) } : blocks
            return SyncAnchor(draft: draft, blocks: source) {
                $0.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? $0
            }
        }
    }

    private static let lock = NSLock()
    private static var recent: [(id: String, body: Body)] = []
    static func body(_ id: String) -> Body? {
        lock.lock(); defer { lock.unlock() }
        return recent.first { $0.id == id }?.body
    }
    static func blocks(_ id: String) -> [SyncAnchor.Block]? { body(id)?.blocks }
    static func draft(_ id: String) -> String? { body(id)?.draft }
    private static func set(_ id: String, _ body: Body?) {
        lock.lock(); defer { lock.unlock() }
        recent.removeAll { $0.id == id }
        if let body { recent.insert((id, body), at: 0) }
        if recent.count > 6 { recent.removeLast() }
    }
    static func local(_ id: String) async -> Body? {
        if let cached = body(id) { return cached }
        let root = ReaderPaths.support.appendingPathComponent("Offline", isDirectory: true)
        guard let url = LibraryFiles.cached(id, root: root)?.latestMarkdown ?? MobileSyncLink.markdown(id),
              LibraryFiles.readableLocalFile(url) else { return nil }
        return try? await Body(ReaderMarkdownSource.load(url))
    }
    static func register(_ id: String, markdown: URL?) async {
        set(id, nil)
        guard let engine = MobileSyncLink.engine, let uid = MobileSyncLink.uid(id), let markdown else { return }
        do {
            let parsed = try await Body(ReaderMarkdownSource.load(markdown))
            try Task.checkCancellation()
            guard engine === MobileSyncLink.engine else { return }
            set(id, parsed)
            // An earlier import may have arrived before the draft was downloaded.
            try await ReaderWorkspaceStore.shared.project(id, uid: uid, engine: engine, body: parsed)
            try await ReaderWorkspace.shared.refreshSynced(id)
        } catch is CancellationError { }
        catch { MobileSyncLink.failed(error) }
    }

    static func encode(_ anchor: ReaderAnchor?, body: Body?) -> SyncJSON? {
        guard let a = anchor, a.block >= 0, !a.quote.isEmpty else { return nil }
        let block = body.flatMap { $0.blocks.indices.contains(a.block) ? $0.blocks[a.block] : nil }
        var value: SyncObject = ["b": .int(Int64(a.block)), "q": .str(a.quote),
                                 "t": .str(SyncAnchor.head(block?.text ?? a.quote)), "draft": .str(body?.draft ?? "")]
        if let section = a.section { value["h"] = .str(section) }
        if let start = a.start, let end = a.end, start >= 0, end > start {
            value["s"] = .int(Int64(start)); value["e"] = .int(Int64(end))
        }
        return .obj(value)
    }

    static func decode(_ piece: SyncPiece, body: Body?, resolver: SyncAnchor?) -> ReaderAnchor? {
        let source = piece.c == "ask" ? piece.made?.val["q"]?.object : piece.made?.val
        guard let anchor = source?["anchor"]?.object, let quote = anchor["q"]?.string else { return nil }
        let section = anchor["h"]?.string ?? source?["sec"]?.string
        guard let body, let hit = resolver?.place(piece), let start = hit.s, let end = hit.e else {
            return ReaderAnchor(block: -1, quote: quote, section: section, validationError: "暂未匹配当前阅读稿")
        }
        // SyncAnchor compares folded text. Drawing must use the local raw UTF-16
        // range, including local whitespace and the local script of Chinese text.
        let block = body.blocks[hit.b]
        let paragraph = (block.shown ?? block.text) as NSString
        guard start >= 0, end > start, end <= paragraph.length else {
            return ReaderAnchor(block: -1, quote: quote, section: section, validationError: "暂未匹配当前阅读稿")
        }
        let local = paragraph.substring(with: NSRange(location: start, length: end - start))
        return ReaderAnchor(block: hit.b, quote: local, section: section, start: start, end: end, captureValidated: true)
    }
}
