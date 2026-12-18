import Foundation
import ReaderSync

// 两端同步的接口（条文 7.9）。回应的写法见 README 的同步一节，界面照它做。
//   GET  sync/status     状态。没开启过的库回 state "off"，此外不碰数据库
//   POST sync/enable     {folder?}：开启、继续没做完的开启、移除之后或库搬了地方之后再开启。在后台做，回 202 与状态
//   POST sync/pause      {paused?: true}：暂停；paused 为 false 是继续（在后台做，回 202）
//   POST sync/remove     移除这台电脑
//   POST sync/now        立即读一轮（应用回到前台、电脑睡醒、用户点「立即同步」）
//   POST sync/flush      立即写出（换文献、暂停朗读、应用失去焦点、睡眠前）
//   POST sync/recheck    {use?: local|merged}：重新核对；核对停下之后 use 选以本机为准或以合并结果为准
//   GET  sync/lost、POST sync/lost {c,k,f,t,d}    被取代或随删除不见的文字；用其中一段覆盖现在的版本
//   GET  sync/held、POST sync/held {c,k,f}        写不出去的登记项；采用另一端的版本
// 没有开启时，除开启以外的写操作回 409。
public extension CoreRoutes {
    static func registerSync(_ b: LocalBackend, _ app: CoreApp) {
        @Sendable func status(_ code: Int = 200) throws -> BackendResponse {
            var r = BackendResponse.json(code, try CoreSync.status(app))
            r.headers["cache-control"] = "no-store"
            return r
        }
        /// 开着的（状态是 on），否则照状态回明确的错误
        @Sendable func on() throws -> CoreSync {
            guard let s = app.sync, let st = try s.state() else { throw ApiError(409, "同步没有开启") }
            try SyncReport.shared(app).idle()
            switch st {
            case .on: return s
            case .paused: throw ApiError(409, "同步已暂停")
            case .removed: throw ApiError(409, "这台电脑已经移除同步")
            case .moved: throw ApiError(409, "这个库是从别处复制来的或搬了地方，同步已经停下，要重新开启")
            case .enabling: throw ApiError(409, "开启还没有做完")
            }
        }
        @Sendable func asking(_ s: CoreSync) throws -> Bool { try SyncTables.ctl(s.db, "recheck") == "ask" }
        @Sendable func key(_ o: [String: Any]) throws -> SyncKey {
            guard let c = o["c"] as? String, let k = o["k"] as? String, let f = o["f"] as? String, !c.isEmpty, !k.isEmpty, !f.isEmpty else { throw ApiError(400, "缺少要处理的同步记录，请刷新后再试") }
            return SyncKey(c, k, f)
        }

        b.register("GET", "sync/status") { _, _ in try status() }

        if PreviewServices.nextBundle {
            // 自检只处理固定的合成记录，不使用 app、同步选项或调用方提供的路径。
            b.register("POST", "sync/check-icloud") { req, _ in
                guard try req.jsonObject().isEmpty else { throw ApiError(400, "文件检查不接受自选资料或目录。") }
                do {
                    try await Task.detached(priority: .utility) { try SyncProbe.run() }.value
                    return .json(200, ["ok": true])
                } catch let e as ApiError { throw e }
                catch { throw ApiError(409, SyncReport.failureText(error)) }
            }
            b.register("POST", "sync/destination") { req, _ in
                let body = try req.jsonObject()
                guard let path = body["folder"] as? String, path.hasPrefix("/") else { throw ApiError(400, "请选择同步文件夹。") }
                do {
                    let parent = URL(fileURLWithPath: path, isDirectory: true)
                    let target = try NextSyncDestination.inspect(NextSyncDestination.child(of: parent), allowNew: true)
                    return .json(200, ["parent": path, "folder": target.folder.path, "identity": target.token ?? "new", "cloud": target.cloud])
                } catch let e as CoreSync.Refused { throw ApiError(403, e.why) }
                catch { throw ApiError(409, SyncReport.failureText(error)) }
            }
        }

        b.register("POST", "sync/products") { req, _ in
            let body = try req.jsonObject()
            guard PreviewServices.nextBundle, let enabled = body["enabled"] as? Bool, let s = app.sync else {
                throw ApiError(409, "请先开启阅读数据同步。")
            }
            try SyncReport.shared(app).idle()
            try s.db.tx {
                if enabled {
                    guard try s.state() == .on, !(try asking(s)), let folder = try SyncTables.ctl(s.db, "folder"),
                          body["folder"] as? String == folder, s.files.lib.products != nil else {
                        throw ApiError(409, "请先确认个人同步目录与共享书库。")
                    }
                    do { try NextSyncDestination.verify(URL(fileURLWithPath: folder), db: s.db) }
                    catch { throw ApiError(409, SyncReport.failureText(error)) }
                }
                try SyncTables.setCtl(s.db, "products_enabled", enabled ? "1" : nil)
            }
            if enabled { app.sharedMedia.schedule(app) } else { app.sharedMedia.cancel() }
            return try status()
        }
        b.register("POST", "sync/audio") { req, _ in
            let body = try req.jsonObject()
            guard let flag = body["enabled"] as? Bool, let s = app.sync else { throw ApiError(409, "请先检查同步状态，再设置共享语音。") }
            try SyncReport.shared(app).idle()
            try s.db.tx {
                let state = try s.state()
                guard state == .on || (!flag && state == .paused) else { throw ApiError(409, "请先恢复同步，再开启语音共享。") }
                if flag {
                    guard !(try asking(s)), let folder = try SyncTables.ctl(s.db, "folder"),
                          (body["folder"] as? String ?? folder) == folder else { throw ApiError(409, "请先确认当前同步目录，再开启语音共享。") }
                    if PreviewServices.nextBundle {
                        guard body["folder"] as? String == folder else { throw ApiError(409, "请确认共享语音的目标文件夹。") }
                        do { try NextSyncDestination.verify(URL(fileURLWithPath: folder), db: s.db) }
                        catch { throw ApiError(409, SyncReport.failureText(error)) }
                    } else if PreviewServices.previewBundle { try PreviewSync.check(URL(fileURLWithPath:folder, isDirectory:true)) }
                }
                try SyncTables.setCtl(s.db, "audio_enabled", flag ? "1" : nil)
            }
            if flag { app.sharedAudio.backfill(app) } else { app.sharedAudio.cancel() }
            return try status()
        }

        b.register("POST", "sync/enable") { req, _ in
            let body = try req.jsonObject(), st = try app.sync?.state(), report = SyncReport.shared(app)
            if st == .on { throw ApiError(409, "同步已经开着") }
            if st == .paused { throw ApiError(409, "同步已暂停，请先在设置中恢复同步") }
            let folder: URL
            if let f = body["folder"] {
                guard let p = (f as? String).map(DocsPy.expandUser), p.hasPrefix("/") else { throw ApiError(400, "请选择有效的同步文件夹") }
                let choice = URL(fileURLWithPath: p).standardizedFileURL
                if PreviewServices.nextBundle { folder = NextSyncDestination.child(of: choice) }
                else { folder = PreviewServices.previewBundle ? PreviewSync.child(of: choice) : choice }
            } else if st == .enabling, let p = try app.sync.flatMap({ try SyncTables.ctl($0.db, "folder") }) {
                folder = URL(fileURLWithPath: p)
            } else if let d = CoreSync.defaultFolder(app) {
                folder = d
            } else { throw ApiError(400, PreviewServices.nextBundle ? "请先选择同步文件夹。" : "请为测试副本选择 iCloud 以外的文件夹") }
            let confirmation = body["confirm_folder"] as? String, expected = body["identity"] as? String
            do {
                try CoreSync.allowed(app, folder, confirmation: confirmation, expected: expected)
                if st == nil { try CoreSync.check(app) }
            } catch let r as CoreSync.Refused { throw ApiError(403, r.why, r.missing.isEmpty ? [:] : ["missing": r.missing]) }
            try report.begin(.enable) { try CoreSync.enable(app, folder: folder, confirmation: confirmation, expected: expected) { s, n in report.progress(s, n) } }
            return try status(202)
        }

        b.register("POST", "sync/pause") { req, _ in
            let v = try req.jsonObject()["paused"] ?? true
            guard JSONKind.isBool(v), let paused = v as? Bool else { throw ApiError(400, "无法更改暂停状态，请刷新后重试") }
            guard let s = app.sync, let st = try s.state() else { throw ApiError(409, "同步没有开启") }
            let report = SyncReport.shared(app)
            try report.idle()
            switch (paused, st) {
            case (true, .on): try s.pause()
            case (true, .paused), (false, .on): break
            case (false, .paused):
                try report.begin(.resume) { try s.resume() }
                return try status(202)
            default: _ = try on()          // 其余状态照它回错误
            }
            return try status()
        }

        b.register("POST", "sync/remove") { _, _ in
            guard let s = app.sync, let st = try s.state() else { throw ApiError(409, "同步没有开启") }
            try SyncReport.shared(app).idle()
            // 开启做到一半的不能移除：移除之后再开启不走首次开启，没做完的几步就没人做了
            if st == .enabling { throw ApiError(409, "开启还没有做完，不能移除；再开启一次会把它做完") }
            try s.remove()
            return try status()
        }

        b.register("POST", "sync/now") { _, _ in
            let s = try on()
            if try asking(s) { throw ApiError(409, "全量核对停下了，在选以本机为准还是以合并结果为准之前不读入") }
            s.readSoon()
            return try status(202)
        }
        b.register("POST", "sync/flush") { _, _ in
            let s = try on()
            if try asking(s) { throw ApiError(409, "全量核对停下了，在选以本机为准还是以合并结果为准之前不写出") }
            s.flushSoon()
            return try status(202)
        }

        b.register("POST", "sync/recheck") { req, _ in
            let s = try on(), use = try req.jsonObject()["use"]
            if let use {
                guard let u = use as? String, u == "local" || u == "merged" else { throw ApiError(400, "请选择保留本机内容或合并结果") }
                guard try asking(s) else { throw ApiError(409, "当前没有需要确认的核对结果") }
                s.resolveSoon(local: u == "local")
            } else {
                if try asking(s) { throw ApiError(409, "上次核对停下了，要先选以本机为准还是以合并结果为准") }
                try s.recheckSoon()
            }
            return try status(202)
        }

        b.register("GET", "sync/lost") { _, _ in .json(200, ["items": try app.sync?.lostItems() ?? []]) }
        b.register("POST", "sync/lost") { req, _ in
            let s = try on(), o = try req.jsonObject()
            guard let t = JSONKind.int(o["t"]), let d = o["d"] as? String else { throw ApiError(400, "未能定位要恢复的版本，请刷新记录后重试") }
            return .json(200, try s.restoreLost(try key(o), t: Int64(t), d: d))
        }
        b.register("GET", "sync/held") { _, _ in .json(200, ["items": try app.sync?.heldItems() ?? []]) }
        b.register("POST", "sync/held") { req, _ in
            let s = try on()
            try s.useOther(try key(try req.jsonObject()))
            return try status()
        }
    }
}
