import SwiftUI
import UniformTypeIdentifiers

@MainActor enum MacBookIntake {
    struct Plan: Decodable { let pages: Int; let chapters: String; let sha256: String }
    struct Confirmed: Decodable { let book: String; let chapters: Int }
    static func choose(_ store: Store) async {
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.pdf]
        picker.message = "请选择已设为普通文件夹书库中的图书。原 PDF 保持不变。"
        picker.allowsMultipleSelection = false
        guard picker.runModal() == .OK, let url = picker.url else { return }
        do {
            let plan = try await API.post(Plan.self,"library/chapters",body:["path":url.path])
            let confirm = NSAlert()
            confirm.messageText = "核对 \(url.lastPathComponent) 的章节"
            confirm.informativeText = "共 \(plan.pages) 页。以 PDF 实际页码为准，每行填写起止页和标题，例如「3-18 导论」。请核对自动识别的页码。保存后可以分章阅读，不会自动翻译或合成语音。"
            let view = NSScrollView(frame:NSRect(x:0,y:0,width:450,height:240))
            let edit = NSTextView(frame:view.bounds)
            edit.autoresizingMask = [.width]
            edit.isRichText = false
            edit.isAutomaticDashSubstitutionEnabled = false
            edit.font = .systemFont(ofSize:14)
            edit.string = plan.chapters
            view.documentView = edit
            view.hasVerticalScroller = true
            confirm.accessoryView = view
            confirm.addButton(withTitle:"确认章节")
            confirm.addButton(withTitle:"取消")
            confirm.window.initialFirstResponder = edit
            while confirm.runModal() == .alertFirstButtonReturn {
                do {
                    let out = try await API.post(Confirmed.self,"library/chapters",body:["path":url.path, "sha256":plan.sha256, "chapters":edit.string])
                    await store.loadBrowse()
                    if let book = store.books.first(where: { $0.id == out.book }) { store.browse(book:book) }
                    Toast.show("已确认 \(out.chapters) 章")
                    return
                } catch { confirm.informativeText = error.localizedDescription }
            }
        } catch { store.error = error.localizedDescription }
    }
}
