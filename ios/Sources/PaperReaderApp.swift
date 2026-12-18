import SwiftUI
import UIKit

/// All foreground accents have separate light and dark values. Keep surfaces
/// quiet enough for system labels and the user's increased contrast setting.
enum ReaderPalette {
    private static func pair(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            let rgb = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        })
    }
    static let ink = pair(0x146556, 0x80D6BD)
    static let wash = pair(0xE3F0EA, 0x1C3630)
    static let paper = pair(0xF5F5EF, 0x101513)
    static let ochre = pair(0x905915, 0xF1BE73)
    static let secondary = pair(0x586660, 0xAFBDB6)
}

@main struct PaperReaderApp: App {
    init() { ReadingTypography.register() }
    @StateObject private var library = LibraryStore()
    @StateObject private var speech = SpeechPlayer.appPlayer()
    @StateObject private var experience = LibraryExperienceStore()
    @ObservedObject private var sync = MobileSyncController.shared
    @ObservedObject private var jobs = ReaderJobs.shared
    @Environment(\.scenePhase) private var phase
    @State private var protectedGenerationIDs = Set<String>()

    var body: some Scene {
        WindowGroup {
            LibraryHomeView { paper, fromPlayback in
                ReaderScreen(prepared: paper, fromPlayback: fromPlayback)
            }
            .environmentObject(library)
            .environmentObject(speech)
            .environmentObject(experience)
            .tint(ReaderPalette.ink)
            .disabled(sync.merging)
            .overlay { if sync.merging { ProgressView("正在合并阅读记录").padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18)) } }
            .task {
                sync.start(library: library, experience: experience)
                do { try await MobileIntelligence.updateServices() } catch { sync.recordFailure(error) }
                ReaderAudioPrebuild.install(speech)
                try? await jobs.restore()
            }
            .onReceive(jobs.$jobs) { snapshot in
                let active = Set(snapshot.filter { [.queued, .running, .paused].contains($0.state) }.map(\.paperID))
                for id in protectedGenerationIDs.subtracting(active) { library.setGenerating(id, active: false) }
                for id in active.subtracting(protectedGenerationIDs) { library.setGenerating(id, active: true) }
                protectedGenerationIDs = active
            }
            .onChange(of: phase) { _, value in
                jobs.setForeground(value == .active)
                if value != .inactive { sync.foreground(value == .active) }
                if value != .active { Task { await experience.flush() } }
            }
            .onChange(of: speech.hasStarted) { _, started in
                if started, !speech.paperID.isEmpty { experience.markListening(speech.paperID); saveListeningPosition() }
            }
            .onChange(of: speech.currentIndex) { _, _ in saveListeningPosition() }
            .onChange(of: speech.hasFinished) { _, _ in saveListeningPosition() }
            .onChange(of: speech.paperID) { _, id in library.setListening(id.isEmpty ? nil : id) }
        }
    }

    private func saveListeningPosition() {
        guard speech.hasStarted, !speech.paperID.isEmpty, let document = speech.document,
              document.sentences.indices.contains(speech.currentIndex) else { return }
        let fraction = speech.hasFinished ? 1 : Double(speech.currentIndex) / Double(max(1, document.sentences.count))
        PositionStore.saveSpeech(speech.paperID, block: document.sentences[speech.currentIndex].block, progress: fraction)
        experience.recordProgress(speech.paperID, fraction: fraction, completed: speech.hasFinished)
    }
}
