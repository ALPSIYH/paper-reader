import SwiftUI

/// This stable child owns timed expiry. Its parent owns only explicit user consumption.
struct ReaderReturnCapsule: View {
    let paperID: String
    let ticket: ReaderResumeTicket?
    let resumeAvailable: Bool
    let followAvailable: Bool
    let spaceAvailable: Bool
    let resumeLabel: String
    let resume: () -> Void
    let follow: () -> Void
    let dismissResume: () -> Void
    let audit: (String, [String: Any]) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var lifetime = ReaderResumeLifetime()
    @State private var currentVoiceOver = false

    var body: some View {
        VStack(spacing: 0) {
            if lifetime.showsCapsule(spaceAvailable: spaceAvailable, resumeAvailable: resumeAvailable,
                                     followAvailable: followAvailable) {
                GlassEffectContainer {
                    HStack(spacing: 0) {
                        Button(followAvailable ? "回到正在读的地方" : resumeLabel) {
                            if followAvailable { follow() } else { resume() }
                        }.padding(.horizontal, 14).frame(minHeight: 44)
                        if !followAvailable {
                            Button("关闭", systemImage: "xmark", action: dismissResume)
                                .labelStyle(.iconOnly).frame(width: 44, height: 44)
                        }
                    }.font(.subheadline).glassEffect(.regular.interactive(), in: .capsule)
                        .glassEffectTransition(reduceMotion ? .identity : .materialize)
                }.padding(.bottom, 6).accessibilityIdentifier("reader.return-capsule")
            }
        }
        .onChange(of: voiceOver, initial: true) { _, enabled in currentVoiceOver = enabled }
        .task(id: ticket) {
            guard let ticket, ticket.paperID == paperID, lifetime.begin(ticket) else { return }
            currentVoiceOver = voiceOver
            guard await ReaderResumeLifetime.waitForDeadline(ticket), !Task.isCancelled else { return }
            let didFinish = lifetime.finish(ticket, voiceOver: currentVoiceOver, cancelled: Task.isCancelled)
            if didFinish {
                audit("resume-timer-woke", ["voiceOver": currentVoiceOver, "cancelled": false,
                    "expired": lifetime.expired, "owner": "ReaderReturnCapsule"])
            }
        }
    }
}
