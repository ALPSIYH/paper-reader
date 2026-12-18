import Foundation

// 不串流的模型功能与书库的工作（照 v2dev/paperlib_server.py、paperlib_build.py、pdf_summary.py）：
//   POST paperlib/translate                 划词翻译
//   POST paperlib/papers/{pid}/overview     给已有的摘要补一页概览（写进书库的 summary.json）
//   GET  docs/{id}/digest                   不在书库里的文档的摘要，另带在做的工作
//   POST docs/{id}/digest                   开始生成；POST docs/{id}/digest/cancel 取消
//   GET  paperlib/builds                    书库的工作清单
//   POST paperlib/builds                    开始一个或一批工作（extract、ocr、bilingual、summary、audio；only_missing 见 JobsBuilds.startRequest）
//   POST paperlib/builds/{jid}/cancel       取消
//   POST paperlib/asr                       语音输入（电脑版的界面没有用到）
// 逻辑在 JobsBuilds.swift（工作）、JobsSummary.swift（摘要的生成）、JobsLLM.swift（调用模型的唯一出口）。
public extension CoreRoutes {
    private static let reJobsDocID = DocsPy.Regex("^[di]_[0-9a-f]{12}\\z")
    private static let reJobID = DocsPy.Regex("^pb_[0-9a-f]{10}\\z")
    static let translateLimit = 6000
    static let translateSystem = "你是政治学与社会科学的学术翻译。把用户给的文字译成简体中文的学术书面语，忠实原文：不增、不减、不解释、不加评论；"
        + "数字、统计量、年份、引用括号（作者, 年份）照原样保留；原文是中文时改译成英文。只输出译文。"

    // send_json：JSON 回应一律带 Cache-Control: no-store 和 X-Content-Type-Options: nosniff
    private static func jobsJSON(_ status: Int, _ object: Any) -> BackendResponse {
        var r = BackendResponse.json(status, object)
        r.headers["cache-control"] = "no-store"; r.headers["x-content-type-options"] = "nosniff"
        r.headers["content-length"] = String(r.body.count)
        return r
    }
    // Python 在接口那一层对两种例外的回法：PaidCallBlocked → 403 paid_blocked；没接住的 → 500
    private static func jobsGuard<T>(_ body: () throws -> T) throws -> T {
        do { return try body() }
        catch let e as JobsPaidBlocked { throw ApiError(403, e.description, ["paid_blocked": true]) }
        catch let e as JobsPyError { throw ApiError(500, "服务器错误：" + e.message) }
    }
    // 要等模型回话的调用不占着并发的线程：挪到一般的线程上做，做完再回来
    private static func jobsOffload<T>(_ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { c in DispatchQueue.global().async { c.resume(with: Result { try jobsGuard(body) }) } }
    }
    private static func jobsDocID(_ args: [String: String]) throws -> String {
        guard let id = args["id"], reJobsDocID.match(id) != nil else { throw ApiError(404, "没有这个端点") }
        return id
    }
    private static func jobsPaperID(_ args: [String: String]) throws -> String {
        guard let pid = args["pid"], !pid.hasSuffix("\n"), PaperLib.idOK(pid) else { throw ApiError(404, "没有这个端点") }
        return pid
    }

    static func registerJobs(_ b: LocalBackend, _ app: CoreApp) {
        let builds = JobsBuilds.shared(app)

        // 划词翻译（用问 AI 的密钥；用量记进 DeepSeek 用量）
        b.register("POST", "paperlib/translate") { req, _ in
            let text = try CoreDocs.needStr("text", try req.docsJSON().get("text"), translateLimit)
            let (out, usage) = try await jobsOffload { try JobsLLM.chatOnce(app: app, messages: [("system", translateSystem), ("user", text)], maxTokens: 3000, what: "划词翻译", task: .translate) }
            return jobsJSON(200, ["text": out, "usage": ["in": usage.get("prompt_tokens").any, "out": usage.get("completion_tokens").any]] as [String: Any])
        }

        b.register("POST", "paperlib/papers/{pid}/overview") { _, args in
            let pid = try jobsPaperID(args)
            return jobsJSON(200, ["overview": try await jobsOffload { try builds.overview(pid) }.any])
        }

        b.register("GET", "docs/{id}/digest") { _, args in
            jobsJSON(200, try builds.docDigest(try jobsDocID(args)))
        }
        b.register("POST", "docs/{id}/digest") { _, args in
            let id = try jobsDocID(args)
            return jobsJSON(200, try jobsGuard { try builds.docDigestStart(id) })
        }
        b.register("POST", "docs/{id}/digest/cancel") { _, args in
            jobsJSON(200, try builds.docDigestCancel(try jobsDocID(args)))
        }

        b.register("GET", "paperlib/builds") { _, _ in jobsJSON(200, builds.payload()) }

        // {kind, paper_id} 或 {kind, paper_ids:[…]}（批量：能排的都排，排不了的列在 skipped）
        b.register("POST", "paperlib/builds") { req, _ in
            jobsJSON(202, try builds.startRequest(try req.docsJSON()))
        }

        // {paper_ids:[…]} → {ids:[…]}：其中有速读稿、还没有概览的
        b.register("POST", "paperlib/overview/missing") { req, _ in
            let ids = (try req.docsJSON().get("paper_ids").array ?? []).compactMap { $0.string }.prefix(2000)
            return jobsJSON(200, ["ids": builds.overviewMissing(Array(ids))])
        }

        b.register("POST", "paperlib/builds/{jid}/cancel") { _, args in
            guard let jid = args["jid"], reJobID.match(jid) != nil else { throw ApiError(404, "没有这个端点") }
            return jobsJSON(200, ["job": try builds.cancel(jid)])
        }

        // 本体是 16 kHz 单声道 WAV；回 {text, duration_ms}
        b.register("POST", "paperlib/asr") { req, _ in
            let wav = req.body
            return jobsJSON(200, try await jobsOffload { try builds.asr(wav) })
        }
    }
}
