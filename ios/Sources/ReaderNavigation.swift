import Foundation
import PDFKit
#if os(iOS)
import UIKit
#else
import AppKit
#endif
import CryptoKit

enum ReaderPDFProgress {
    /// Desktop reports the one-based current PDF page over the page count.
    static func fraction(page: Int, total: Int) -> Double? {
        guard total > 0 else { return nil }
        return Double(min(total, max(1, page + 1))) / Double(total)
    }
}

enum ReaderManuscriptSelection {
    /// Paused narration retains its old script; an idle panel or natural end does not.
    static func shouldDefer(panelVisible: Bool, hasStarted: Bool, hasFinished: Bool) -> Bool {
        panelVisible && hasStarted && !hasFinished
    }
    /// Completed job records can outlive a newer manuscript arriving from desktop.
    /// Only an existing, demonstrably newer output may replace the prepared draft.
    static func isNewer(_ candidate: URL, than current: URL?) -> Bool {
        guard let candidateDate = try? candidate.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return false }
        guard let current else { return true }
        guard candidate != current else { return false }
        guard let currentDate = try? current.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return !FileManager.default.fileExists(atPath: current.path) }
        return candidateDate > currentDate || (candidateDate == currentDate && candidate.lastPathComponent > current.lastPathComponent)
    }
    static func openingURL(prepared: PreparedPaper, activePaperID: String, activeURL: URL?) -> URL? {
        if prepared.id == activePaperID, let activeURL, prepared.markdowns.contains(activeURL) { return activeURL }
        return prepared.latestMarkdown
    }
}

enum PositionStore {
    static func key(_ id: String) -> String { "position." + SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined() }
    // No pixel offset is transferable between a Mac PDF viewport and an iPhone.
    static let pageOnlyOffset = -Double.greatestFiniteMagnitude
    static func stored(_ id: String) -> ReaderPosition? {
        guard let data = UserDefaults.standard.data(forKey: key(id)) else { return nil }
        return try? JSONDecoder().decode(ReaderPosition.self, from: data)
    }
    static func load(_ id: String) -> ReaderPosition { stored(id) ?? ReaderPosition() }
    static func save(_ id: String, block: Int? = nil, page: Int? = nil) {
        var position = load(id)
        if let block { position.block = max(0, block) }
        if let page { position.pdfPage = max(0, page) }
        position.modifiedAt = Date()
        if let data = try? JSONEncoder().encode(position) { UserDefaults.standard.set(data, forKey: key(id)) }
    }
    static func saveVisibleBlock(_ id: String, block: Int, capturedAt: Date) {
        // A dismissed web view must not overwrite navigation performed in a newer view.
        if let position = stored(id), position.modifiedAt > capturedAt { return }
        save(id, block: block)
    }
    static func saveReading(_ id: String, view: String, block: Int? = nil, offset: Double? = nil,
                            page: Int? = nil, pdfOffset: Double? = nil, progress: Double? = nil,
                            capturedAt: Date = Date()) {
        let storedPosition = stored(id)
        var p = storedPosition ?? ReaderPosition()
        if let timestamp = storedPosition?.modifiedAt, timestamp > capturedAt { return }
        #if canImport(ReaderSync)
        if MobileSyncReadingLog.linked(id), view != "digest" {
            // WebKit also captures the top of an untouched page on dismissal.
            // Only a settled user scroll should replace a synchronized bookmark.
            if progress == nil, view == "text", let block, block != p.block { return }
            if let page, view == "pdf" {
                guard MobileSyncReadingLog.position(id, .pdf, index: max(0, page), at: capturedAt) else { return }
            } else if let block, view == "text", progress != nil {
                guard MobileSyncReadingLog.position(id, .text, index: max(0, block), at: capturedAt) else { return }
            }
        }
        #endif
        p.view = view
        if view == "digest" {
            if let block { p.digestBlock = max(0, block) }
            if let offset { p.digestOffset = offset.isFinite ? offset : 0 }
        } else if view == "text" {
            if let block { p.block = max(0, block) }
            if let offset { p.blockOffset = offset.isFinite ? offset : 0 }
        }
        if let page { p.pdfPage = max(0, page) }
        if let pdfOffset { p.pdfOffset = pdfOffset.isFinite ? pdfOffset : 0 }
        if let progress, progress.isFinite {
            p.readingProgress = min(1, max(0, progress)); p.readingUpdatedAt = capturedAt
        }
        // Location-only captures (notably digest/closing) must not supersede
        // a more recent listening percentage with an older reading percentage.
        p.modifiedAt = max(p.modifiedAt, capturedAt)
        if let data = try? JSONEncoder().encode(p) { UserDefaults.standard.set(data, forKey: key(id)) }
    }
    static func saveSpeech(_ id: String, block: Int, progress: Double? = nil) {
        var p = load(id)
        #if canImport(ReaderSync)
        guard MobileSyncReadingLog.position(id, .speech, index: max(0, block), at: Date()) else { return }
        #endif
        p.speechBlock = max(0, block)
        if let progress, progress.isFinite { p.speechProgress = min(1, max(0, progress)) }
        p.speechUpdatedAt = Date()
        // Speech never overwrites the independently saved visual location.
        if let data = try? JSONEncoder().encode(p) { UserDefaults.standard.set(data, forKey: key(id)) }
    }
}

