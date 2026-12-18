import Foundation
import Combine

@MainActor private final class ReaderAnswerCapture { var text = ""; var seam: String?; var published = ContinuousClock.now - .seconds(1); var flushPending = false }   // 第一段字立即显示，之后约每 100 ms 刷新一次

/// The streaming answer lives in its own observable object so that only the
/// answer row re-renders per fragment; the reader screen observes the workspace.
@MainActor final class ReaderAnswerStream: ObservableObject {
    @Published fileprivate(set) var text = ""
}

@MainActor
final class ReaderWorkspace: ObservableObject {
    static let shared: ReaderWorkspace = {
        #if DEBUG && os(iOS)
        if ReaderValidationServices.enabled { return ReaderWorkspace(client: ReaderValidationServices.client(usageStore: .shared)) }
        #endif
        return ReaderWorkspace()
    }()
    @Published private(set) var notes: [ReaderNote] = []
    @Published private(set) var turns: [ReaderAskTurn] = []
    @Published private(set) var canRestoreConversation = false
    let answerStream = ReaderAnswerStream()
    var answer: String { answerStream.text }
    @Published private(set) var asking = false
    @Published private(set) var askError: String?
    @Published private(set) var translation: ReaderTranslation?
    @Published private(set) var digest: ReaderDigestDocument?
    @Published private(set) var paperID: String?
    @Published private(set) var persistenceErrors: [String: String] = [:]
    @Published private(set) var savingNoteKeys: Set<String> = []
    private var noteSaves: [String: Task<ReaderNote, Error>] = [:]
    private var highlightRemovals: [String: Task<Void, Error>] = [:]
    private let store: ReaderWorkspaceStore
    private let client: DeepSeekClient
    private let digestService: ReaderDigestService
    private var askTask: Task<Void, Never>?
    private var translationTask: Task<Void, Never>?
    private var askToken = UUID()
    private var openToken = UUID()
    private var lastQuestion: (String, ReaderAskContext)?
    init(store: ReaderWorkspaceStore = .shared, client: DeepSeekClient = DeepSeekClient(), digestService: ReaderDigestService? = nil) {
        self.store = store; self.client = client; self.digestService = digestService ?? ReaderDigestService(client: client)
    }
    func open(_ paper: PreparedPaper) async throws {
        if paperID != paper.id {
            stopAsking(); askToken = UUID(); translationTask?.cancel(); translation = nil; lastQuestion = nil
            openToken = UUID(); paperID = paper.id
            notes = []; turns = []; canRestoreConversation = false
            answerStream.text = ""; asking = false; askError = nil; digest = nil
        }
        let token = openToken
        try await store.setTitle(paper.paper.title, paperID: paper.id)
        let loaded = try await digestService.load(paper: paper)
        guard openToken == token else { return }
        digest = loaded
        try await refreshSynced(paper.id)
    }
    func refreshSynced(_ id: String) async throws {
        guard paperID == id else { return }
        let record = try await store.read(id)
        guard paperID == id else { return }
        let live = record.notes.filter { $0.deletedAt == nil }
        if live != notes { notes = live }
        if record.turns != turns { turns = record.turns }
        canRestoreConversation = record.cleared?.isEmpty == false
    }
    func reloadDigest(_ paper: PreparedPaper) async throws {
        let loaded = try await digestService.load(paper: paper)
        if paperID == paper.id { digest = loaded }
    }
    private func refreshNotes(_ id: String) async throws {
        let record = try await store.read(id)
        if paperID == id { notes = record.notes.filter { $0.deletedAt == nil } }
    }
    func noteIsSaved(text: String, anchor: ReaderAnchor?, kind: String = "ai") -> Bool {
        guard let paperID else { return false }
        return notes.contains { ReaderNoteRules.sameNote($0, paperID: paperID, text: text, anchor: anchor, kind: kind) }
    }
    func noteIsSaving(text: String, anchor: ReaderAnchor?, kind: String = "ai") -> Bool {
        guard let paperID else { return false }
        return savingNoteKeys.contains(ReaderNoteRules.key(paperID: paperID, text: text, anchor: anchor, kind: kind, highlight: false))
    }
    @discardableResult func addNote(text: String, anchor: ReaderAnchor?, kind: String = "me", model: String? = nil,
                                    paragraph: String? = nil) async throws -> ReaderNote {
        guard let id = paperID else { throw ReaderError.message("没有打开文献") }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ReaderError.message("笔记内容不能为空") }
        if let error = anchor?.validationError { throw ReaderError.message(error) }
        if let anchor, let paragraph, ReaderNoteRules.range(anchor, in: paragraph) == nil {
            throw ReaderError.message("选区无法在当前可见段落中定位，请重新选择后保存")
        }
        let note = ReaderNote(paperID: id, kind: kind, model: model ?? (kind == "ai" ? "DeepSeek Flash" : nil), text: text, anchor: anchor)
        let key = ReaderNoteRules.key(paperID: id, text: text, anchor: anchor, kind: kind, highlight: note.isHighlight)
        if let pending = noteSaves[key] { return try await pending.value }
        // Insert the task before the first suspension. Repeated UI calls join it;
        // independent callers still meet the same atomic Store.add gate.
        let task = Task { @MainActor in
            let result = try await store.add(note, paragraph: paragraph)
            try await refreshNotes(id)
            return result.note
        }
        noteSaves[key] = task; savingNoteKeys.insert(key)
        defer { noteSaves.removeValue(forKey: key); savingNoteKeys.remove(key) }
        return try await task.value
    }
    func editNote(_ note: ReaderNote, text: String) async throws { try await store.edit(note, text: text); try await refreshNotes(note.paperID) }
    func deleteNote(_ note: ReaderNote) async throws { try await store.delete(note); try await refreshNotes(note.paperID) }
    @discardableResult func addHighlight(text: String, anchor: ReaderAnchor, paragraph: String? = nil) async throws -> ReaderNote {
        try await addNote(text: text, anchor: anchor, model: "highlight", paragraph: paragraph)
    }
    func removeHighlights(anchor: ReaderAnchor, paragraph: String) async throws {
        guard let id = paperID else { throw ReaderError.message("没有打开文献") }
        let key = ReaderNoteRules.key(paperID: id, text: anchor.quote, anchor: anchor, kind: "me", highlight: true)
        if let pending = highlightRemovals[key] { return try await pending.value }
        let task = Task { @MainActor in
            _ = try await store.removeHighlights(paperID: id, anchor: anchor, paragraph: paragraph)
            try await refreshNotes(id)
        }
        highlightRemovals[key] = task
        defer { highlightRemovals.removeValue(forKey: key) }
        try await task.value
    }
    func exportAllNotes() async throws -> URL { try await store.exportAllNotes() }
    func clearConversation() async throws {
        guard let id = paperID else { throw ReaderError.message("没有打开文献") }
        guard !asking else { throw ReaderError.message("请先停止回答") }
        try await store.clearConversation(paperID: id, visible: Set(turns.map(\.id)))
        try await refreshSynced(id)
        if paperID == id { answerStream.text = ""; askError = nil; lastQuestion = nil }
    }
    func restoreConversation() async throws {
        guard let id = paperID, !asking else { return }
        try await store.restoreConversation(paperID: id)
        try await refreshSynced(id)
    }
    static func prefix(_ context: ReaderAskContext) -> String {
        var whereParts: [String] = []
        if let section = context.section, !section.isEmpty { whereParts.append(ReaderAskRules.quote(section, limit: 200)) }
        if context.block >= 0 { whereParts.append("¶\(context.block)") }
        if let n = context.sentenceNumber, let total = context.sentenceTotal, total > 0 { whereParts.append("第 \(n)/\(total) 句（\(Int((Double(n) / Double(total) * 100).rounded(.toNearestOrEven)))%）") }
        var lines = whereParts.isEmpty ? [] : ["【提問位置】" + whereParts.joined(separator: " · ")]
        if let s = context.selection, !s.isEmpty { lines.append("【選取的文字】「\(ReaderAskRules.quote(s, limit: 2000))」") }
        if let s = context.sentence, !s.isEmpty { lines.append("【剛聽到的句子】「\(ReaderAskRules.quote(s, limit: 1500))」") }
        if !context.paragraph.isEmpty { lines.append("【所在段落】「\(ReaderAskRules.quote(context.paragraph, limit: 3000))」") }
        let progress = ReaderAskRules.progress(context.progress)
        if !progress.isEmpty { lines.append("【閱讀進度】" + progress) }
        return lines.joined(separator: "\n")
    }
    static func messages(question: String, context: ReaderAskContext, history: [ReaderAskTurn], prompts: ReaderServicePrompts) throws -> [[String: String]] {
        var rows: [[String: String]] = []
        let recent = Array(history.suffix(24))
        for turn in recent {
            if turn.role == "user" { rows.append(["role": "user", "content": (turn.prefix.map { $0 + "\n" } ?? "") + "【問題】" + turn.content]) }
            else if !rows.isEmpty && !turn.content.isEmpty { rows.append(["role": "assistant", "content": turn.content]) }
        }
        let user = prefix(context) + "\n【問題】" + question
        let system = try prompts.text("ASK_SYSTEM")
        let budget = max(0, 1_000_000 - 8000 - 2200 - rows.reduce(0) { $0 + DeepSeekClient.estimatedTokens($1["content"] ?? "") }
            - DeepSeekClient.estimatedTokens(system) - DeepSeekClient.estimatedTokens(user))
        let fit = ReaderAskRules.fit(context.fullText, budget: budget)
        let composed = context.fullText.isEmpty ? system : system + "\n\n" + ReaderAskRules.header(context, fit: fit) + "\n" + fit.text + "\n===== 全文結束 ====="
        return [["role": "system", "content": composed]] + rows + [["role": "user", "content": user]]
    }

    func ask(_ question: String, context: ReaderAskContext) {
        guard let id = paperID, !asking else { return }
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        guard q.count <= 4000 else { askError = "问题最多 4000 字"; return }
        guard context.fullText.count <= 4_000_000 else { askError = "全文超过 4,000,000 字，无法发送"; return }
        let token = UUID(); askToken = token; asking = true; answerStream.text = ""; askError = nil; lastQuestion = (q, context)
        let client = client, store = store
        let capture = ReaderAnswerCapture()
        askTask = Task {
            var fullAnswer = "", stopped = false, failure: String?
            let prefix = Self.prefix(context)
            do {
                let prompts = try ReaderServicePrompts(), history = try await store.read(id).turns
                let original = try Self.messages(question: q, context: context, history: history, prompts: prompts)
                for continuation in 0...2 {
                    try Task.checkCancellation()
                    let messages = continuation == 0 ? original : original + [["role": "assistant", "content": fullAnswer], ["role": "user", "content": try prompts.text("ASK_CONTINUE_PROMPT")]]
                    let previous = fullAnswer
                    capture.seam = continuation == 0 ? nil : ""
                    let result = try await client.stream(messages: messages, maxTokens: 8000) { [self] fragment in
                        await MainActor.run {
                            if let seam = capture.seam {
                                capture.seam = seam + fragment
                                if capture.seam!.count >= 80 {
                                    capture.text += Self.trimSeam(previous, capture.seam!); capture.seam = nil
                                }
                            } else { capture.text += fragment }
                            guard self.askToken == token, self.paperID == id else { return }
                            // At most ~10 screen updates per second; a trailing flush shows the tail.
                            if ContinuousClock.now - capture.published >= .milliseconds(100) {
                                capture.published = .now; self.answerStream.text = capture.text
                            } else if !capture.flushPending {
                                capture.flushPending = true
                                Task { @MainActor [weak self] in
                                    try? await Task.sleep(for: .milliseconds(100))
                                    capture.flushPending = false
                                    guard let self, self.askToken == token, self.paperID == id, self.asking else { return }
                                    capture.published = .now; self.answerStream.text = capture.text
                                }
                            }
                        }
                    }
                    var addition = result.text
                    if continuation > 0 { addition = Self.trimSeam(previous, addition) }
                    fullAnswer += addition; capture.text = fullAnswer
                    if self.paperID == id && self.askToken == token { self.answerStream.text = fullAnswer }
                    if result.finish != "length" { break }
                    if continuation == 2 { failure = "回答达到长度上限，已保留现有内容" }
                }
            } catch {
                stopped = Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled
                fullAnswer = capture.text
                if !stopped { failure = error.localizedDescription }
            }
            if !fullAnswer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (failure == nil || stopped || failure?.contains("长度上限") == true) {
                do {
                    try await store.appendRound(paperID: id,
                        question: .init(role: "user", content: q, prefix: prefix, anchor: context.anchor),
                        answer: .init(role: "assistant", content: fullAnswer, anchor: context.anchor, stopped: stopped))
                } catch { self.persistenceErrors[id] = error.localizedDescription; failure = "对话没有保存：" + error.localizedDescription }
            }
            if self.paperID == id && self.askToken == token {
                do { self.turns = try await store.read(id).turns }
                catch { self.persistenceErrors[id] = error.localizedDescription; failure = error.localizedDescription }
                self.asking = false; self.askError = failure
                if failure == nil { self.answerStream.text = "" }
            }
        }
    }
    static func trimSeam(_ done: String, _ next: String) -> String {
        let tail = Array(done.suffix(80)), head = Array(next.prefix(80))
        for n in stride(from: min(tail.count, head.count), through: 1, by: -1) {
            if Array(tail.suffix(n)) == Array(head.prefix(n)) { return String(next.dropFirst(n)) }
        }
        return next
    }
    func stopAsking() { askTask?.cancel() }
    func retryAsk() { guard let (q, context) = lastQuestion else { return }; ask(q, context: context) }
    func translate(_ text: String, anchor: ReaderAnchor) {
        translationTask?.cancel()
        let value = ReaderTranslation(source: text, anchor: anchor), id = paperID
        translation = value
        translationTask = Task {
            do {
                guard text.count <= 6000 else { throw ReaderError.message("所选文字最多 6000 字") }
                let prompts = try ReaderServicePrompts()
                let output = try await client.chatText(messages: [["role": "system", "content": prompts.text("TRANSLATE_SYSTEM")], ["role": "user", "content": text]])
                guard translation?.id == value.id, paperID == id else { return }
                translation?.text = output
            } catch {
                guard translation?.id == value.id, paperID == id, !Task.isCancelled else { return }
                translation?.error = error.localizedDescription
            }
        }
    }
    func retryTranslation() { if let t = translation { translate(t.source, anchor: t.anchor) } }
    func clearTranslation() { translationTask?.cancel(); translation = nil }
    func saveTranslationAsNote(paragraph: String? = nil) async throws {
        guard let t = translation, let text = t.text else { throw ReaderError.message("没有可保存的译文") }
        _ = try await addNote(text: text, anchor: t.anchor, kind: "ai", paragraph: paragraph)
    }
}
