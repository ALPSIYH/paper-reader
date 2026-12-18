import Foundation
import SwiftUI
import UIKit
import CoreText
import WebKit

/// iOS adaptation of macnative/Sources/Fonts.swift and RichText.swift.
/// The current desktop implementation uses SF for Latin paragraphs; the older
/// introductory comment mentioning New York no longer describes its code.
@MainActor enum ReadingTypography {
    static let fontNames = ["SourceHanSerifCN-Regular", "SourceHanSerifCN-Medium", "SourceHanSerifCN-Bold"]
    private(set) static var hasHan = false
    private static var registered = false

    static func register(bundle: Bundle = .main) {
        guard !registered else { return }
        registered = true
        for name in fontNames {
            if let url = bundle.url(forResource: name, withExtension: "otf", subdirectory: "Fonts") {
                CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
            }
        }
        hasHan = UIFont(name: "SourceHanSerifCN-Medium", size: 12) != nil
    }

    // Identical threshold to macnative Draft.isCJK, rather than treating one
    // Han character embedded in an English paragraph as a Chinese paragraph.
    static func isCJK(_ text: String) -> Bool {
        var cjk = 0, latin = 0
        for scalar in text.unicodeScalars {
            if (0x3400...0x9FFF).contains(scalar.value) { cjk += 1 }
            else if scalar.properties.isAlphabetic { latin += 1 }
        }
        return cjk > 0 && Double(cjk) >= Double(cjk + latin) * 0.3
    }

    static func scaledSize(_ base: CGFloat, style: UIFont.TextStyle = .body,
                           traits: UITraitCollection? = nil) -> CGFloat {
        UIFontMetrics(forTextStyle: style).scaledValue(for: base, compatibleWith: traits)
    }

    static func readerSize(_ base: CGFloat, traits: UITraitCollection? = nil) -> CGFloat {
        scaledSize(min(24, max(13, base)), traits: traits)
    }

    static func readerSize(_ base: CGFloat, dynamicTypeSize: DynamicTypeSize) -> CGFloat {
        let category: UIContentSizeCategory
        switch dynamicTypeSize {
        case .xSmall: category = .extraSmall
        case .small: category = .small
        case .medium: category = .medium
        case .large: category = .large
        case .xLarge: category = .extraLarge
        case .xxLarge: category = .extraExtraLarge
        case .xxxLarge: category = .extraExtraExtraLarge
        case .accessibility1: category = .accessibilityMedium
        case .accessibility2: category = .accessibilityLarge
        case .accessibility3: category = .accessibilityExtraLarge
        case .accessibility4: category = .accessibilityExtraExtraLarge
        case .accessibility5: category = .accessibilityExtraExtraExtraLarge
        @unknown default: category = .large
        }
        return readerSize(base, traits: UITraitCollection(preferredContentSizeCategory: category))
    }

    static func fontName(weight: UIFont.Weight) -> String {
        let suffix = weight.rawValue >= UIFont.Weight.medium.rawValue ? "Bold"
            : weight.rawValue < UIFont.Weight.regular.rawValue ? "Regular" : "Medium"
        return "SourceHanSerifCN-" + suffix
    }

    static func systemWeight(_ weight: UIFont.Weight) -> UIFont.Weight {
        if weight.rawValue >= UIFont.Weight.bold.rawValue { return .bold }
        if weight.rawValue >= UIFont.Weight.semibold.rawValue { return .semibold }
        if weight.rawValue >= UIFont.Weight.medium.rawValue { return .medium }
        return .regular
    }

