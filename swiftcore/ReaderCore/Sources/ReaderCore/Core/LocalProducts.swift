import Foundation

// 外部书库只提供原始资料。按书库和文献隔离新版产物，换书库、断开或
// 重建索引都不会把本地改动写回原目录。未生成的产物继续读原来的。
struct LocalProducts: Sendable {
    let data: URL
    let root: URL
    init(data: URL, library: String) {
        self.data = data.standardizedFileURL.resolvingSymlinksInPath()
        root = self.data.appendingPathComponent("article-products").appendingPathComponent(DocsPy.sha1Hex(library))
    }

    private func checked(_ id: String, create: Bool) throws -> String? {
        guard PaperLib.idOK(id), !id.contains(".."), !id.contains("\n") else { throw ApiError(400, "书库编号不正确") }
        let fm = FileManager.default
        for dir in [root.deletingLastPathComponent(), root, root.appendingPathComponent(id)] {
            if create && !fm.fileExists(atPath: dir.path) {
                do { try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
                catch { if !fm.fileExists(atPath: dir.path) { throw error } }
            }
            guard let item = DocsPy.lst(dir.path) else {
                if create { throw ApiError(500, "无法创建本机阅读稿目录") }
                return nil
            }
            guard item.isDir, dir.resolvingSymlinksInPath().path == dir.path else {
                throw ApiError(403, "本机阅读稿目录存在链接，已停止写入。")
            }
        }
        return root.appendingPathComponent(id).path
    }
    func existing(_ id: String) -> String? {
        guard PLFile.isDir(root.path) else { return nil }
        return try? checked(id, create: false)
    }
    func prepare(_ id: String) throws -> String {
        guard let dir = try checked(id, create: true) else { throw ApiError(500, "无法创建本机阅读稿目录") }
        return dir
    }
}

extension PaperLib {
    func writeDir(_ id: String) throws -> String {
        let source = try paperDir(id)
        guard let products else { return source }
        return try products.prepare(id)
    }
    func compatibleProduct(_ path: String, id: String) -> Bool {
        let pdf = (try? pdfPath(id)).map { URL(fileURLWithPath: $0) }
        return ReaderSharedMedia.canDisplay(URL(fileURLWithPath: path), paper: id, pdf: pdf)
    }
    func summaryPath(_ id: String) throws -> String {
        let source = try paperDir(id)
        if let local = products?.existing(id), PLFile.isFile(local + "/summary.json"),
           compatibleProduct(local + "/summary.json", id: id) { return local + "/summary.json" }
        return source + "/summary.json"
    }
    func localNames(_ id: String) -> Set<String> {
        guard let local = products?.existing(id) else { return [] }
        let names = PLFile.names(local) ?? []
        guard names.contains(where: { $0.hasPrefix(".reader-") || $0.hasSuffix(".review.json") }) else { return names }
        return names.filter { name in
            if name == "summary.json" || (name.hasPrefix("bilingual") && name.hasSuffix(".md")) {
                return compatibleProduct(local + "/" + name, id: id)
            }
            return true
        }
    }
    func localTitle(_ id: String) -> String {
        guard let local = products?.existing(id) else { return "" }
        return PLPy.strip(PLFile.textReplace(local + "/title-zh.txt") ?? "")
    }
}

// 在文档锁内执行。数据库（包括批注重新定位）不能提交时，恢复原文。
// 不用数据库中的旧缓存替代实物文件，避免重做时丢失手工修订。
enum DraftReplacement {
    static func keepCurrent(previous: String?, proposed: String, force: Bool, contents: String?, recordedHash: String?) -> Bool {
        guard previous == "bilingual", let contents, !contents.isEmpty else { return false }
        if proposed != "bilingual" { return true }
        return !force && recordedHash.map { DocsPy.contentHash(contents) != $0 } == true
    }
    static func commit(path: String, previous: String?, text: String, database: () throws -> Void) throws {
        let file = URL(fileURLWithPath: path)
        let current = DocsPy.lst(path)
        if let current {
            guard current.isFile, let previous, try Data(contentsOf: file) == Data(previous.utf8) else {
                throw ApiError(409, "本机阅读稿已改变或无法读取，保留原稿。请重新打开后再试。")
            }
            if previous.utf8.elementsEqual(text.utf8) { try database(); return }
            let backup = path + ".reader-backup-" + String(Int(Date().timeIntervalSince1970 * 1000))
            try Data(previous.utf8).write(to: URL(fileURLWithPath: backup), options: .withoutOverwriting)
        } else if previous != nil {
            throw ApiError(409, "原稿已移动，已停止替换。")
        }
        let replacement = Data(text.utf8)
        try replacement.write(to: file, options: .atomic)
        do { try database() }
        catch {
            guard (try? Data(contentsOf: file)) == replacement else { throw ApiError(409, "阅读稿在保存时被其他程序改动。请检查原稿备份。") }
            if let previous { try Data(previous.utf8).write(to: file, options: .atomic) }
            else { try FileManager.default.removeItem(at: file) }
            throw error
        }
    }
}
