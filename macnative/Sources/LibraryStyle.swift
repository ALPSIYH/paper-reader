import SwiftUI

/// Color decisions shared by the library, the document and the inspectors.
/// Use named system colors for text, so selection and increased contrast still work.
enum LibraryStyle {
    private static func tone(_ light: Int, _ dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
                           green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        })
    }
    static let accent = tone(0x24675F, 0x89CEC0)
    static let paper = tone(0xFDFCF9, 0x202322)
    static let sidebar = tone(0xF1F3F0, 0x1A1E1D)
    static let sheet = tone(0xFFFFFF, 0x252827)
    static let ink = tone(0x1F3532, 0xE3F0E9)
    static let rule = tone(0x283F38, 0xDCEAE1).opacity(0.12)
}

extension Row {
    var displayChinese: String? {
        guard let name = titleZh?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty, name != title else { return nil }
        return name
    }
    var titleHelp: String { [title, displayChinese, byline, journal].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n") }
    var safeProgress: Double { min(1, max(0, Double(progress) / 100)) }
}
