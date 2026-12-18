// Ownership of a native menu shown after a large-content-viewer gesture.
// UIKit remains responsible for the gesture, menu presentation and animation.
struct SpeechMiniMenuState {
    private(set) var lcvEnabled = false
    private(set) var transaction: Int?
    private(set) var temporaryPrimaryMenu = false
    private var serial = 0

    var menuAttached: Bool { transaction != nil || !lcvEnabled }
    mutating func setEnabled(_ value: Bool) {
        guard lcvEnabled != value else { return }
        lcvEnabled = value
        cancel()
    }
    mutating func beginFromLCV(validItem: Bool) -> Int? {
        guard lcvEnabled, validItem, transaction == nil else { return nil }
        serial += 1
        transaction = serial
        temporaryPrimaryMenu = true
        return serial
    }
    mutating func menuWillDisplay() -> Int {
        if let transaction { return transaction }
        serial += 1
        transaction = serial
        // Native long press while LCV is off never changes the ordinary primary action.
        temporaryPrimaryMenu = false
        return serial
    }
    @discardableResult mutating func finish(_ token: Int) -> Bool {
        guard transaction == token else { return false }
        cancel()
        return true
    }
    mutating func cancel() {
        transaction = nil
        temporaryPrimaryMenu = false
    }
}
