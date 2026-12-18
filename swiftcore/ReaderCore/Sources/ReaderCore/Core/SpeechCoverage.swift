import Foundation

// 音频进度（tts_server.py 的 class Coverage）。定义：已备好的加权字数 ÷ 这篇的总加权字数；已备好＝有目前配方的音频、长度正常。
// 长度异常的文件不算已备好（suspect），其余没有音频的算进 missing。分钟数＝已存音频的实际长度＋缺少部分依说话速度估计。
extension CoreSpeech {
    typealias Evaluated = [(w: Double, r: SpeechResolution)]

    // Coverage._voice：要算的声音与来源。没指定声音＝这篇的声音；没指定来源＝这篇的来源（兼容的话），否则那个声音的默认来源
    func coverageVoice(_ doc: Row, _ voiceIn: PJ, _ sourceIn: PJ) throws -> (voice: String, family: String, vname: String, source: String) {
        let v: PJ = voiceIn.truthy ? voiceIn : (doc.str("voice").map { .str($0) } ?? .null)
        if v.unhashable { throw docsServerError("unhashable type: '\(v.typeName)'") }           // Python：voice not in VOICE_IDS（frozenset）
        guard let voice = v.string, let family = voiceFamily(voice) else { throw ApiError(400, "不认得的声音：\(v.pyStr)") }
        let srcs = familySources(family)
        var s = sourceIn
        if !s.truthy {
            let ds = doc.str("source")
            s = .str(ds.flatMap { d in srcs.contains { DocsPy.same($0, d) } ? d : nil } ?? defaultSource(voice, preferred: ds))
        }
        guard let source = s.string, srcs.contains(where: { DocsPy.same($0, source) }) else { throw ApiError(400, "声音和来源不兼容：\(voice) · \(s.pyStr)") }
        return (voice, family, DocsPy.partition(voice, ":").2, source)
    }

    // Coverage._evaluate：每一段的加权字数与 resolve 的结果
    func coverageEvaluate(_ segs: SpeechSegments, _ family: String, _ vname: String, _ source: String) throws -> Evaluated {
        if segs.isEmpty { return [] }
        let cur = try currentRecipe(family, vname, source)
        return (0..<segs.count).map { (segs.weights[$0], resolve(segs.texts[$0], family, vname, source, recipe: cur, hash: segs.hashes[$0])) }
    }
    // Coverage._rate：说话速度（每秒音频的加权字数）。这篇已有 20 段以上的音频就用这篇的实测，否则用全部缓存的实测，再不然用默认值
    func coverageRate(_ ev: Evaluated, _ family: String) -> Double {
        let done = ev.filter { $0.r.usable && ($0.r.seconds ?? 0) != 0 }
        let w = SpeechPy.sum(done.map { $0.w }), s = SpeechPy.sum(done.map { $0.r.seconds ?? 0 })
        if done.count >= 20 && s > 0 && w > 0 { return w / s }
        if let r = isync({ rate[family] }), r != 0 { return r }
        return CoreSpeech.speechRate[family] ?? 1
    }

    // Coverage._summary
    func coverageSummary(_ doc: Row, _ voice: String, _ family: String, _ vname: String, _ source: String,
                         version: String, registeredAt: Any, stale: Bool, _ segs: SpeechSegments, brief: Bool = false) throws -> (out: [String: Any], ev: Evaluated) {
        let ev = try coverageEvaluate(segs, family, vname, source)
        let total = SpeechPy.sum(ev.map { $0.w })
        var missing = 0.0, ready = 0.0, secs = 0.0, suspect = 0.0, est = 0.0
        let rate = coverageRate(ev, family)
        func seconds(_ e: (w: Double, r: SpeechResolution)) -> Double { if let s = e.r.seconds, s != 0 { return s }; return e.w / rate }
        for e in ev {
            if e.r.suspect { suspect += e.w }              // 长度异常的文件（D17）：不算已备好
            else if !e.r.usable { missing += e.w }         // 没有目前设置的音频：需要时重做
            if e.r.usable { ready += e.w; secs += seconds(e) } else { est += e.w / rate }
        }
        func pct(_ x: Double) -> Double { total != 0 ? SpeechPy.round(100 * x / total, 2) : 0.0 }
        let (start, posB) = try docs.coverageStart(doc, segs.dicts)
        var run = 0.0, until: Int?
        var k = start
        while k >= 0, k < ev.count {
            if !ev[k].r.usable { break }
            run += seconds(ev[k]); until = k
            k += 1
        }
        let labels = scriptLabels(doc)
        var untilSec: Any = NSNull()
        if let u = until, let b = segs.blocks[u], b >= 0, b < labels.count, let l = labels[b] { untilSec = l }
        var out: [String: Any] = [
            "doc_id": doc.str("id") ?? "", "voice": voice, "family": family, "source": source, "script_version": version,
            "script": ["registered": true, "stale": stale, "segments": segs.count, "registered_at": registeredAt] as [String: Any],
            "ready_pct": pct(ready), "missing_pct": pct(missing), "suspect_pct": pct(suspect), "suspect_segments": ev.filter { $0.r.suspect }.count,
            "minutes_ready": SpeechPy.round(secs / 60, 1), "minutes_total": SpeechPy.round((secs + est) / 60, 1),
            "horizon": ["from": start, "position_b": posB as Any? ?? NSNull(), "until": until as Any? ?? NSNull(), "until_sec": untilSec, "minutes": SpeechPy.round(run / 60, 1)] as [String: Any],
            "weight": ["total": SpeechPy.round(total, 4), "ready": SpeechPy.round(ready, 4), "missing": SpeechPy.round(missing, 4), "suspect": SpeechPy.round(suspect, 4)] as [String: Any],
        ]
        if !brief { out["bitmap"] = String(ev.map { $0.r.usable ? "1" as Character : "0" }) }
        return (out, ev)
    }

