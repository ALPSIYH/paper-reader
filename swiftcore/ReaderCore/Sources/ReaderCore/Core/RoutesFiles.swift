import Foundation

// 打开书库的文献、PDF 原文、PDF 批注、改阅读稿的一段、阅读稿里的图。逻辑在 FilesCore.swift（CoreFiles）、FilesReading.swift。
//   POST paperlib/papers/{pid}/open          书库的一篇 → 阅读器的文档（已经开过就是原来那篇）。{force, raw}
//   GET  paperlib/papers/{pid}/pdf           PDF 原文（支持 Range）
//   GET  docs/{id}/pdf                       这篇文档的 PDF：书库的文献回书库的 PDF，「加入 PDF」转换的回原 PDF
//   GET／PUT paperlib/papers/{pid}/annotations、docs/{id}/annotations     PDF 上的高亮，整份读写（写入前去重，D68）
//   POST docs/{id}/paragraph                 改阅读稿里的一段（先备份；开发实例只改自己数据目录里的文件）
//   GET  docs/{id}/asset?p=                  阅读稿里的图
// 给系统控件直接读的文件地址：CoreFiles.resourceURL（已用 registerResource 登记），认 pdf 两条和 asset。
public extension CoreRoutes {
    static func registerFiles(_ b: LocalBackend, _ app: CoreApp) {
        let files = CoreFiles.shared(app)
        let docs = files.docs
        // 路径参数不合格式时 Python 的路由对不上：404「没有这个端点」
        @Sendable func paperId(_ args: [String: String]) throws -> String {
            guard let pid = args["pid"], CoreFiles.paperIdOK(pid) else { throw ApiError(404, "没有这个端点") }
            return pid
        }
        @Sendable func docId(_ args: [String: String]) throws -> String {
            guard let id = args["id"], CoreFiles.docIdOK(id) else { throw ApiError(404, "没有这个端点") }
            return id
        }

        b.register("POST", "paperlib/papers/{pid}/open") { req, args in
            let pid = try paperId(args)
            let body = try req.docsJSON()
            let rawIn = body.get("raw")
            return try docs.sync {
                let (row, info) = try files.ensure(pid, force: body.get("force").isTrue, raw: { if case .bool(let v) = rawIn { return v }; return nil }())
                guard let row else { throw docsServerError("'NoneType' object is not subscriptable") }
                return CoreFiles.json(200, ["doc": try docs.view(row), "paper": try files.pd.paperView(pid), "text": info] as [String: Any])
            }
        }

        b.register("GET", "paperlib/papers/{pid}/pdf") { req, args in
            let pid = try paperId(args)
            let file = req.query["file"]
            return try CoreFiles.sendFile(try docs.sync { try files.paperPDF(pid, file: file) }, "application/pdf", cache: "private, max-age=300", req)
        }

        // 这篇有哪几份 PDF（R4）
        b.register("GET", "paperlib/papers/{pid}/pdfs") { _, args in
            let pid = try paperId(args)
            return CoreFiles.json(200, ["paper_id": pid, "items": try files.lib.pdfVersions(pid)] as [String: Any])
        }

        b.register("GET", "docs/{id}/pdf") { req, args in
            let id = try docId(args)
            return try CoreFiles.sendFile(try docs.sync { try files.docPDF(id) }, "application/pdf", cache: "private, max-age=300", req)
        }

        b.register("GET", "paperlib/papers/{pid}/annotations") { req, args in
            let pid = try paperId(args)
            return CoreFiles.json(200, PJ.obj(try docs.sync { try files.annotations(pid, revision: req.query["revision"] == "1") }))
        }
        b.register("PUT", "paperlib/papers/{pid}/annotations") { req, args in
            let pid = try paperId(args)
            let body = try req.docsJSON()
            return CoreFiles.json(200, try docs.sync { try files.saveAnnotations(pid, body.get("highlights"), base: body.get("base"), revision: body.get("revision").string) })
        }
        b.register("GET", "docs/{id}/annotations") { req, args in
            let id = try docId(args)
            return CoreFiles.json(200, try docs.sync { _ = try docs.require(id); return try files.docAnnotations(id, revision: req.query["revision"] == "1") })
        }
        b.register("PUT", "docs/{id}/annotations") { req, args in
            let id = try docId(args)
            return CoreFiles.json(200, try docs.sync {
                _ = try docs.require(id)
                let body = try req.docsJSON()
                return try files.saveDocAnnotations(id, body.get("highlights"), base: body.get("base"), revision: body.get("revision").string)
            })
        }

        b.register("POST", "docs/{id}/paragraph") { req, args in
            let id = try docId(args)
            let body = try req.docsJSON()
            return CoreFiles.json(200, try docs.sync { try files.editParagraph(id, body) })
        }

        b.register("GET", "docs/{id}/asset") { req, args in
            let id = try docId(args)
            let (path, ctype) = try docs.sync { try files.asset(id, req.query["p"]) }
            return try CoreFiles.sendFile(path, ctype, cache: "private, max-age=300", req)
        }

        b.registerResource { path, query in files.resourceURL(path, query: query) }
    }
}