    static func uiFont(for text: String, size: CGFloat, weight: UIFont.Weight = .regular,
                       serifCJK: Bool = UserDefaults.standard.string(forKey: "cjkFont") != "sans",
                       style: UIFont.TextStyle = .body, traits: UITraitCollection? = nil) -> UIFont {
        register()
        let base: UIFont
        if isCJK(text), serifCJK {
            // Fonts.swift uses Songti when the bundled Han fonts are unavailable.
            // iOS may not have Songti; the final fallback remains a readable system font.
            let heavy = weight.rawValue >= UIFont.Weight.medium.rawValue
            base = UIFont(name: fontName(weight: weight), size: size)
                ?? UIFont(name: heavy ? "STSongti-SC-Bold" : "STSongti-SC-Regular", size: size)
                ?? UIFont.systemFont(ofSize: size, weight: systemWeight(weight))
        } else {
            base = UIFont.systemFont(ofSize: size, weight: systemWeight(weight))
        }
        return UIFontMetrics(forTextStyle: style).scaledFont(for: base, compatibleWith: traits)
    }

    static func font(for text: String, size: CGFloat, weight: UIFont.Weight = .regular,
                     serifCJK: Bool = UserDefaults.standard.string(forKey: "cjkFont") != "sans",
                     style: UIFont.TextStyle = .body, traits: UITraitCollection? = nil) -> Font {
        Font(uiFont(for: text, size: size, weight: weight, serifCJK: serifCJK, style: style, traits: traits))
    }

    /// Register ReaderFontScheme on the WK configuration, and permit reader-font:
    /// in its font-src CSP. The three exact PostScript names also work in native UI.
    static var fontFaceCSS: String {
        fontNames.map { name in
            "@font-face{font-family:'\(name)';src:url('reader-font://bundle/\(name).otf') format('opentype');font-display:swap;}"
        }.joined(separator: "\n")
    }

    static func cssFamilies(serifCJK: Bool) -> String {
        let regular = serifCJK ? "'SourceHanSerifCN-Medium','Songti SC',serif" : "-apple-system,sans-serif"
        let bold = serifCJK ? "'SourceHanSerifCN-Bold','Songti SC',serif" : "-apple-system,sans-serif"
        let light = serifCJK ? "'SourceHanSerifCN-Regular','Songti SC',serif" : "-apple-system,sans-serif"
        return ":root{--reading-latin:-apple-system,sans-serif;--reading-cjk:\(regular);--reading-cjk-bold:\(bold);--reading-cjk-light:\(light);}"
    }
}

/// Only the three bundled font URLs are served. No arbitrary file path or
/// network URL is accepted. Font reads share one actor; cancellation is tracked
/// on MainActor so WK never receives a callback after cancelling a scheme task.
@MainActor final class ReaderFontScheme: NSObject, WKURLSchemeHandler {
    private let directory: URL?
    private let files = ReaderFontFiles()
    private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]

    init(bundle: Bundle = .main) {
        directory = bundle.resourceURL?.appendingPathComponent("Fonts", isDirectory: true)
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        let id = ObjectIdentifier(urlSchemeTask)
        guard let url = urlSchemeTask.request.url,
              url.scheme == "reader-font", url.host == "bundle",
              url.query == nil, url.fragment == nil,
              ReadingTypography.fontNames.contains(url.deletingPathExtension().lastPathComponent),
              url.pathExtension == "otf",
              url.path == "/" + url.lastPathComponent,
              let directory else {
            urlSchemeTask.didFailWithError(URLError(.badURL)); return
        }
        let path = directory.appendingPathComponent(url.lastPathComponent)
        tasks[id] = Task { [weak self, files] in
            do {
                let data = try await files.read(path)
                guard !Task.isCancelled, let self, self.tasks.removeValue(forKey: id) != nil else { return }
                // Font URLs are a different origin from loadHTMLString's page.
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
                    "Content-Type": "font/otf", "Content-Length": String(data.count),
                    "Access-Control-Allow-Origin": "*"
                ])!
                urlSchemeTask.didReceive(response)
                urlSchemeTask.didReceive(data)
                urlSchemeTask.didFinish()
            } catch {
                guard !Task.isCancelled, let self, self.tasks.removeValue(forKey: id) != nil else { return }
                urlSchemeTask.didFailWithError(error)
            }
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        tasks.removeValue(forKey: ObjectIdentifier(urlSchemeTask))?.cancel()
    }
}

private actor ReaderFontFiles {
    func read(_ url: URL) throws -> Data { try Data(contentsOf: url, options: .mappedIfSafe) }
}
