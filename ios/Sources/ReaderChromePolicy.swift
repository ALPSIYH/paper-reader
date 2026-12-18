import Foundation

enum ReaderChromePolicy {
    static func hidden(direction: Int, atTop: Bool, atBottom: Bool, current: Bool) -> Bool {
        if atTop || atBottom { return false }
        if direction == 0 { return current }
        return direction > 0
    }
}
