import Foundation

// 按研究项目和按书浏览书库（A5、A6）。都是只读：项目、角色取自 library.db 的 projects、paper_projects 两张表。
extension PaperLib {
    // 研究项目的层级与角色（A5）。
    // 层级：项目的工作文件夹在 Research_Project 下面隔了一层的（…/Research_Project/甲/乙），乙归在「甲」这一组；其余不分组（组名是空的）。
    // 每个项目：name、description、count（现在书库里还在的篇数）、roles（这个项目里各篇的角色说明和篇数，多的在前；没写角色的不列）。
    func projectTree() -> [String: Any] {
        guard let conn = db() else { return ["groups": [Any](), "total": 0] }
        let known = Set(index().papers.map { $0.id })
        var info: [String: (desc: String, dir: String)] = [:]
        for r in (try? conn.all("SELECT project_name, description, workdir FROM projects")) ?? [] {
            if let n = r["project_name"]?.string { info[n] = (PLPy.strip(r["description"]?.string ?? ""), r["workdir"]?.string ?? "") }
        }
        var counts: [String: Int] = [:], roles: [String: [String: Int]] = [:]
        for r in (try? conn.all("SELECT paper_id, project_name, role FROM paper_projects")) ?? [] {
            guard let id = r["paper_id"]?.string, known.contains(id), let n = r["project_name"]?.string else { continue }
            counts[n, default: 0] += 1
            let role = PLPy.strip(r["role"]?.string ?? "")
            if !role.isEmpty { roles[n, default: [:]][role, default: 0] += 1 }
        }
        var groups: [String: [[String: Any]]] = [:]
        for n in Set(info.keys).union(counts.keys) {
            let rs = (roles[n] ?? [:]).sorted { $0.value != $1.value ? $0.value > $1.value : PLPy.less($0.key, $1.key) }.map { ["role": $0.key, "count": $0.value] as [String: Any] }
            groups[Self.projectGroup(info[n]?.dir ?? ""), default: []].append(
                ["name": n, "description": info[n]?.desc ?? "", "count": counts[n] ?? 0, "roles": rs])
        }
        func byCount(_ a: [String: Any], _ b: [String: Any]) -> Bool {
            let x = a["count"] as? Int ?? 0, y = b["count"] as? Int ?? 0
            return x != y ? x > y : PLPy.less(a["name"] as? String ?? "", b["name"] as? String ?? "")
        }
        // 有组名的组在前（按组名），不分组的排最后
        let out: [[String: Any]] = groups.keys.sorted { a, b in a.isEmpty != b.isEmpty ? !a.isEmpty : PLPy.less(a, b) }.map { g in
            let ps = groups[g]!.sorted(by: byCount)
            return ["name": g, "count": ps.reduce(0) { $0 + ($1["count"] as? Int ?? 0) }, "projects": ps]
        }
        return ["groups": out, "total": info.count]
    }
    static func projectGroup(_ workdir: String) -> String {
        let parts = workdir.split(separator: "/").map(String.init)
        guard let i = parts.lastIndex(of: "Research_Project"), parts.count - i == 3 else { return "" }
        return parts[i + 1]
    }
    // 某个项目里角色是这一句的那些篇
    func papers(project: String, role: String) -> Set<String> {
        guard let conn = db() else { return [] }
        let rows = (try? conn.all("SELECT paper_id, role FROM paper_projects WHERE project_name = ?", [project])) ?? []
        return Set(rows.filter { PLPy.strip($0["role"]?.string ?? "") == role }.compactMap { $0["paper_id"]?.string })
    }
    // 这一篇在各个项目里的角色（没写的不列）
    func roles(of id: String) -> [String: String] {
        guard let conn = db() else { return [:] }
        var out: [String: String] = [:]
        for r in (try? conn.all("SELECT project_name, role FROM paper_projects WHERE paper_id = ?", [id])) ?? [] {
            let role = PLPy.strip(r["role"]?.string ?? "")
            if let n = r["project_name"]?.string, !role.isEmpty { out[n] = role }
        }
        return out
    }

    // 书的索引（A6）：书库里的每本书（类型是书的，加上有章节条目指着它的），带库里有几章。按题名排。
    // 筛选里按书、按项目角色的两项（列表接口和集合的圈定条件都走这里）。回：有没有按书（没另指定排序时按书里的次序）
    func applyBrowse(_ parsed: PLJSON, to filters: inout PLFilters) throws -> Bool {
        func only(_ s: Set<String>) { filters.ids = filters.ids.map { $0.intersection(s) } ?? s }
        var byBook = false
        if case .str(let book)? = parsed.object?.map["book"], !book.isEmpty { only(bookIds(book)); byBook = true }
        if case .str(let role)? = parsed.object?.map["role"], !role.isEmpty {
            let ps = PaperLib.strList(parsed.object?.map["projects"] ?? .null)
            guard ps.count == 1 else { throw ApiError(400, "role 要和恰好一个 projects 一起用") }
            only(papers(project: ps[0], role: role))
        }
        return byBook
    }
    func books() -> [[String: Any]] {
        let idx = index()
        var n: [String: Int] = [:]
        for p in idx.papers where !p.parent.isEmpty { n[p.parent, default: 0] += 1 }
        let list = idx.papers.filter { $0.type == "book" || n[$0.id] != nil }
        return PLPy.sorted(list.map { (p: $0, low: PLPy.lower($0.title)) }) { a, b in PLPy.less(a.low, b.low) }.map { k in
            let p = k.p
            return ["id": p.id, "title": p.title, "title_zh": p.titleZh, "authors": p.authors, "year": p.year, "chapters": n[p.id] ?? 0, "has_pdf": p.hasPdf]
        }
    }
    // 一本书和它的各章的 id（书在前）
    func bookIds(_ bookId: String) -> Set<String> { Set([bookId] + chapters(of: bookId).map { $0.id }) }
}
