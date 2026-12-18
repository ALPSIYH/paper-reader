/// Presentation and callback ownership only. No audio state or player lifecycle.
struct SpeechMiniPresentation: Equatable {
    var title: String
    var position: String
    var wantsPlayback: Bool
    var isLoading: Bool
    var hasStarted: Bool
    var hasError: Bool
    var isInline: Bool

    var readingLabel: String { "回到阅读，" + title }
    var subtitle: String? { isInline ? nil : position }
    var playbackLabel: String {
        hasError ? "重试" : wantsPlayback ? "暂停" : hasStarted ? "继续" : "播放"
    }
    var playbackValue: String { isLoading ? "准备中" : "" }
    var playbackSymbol: String { wantsPlayback ? "pause.fill" : "play.fill" }
}

/// UIActions retain this stable holder; updating a sentence never rebuilds menus.
@MainActor final class SpeechMiniActions {
    private var onOpen: () -> Void = {}
    private var onToggle: () -> Void = {}
    private var onStop: () -> Void = {}

    func update(open: @escaping () -> Void, toggle: @escaping () -> Void, stop: @escaping () -> Void) {
        onOpen = open
        onToggle = toggle
        onStop = stop
    }
    func open() { onOpen() }
    func toggle() { onToggle() }
    func stop() { onStop() }
}
