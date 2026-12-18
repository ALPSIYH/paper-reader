import Foundation

/// One reader opening, measured from the original end of its asynchronous load.
struct ReaderResumeTicket: Hashable, Sendable {
    let paperID: String
    let id: UUID
    let deadline: ContinuousClock.Instant

    init(paperID: String, started: ContinuousClock.Instant = .now) {
        self.paperID = paperID
        id = UUID()
        deadline = started.advanced(by: .seconds(15))
    }
}

/// Owned by the capsule, never observed by the toolbar's parent view.
struct ReaderResumeLifetime {
    private(set) var ticket: ReaderResumeTicket?
    private(set) var completed = false
    private(set) var expired = false

    mutating func begin(_ next: ReaderResumeTicket) -> Bool {
        if ticket == next { return !completed }
        ticket = next
        completed = false
        expired = false
        return true
    }

    @discardableResult
    mutating func finish(_ expected: ReaderResumeTicket, now: ContinuousClock.Instant = .now,
                         voiceOver: Bool, cancelled: Bool) -> Bool {
        guard !cancelled, ticket == expected, !completed, now >= expected.deadline else { return false }
        completed = true
        // A VoiceOver user keeps the prompt; later VO changes do not start a new timer.
        expired = !voiceOver
        return true
    }

    func showsResume(available: Bool) -> Bool { available && !expired }

    func showsCapsule(spaceAvailable: Bool, resumeAvailable: Bool, followAvailable: Bool) -> Bool {
        spaceAvailable && (followAvailable || showsResume(available: resumeAvailable))
    }

    static func waitForDeadline(_ ticket: ReaderResumeTicket) async -> Bool {
        do {
            try await Task.sleep(until: ticket.deadline, clock: .continuous)
            try Task.checkCancellation()
            return true
        } catch { return false }
    }
}
