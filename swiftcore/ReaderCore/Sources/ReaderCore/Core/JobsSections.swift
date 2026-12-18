import Foundation

// 标出实证章节里问模型的那一支：照 tts_server.py 的 classify_sections（非替身）和 pdf_import.DeepSeek.json。
// POST docs/{id}/sections 在文档那一组（RoutesDocs.swift），那里已经有这一支，但送出去的内容和 Python 不是逐字节相同
// （用系统的 JSON 写法：键的顺序不定、斜线写成 \/、非 ASCII 的字不写成 \uXXXX）。这里是逐字节相同的写法：
//   JobsSections.deepSeekJSON   和 CoreDocs.deepSeekJSON 同一个样子，可以直接换上去（RoutesDocs.swift 里改一个名字）
//   JobsSections.classify       整支（守门、组请求、取结果、父章节带子章节、记用量），检查程序用它对 Python
enum JobsSections {
    static func deepSeekJSON(key: String, system: String, user: String, maxTokens: Int) async throws -> (PJ, (inTokens: Int, hit: Int, out: Int)) {
        do { let r = try JobsLLM.importJSON(key: key, system: system, user: user, maxTokens: maxTokens); return (r.value, r.usage) }
        catch let e as JobsPyError { throw docsServerError(e.message) }
    }
    // 章节标注用：走「章节标注」登记的那一家
    static func json(app: CoreApp, system: String, user: String, maxTokens: Int) throws -> (PJ, (inTokens: Int, hit: Int, out: Int), String) {
        do { let r = try JobsLLM.sectionsJSON(app: app, system: system, user: user, maxTokens: maxTokens); return (r.value, r.usage, r.by) }
        catch let e as JobsPyError { throw docsServerError(e.message) }
    }

    static func userContent(title: String?, _ headings: [CoreDocs.Heading]) -> String {
        JobsPy.dumps(.obj([("title", title.map { .str($0) } ?? .null),
                           ("headings", .arr(headings.enumerated().map { i, x in .obj([("i", .int(i)), ("level", x.level), ("text", .str(x.text)), ("start", .str(x.start))]) }))]), ensureASCII: false)
    }
    // 回 (实证章节的标题文字, "deepseek")
    static func classify(app: CoreApp, title: String?, _ headings: [CoreDocs.Heading]) throws -> ([String], String) {
        if !JobsLLM.paidAllowed(app) { throw ApiError(403, JobsPaidBlocked.message) }
        let key = JobsLLM.keyProvider()
        if key.isEmpty { throw ApiError(400, "没有 DeepSeek 密钥：请先到 设置 › 密钥与用量 设置") }
        let res: PJ, usage: (inTokens: Int, hit: Int, out: Int)
        do { (res, usage) = try JobsLLM.importJSON(key: key, system: CoreDocs.sectionsSystem, user: userContent(title: title, headings), maxTokens: 2000) }
        catch let e as JobsPyError { throw docsServerError(e.message) }
        guard case .obj = res else { throw docsServerError("'\(res.typeName)' object has no attribute 'get'") }
        var idx: Set<Int> = []
        let emp = res.get("empirical")
        if case .arr(let a) = emp {
            for v in a {
                switch v {
                case .int(let i) where i >= 0 && i < headings.count: idx.insert(i)
                case .bool(let b) where (b ? 1 : 0) < headings.count: idx.insert(b ? 1 : 0)
                default: break
                }
            }
        } else if emp.truthy {
            // 字典和文字在 Python 里也能逐个取（取到的是键、单个字），都不是合格的序号；数字之类不能逐个取
            switch emp { case .obj, .str: break; default: throw docsServerError("'\(emp.typeName)' object is not iterable") }
        }
        var out: [String] = [], parent: Int?
        for (i, x) in headings.enumerated() {                 // 父章节是实证的，子章节一并算
            if let p = parent, x.levelNumber > p { out.append(x.text); continue }
            parent = nil
            if idx.contains(i) { out.append(x.text); parent = x.levelNumber }
        }
        JobsLLM.usageAdd(app, "ds_in", usage.inTokens); JobsLLM.usageAdd(app, "ds_hit", usage.hit); JobsLLM.usageAdd(app, "ds_out", usage.out)
        return (out, "deepseek")
    }
}
