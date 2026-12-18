import Foundation
import CoreGraphics

struct ReaderSelection: Codable, Equatable {
    var block: Int
    var text: String
    var start: Int = 0
    var end: Int = 0
    var sentence: Int?
    var page: Int?
}

struct ReaderParagraph: Codable {
    var block: Int
    var text: String
    var language: String
    var pairedBlock: Int?
    var pairedText: String?
    var page: Int?
}

struct ReaderTextHighlight: Codable, Identifiable {
    var id: String
    var block: Int
    var start: Int
    var end: Int
}

struct ReaderMedia: Identifiable {
    var id = UUID()
    var kind: String
    var source: String
    var title: String
}

struct ReaderContentAction {
    var kind: String
    var selection: ReaderSelection?
    var media: ReaderMedia?
    var markID: String?
    var view: String?
}

struct ReaderViewport: Equatable {
    var view = "text"
    var block = 0
    var offset = 0.0
    var y = 0.0
    var direction = 0
    var manual = false
    /// False only for the sparse messages sent while the page is still moving.
    var settled = true
    var narrationVisible = false
    var atTop = true
    var atBottom = false
    var progress: Double? = nil
    var selection = false
    var panel = false
    var finding = false
}

struct ReaderPDFOutline: Identifiable, Equatable {
    var id: Int
    var title: String
    var depth: Int
    /// PDF destinations use zero-based pages; stored annotations retain desktop's one-based format.
    var page: Int
}

struct ReaderAccessibilityParagraph: Decodable {
    var id: String?
    var role: String?
    var action: String?
    var value: String?
    var block: Int
    var text: String
    var language: String
    var heading: Bool
    var x: Double
    var y: Double
    var width: Double
    var height: Double
}