    // Coverage.compute：GET /coverage 的一篇
    func coverageCompute(_ docId: String, voice: PJ = .null, source: PJ = .null, brief: Bool = false) throws -> [String: Any] {
        try indexFresh()
        let doc = try docs.refresh(try docs.require(docId))
        let (voice, family, vname, source) = try coverageVoice(doc, voice, source)
        guard let rec = try scriptActive(doc, family) else {
            var out: [String: Any] = ["doc_id": doc.str("id") ?? "", "voice": voice, "family": family, "source": source, "script_version": try activeVersion(doc),
                                      "script": ["registered": false, "stale": false, "segments": 0] as [String: Any], "ready_pct": NSNull(), "missing_pct": NSNull(),
                                      "minutes_ready": NSNull(), "minutes_total": NSNull(), "horizon": NSNull(), "weight": NSNull()]
            if !brief { out["bitmap"] = "" }
            return out
        }
        return try coverageSummary(doc, voice, family, vname, source, version: rec.scriptVersion, registeredAt: rec.registeredAt, stale: rec.stale, rec.segs, brief: brief).out
    }

    // Coverage.segments：GET /docs/{id}/segments。from 原样回在回应里（fromShown），实际从 max(0, from) 起取 n 段
    func coverageSegments(_ docId: String, voice: PJ = .null, source: PJ = .null, from frm: Int = 0, fromShown: Any? = nil, n: Int = 20) throws -> [String: Any] {
        try indexFresh()
        let doc = try docs.refresh(try docs.require(docId))
        let (voice, family, vname, source) = try coverageVoice(doc, voice, source)
        guard let rec = try scriptActive(doc, family) else {
            throw ApiError(404, "这篇还在准备，稍后再试", ["doc_id": doc.str("id") ?? "", "family": family, "script_version": try activeVersion(doc)])
        }
        let segs = rec.segs
        let labels = scriptLabels(doc)
        var out: [[String: Any]] = []
        let lo = max(0, frm)
        let hi = min(segs.count, lo > Int.max - n ? Int.max : lo + n)
        var k = lo
        while k < hi {
            let r = try playable(segs.texts[k], family, vname, source)
            var item = r.view
            item["n"] = k; item["text"] = segs.texts[k]; item["i"] = segs.raw[k].get("i").any; item["b"] = segs.raw[k].get("b").any
            var sec: Any = NSNull()
            if let b = segs.blocks[k], b >= 0, b < labels.count, let l = labels[b] { sec = l }
            item["sec"] = sec
            item["url"] = r.name.map { "/cache/\($0)" as Any } ?? NSNull()
            if let name = r.name, r.usable { item["offsets"] = try offsets(name, segs.sentences(k)) } else { item["offsets"] = NSNull() }
            out.append(item)
            k += 1
        }
        return ["doc_id": doc.str("id") ?? "", "voice": voice, "family": family, "source": source, "script_version": rec.scriptVersion,
                "stale": rec.stale, "total": segs.count, "from": fromShown ?? frm, "segments": out]
    }