/// PDFKit emits a page-zero notification while replacing a document. It is not a user navigation.
@MainActor final class PDFNavigationState {
    private(set) var isRestoring = false

    @discardableResult func restore(_ view: PDFView, url: URL, page: Int, offset: Double) throws -> Bool {
        guard offset.isFinite else { return false }
        try update(view, url: url, page: page)
        if offset == PositionStore.pageOnlyOffset { return true }
        isRestoring = true
        defer { isRestoring = false }
        #if os(iOS)
        view.layoutIfNeeded()
        guard let scroll = Self.scrollView(in: view), scroll.bounds.height > 0, scroll.contentSize.height > 0 else { return false }
        let low = -scroll.adjustedContentInset.top
        let high = max(low, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: min(high, max(low, CGFloat(offset)))), animated: false)
        #else
        view.layoutSubtreeIfNeeded()
        guard let scroll = view.documentView?.enclosingScrollView, let document = scroll.documentView else { return false }
        let high = max(0, document.bounds.height - scroll.contentView.bounds.height)
        scroll.contentView.scroll(to: CGPoint(x: scroll.contentView.bounds.minX, y: min(high, max(0, CGFloat(offset)))))
        scroll.reflectScrolledClipView(scroll.contentView)
        #endif
        return true
    }
    static func currentOffset(in view: PDFView) -> Double? {
        #if os(iOS)
        return scrollView(in: view).map { Double($0.contentOffset.y) }
        #else
        return view.documentView?.enclosingScrollView.map { Double($0.contentView.bounds.minY) }
        #endif
    }
    #if os(iOS)
    private static func scrollView(in view: UIView) -> UIScrollView? {
        func collect(_ node: UIView) -> [UIScrollView] {
            (node as? UIScrollView).map { [$0] } ?? node.subviews.flatMap(collect)
        }
        return view.subviews.flatMap(collect).max { $0.contentSize.height < $1.contentSize.height }
    }
    #endif

    func update(_ view: PDFView, url: URL, page: Int) throws {
        let requestedPage = page
        isRestoring = true
        defer { isRestoring = false }
        if view.document?.documentURL != url {
            guard let document = PDFDocument(url: url), document.pageCount > 0 else {
                throw ReaderError.message("无法打开 PDF。请返回文献列表，联网后重新打开这篇文献。")
            }
            view.document = document
        }
        guard let document = view.document, document.pageCount > 0,
              let target = document.page(at: max(0, min(requestedPage, document.pageCount - 1))) else { return }
        if view.currentPage != target { view.go(to: target) }
    }
}

enum ReaderSegmentSelection {
    static func panelIndex(block: Int, blocks: [Int], current: Int) -> Int {
        let visible = startingIndex(block: block, blocks: blocks)
        // A restored sentence can be later within the visible source block.
        // Opening controls must not rewind it to that paragraph's first sentence.
        if blocks.indices.contains(current), blocks.indices.contains(visible),
           blocks[current] == blocks[visible] { return current }
        return visible
    }
    static func startingIndex(block: Int, blocks: [Int]) -> Int {
        blocks.firstIndex(where: { $0 >= block }) ?? max(0, blocks.count - 1)
    }
}
