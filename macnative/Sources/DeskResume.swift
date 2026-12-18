import Foundation

/// An exact saved location, never a page or paragraph guessed from progress.
enum DeskResume: Equatable {
    case text(Int)  // Display block ID, after resolving the canonical block number.
    case pdf(Int)   // One-based page. Check the upper bound against the loaded PDF.

    static func target(view: String?, position: Int?, audio: Int?, hasPDF: Bool,
                       hasDraft: Bool, blocks: [Block]) -> DeskResume? {
        if view == "pdf", hasPDF, let page = position, page > 0 {
            return .pdf(page)
        }
        guard hasDraft else { return nil }
        // An audio playhead is useful only when no visual position was recorded.
        let number = view == "text" ? position : (view == nil ? audio : nil)
        guard let number, number >= 0,
              let block = blocks.first(where: { $0.isAt(number) }) else { return nil }
        return .text(block.id)
    }
}

/// Read the optional speech anchor from the same local detail response. A stale
/// or malformed anchor must neither break a normal open nor revive a reset.
struct DeskDocument: Decodable {
    let info: DocInfo
    let audio: Int?

    private enum Keys: String, CodingKey { case position, b }

    init(from decoder: Decoder) throws {
        info = try DocInfo(from: decoder)
        if info.read_state == "reading", info.last_view == nil,
           let position = try? decoder.container(keyedBy: Keys.self).nestedContainer(keyedBy: Keys.self, forKey: .position) {
            audio = try? position.decode(Int.self, forKey: .b)
        } else {
            audio = nil
        }
    }
}