    // Coverage.preview：影响预告（§4.4、§4.8）。换声音、改朗读规则、改朗读语言之前，算出可沿用多少、要重做多少
    func coveragePreview(_ body: PJ) throws -> [String: Any] {
        guard case .arr(let items) = body.get("items"), !items.isEmpty, items.count <= 500 else { throw ApiError(400, "items 必须是 1–500 项的清单") }
        try indexFresh()
        var out: [[String: Any]] = [], byChannel: [String: [String: Any]] = [:]
        for it in items {
            guard case .obj = it else { throw ApiError(400, "items 的每一项必须是对象") }
            let idV = it.get("doc_id")
            guard let idText = idV.string, let found = try docs.get(idText) else { throw ApiError(404, "找不到这篇文档", ["doc_id": idV.any]) }
            let doc = try docs.refresh(found)
            let id = doc.str("id") ?? idText
            let (voice, family, vname, source) = try coverageVoice(doc, it.get("voice"), it.get("source"))
            let curRec = try scriptActive(doc, family)
            var current: [String: Any]?
            if let c = curRec {
                let s = try coverageSummary(doc, voice, family, vname, source, version: c.scriptVersion, registeredAt: c.registeredAt, stale: c.stale, c.segs, brief: true).out
                current = [:]
                for k in ["script_version", "ready_pct", "minutes_ready", "minutes_total"] { current![k] = s[k] }
            }
            // 要比的那一份：带了 script 就用它（不检查是不是作用中的版本），否则是现在登记的那一份
            var new: (version: String, registeredAt: Any, stale: Bool, segs: SpeechSegments)?
            let sc = it.get("script")
            if !sc.isNull {
                guard case .obj(var o) = sc else { throw ApiError(400, "script 必须是对象") }
                SpeechPy.put(&o, "doc_id", .str(id)); SpeechPy.put(&o, "family", .str(family))
                let p = try scriptPrepare(.obj(o))
                new = (p.version, NSNull(), false, try SpeechSegments(p.segments))
            } else if let c = curRec {
                new = (c.scriptVersion, c.registeredAt, c.stale, c.segs)
            }
            let channel = CoreSpeech.channelOf(family, source)
            var res: [String: Any] = ["doc_id": id, "title": CoreDocs.orNull(doc, "title"), "voice": voice, "family": family, "source": source,
                                      "channel": channel, "cloud": family == "plus", "current": current as Any? ?? NSNull()]
            guard let new else {
                res["new"] = NSNull(); res["registered"] = false
                out.append(res)
                continue
            }
            let (s, ev) = try coverageSummary(doc, voice, family, vname, source, version: new.version, registeredAt: new.registeredAt, stale: new.stale, new.segs, brief: true)
            let rate = coverageRate(ev, family)
            let start = try docs.coverageStart(doc, new.segs.dicts).k
            let speed = throughputSpeed(channel)           // 每秒墙钟时间合成几秒音频（各通道实测的 EMA）
            func acc(_ ks: [Int]) -> [String: Any] {
                let ks = ks.filter { !ev[$0].r.usable }
                let w = SpeechPy.sum(ks.map { ev[$0].w })
                let audio = w / rate
                return ["segments": ks.count, "chars": ks.reduce(0) { $0 + DocsPy.len(new.segs.texts[$1]) }, "weight": SpeechPy.round(w, 2),
                        "audio_minutes": SpeechPy.round(audio / 60, 1), "synth_minutes": SpeechPy.round(audio / speed / 60, 1)]
            }
            let from = max(0, min(start, ev.count))
            var window: [Int] = [], t = 0.0
            for k in from..<ev.count {
                if t >= CoreSpeech.aheadSeconds { break }
                window.append(k)
                if ev[k].r.usable, let sec = ev[k].r.seconds, sec != 0 { t += sec } else { t += ev[k].w / rate }
            }
            let full = acc(Array(0..<ev.count))
            // all：整篇重新生成要合成的量（已经有的也算）
            let all: [String: Any] = ["segments": ev.count, "chars": (0..<ev.count).reduce(0) { $0 + DocsPy.len(new.segs.texts[$1]) }]
            let redo: [String: Any] = ["full": full, "all": all, "from_position": acc(Array(from..<ev.count)), "ahead": acc(window)]
            res["registered"] = true
            var brief: [String: Any] = [:]
            for k in ["script_version", "ready_pct", "missing_pct", "minutes_ready", "minutes_total"] { brief[k] = s[k] }
            res["new"] = brief
            let readyPct = (s["ready_pct"] as? Double) ?? 0
            res["reuse_pct"] = readyPct
            res["change_pct"] = current.map { SpeechPy.round(readyPct - (($0["ready_pct"] as? Double) ?? 0), 2) as Any } ?? NSNull()
            res["redo"] = redo; res["start"] = start; res["segments"] = ev.count
            var ch = byChannel[channel] ?? ["docs": 0, "segments": 0, "chars": 0, "synth_minutes": 0.0]
            ch["docs"] = ((ch["docs"] as? Int) ?? 0) + 1
            ch["segments"] = ((ch["segments"] as? Int) ?? 0) + ((full["segments"] as? Int) ?? 0)
            ch["chars"] = ((ch["chars"] as? Int) ?? 0) + ((full["chars"] as? Int) ?? 0)
            ch["synth_minutes"] = SpeechPy.round(((ch["synth_minutes"] as? Double) ?? 0) + ((full["synth_minutes"] as? Double) ?? 0), 1)
            byChannel[channel] = ch
            out.append(res)
        }
        let reuse = out.compactMap { ($0["registered"] as? Bool) == true ? $0["reuse_pct"] as? Double : nil }
        return ["items": out, "summary": ["by_channel": byChannel, "avg_reuse_pct": reuse.isEmpty ? NSNull() as Any : SpeechPy.round(SpeechPy.sum(reuse) / Double(reuse.count), 2)] as [String: Any]]
    }
}
