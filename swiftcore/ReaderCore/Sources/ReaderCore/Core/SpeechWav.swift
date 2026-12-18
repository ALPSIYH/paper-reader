import Foundation

// 音频文件的两件事：从文件头读 WAV 的长度（wav_seconds），在整段音频里找各句的起点（wav_to_array、segment_offsets）。
enum SpeechWav {
    static let sampleRate = 24000           // SR

    private static func le16(_ d: Data, _ at: Int) -> Int { Int(d[d.startIndex + at]) | Int(d[d.startIndex + at + 1]) << 8 }
    private static func le32(_ d: Data, _ at: Int) -> Int { le16(d, at) | le16(d, at + 2) << 16 }
    private static func tag(_ d: Data, _ at: Int, _ s: String) -> Bool { d.count >= at + 4 && d[(d.startIndex + at)..<(d.startIndex + at + 4)].elementsEqual(s.utf8) }

    // wav_seconds：WAV 的长度（秒），从文件头（前 4096 字节）读；不是 WAV 回 nil
    static func seconds(_ path: String) -> Double? {
        guard let head = try? DocsPy.readBytes(path, limit: 4096), let size = DocsPy.st(path)?.size else { return nil }
        guard tag(head, 0, "RIFF"), tag(head, 8, "WAVE") else { return nil }
        var pos = 12
        var fmt: (ch: Int, rate: Int, bits: Int)?
        while pos + 8 <= head.count {
            let n = le32(head, pos + 4)
            if tag(head, pos, "fmt "), pos + 24 <= head.count {
                fmt = (le16(head, pos + 10), le32(head, pos + 12), le16(head, pos + 22))
            } else if tag(head, pos, "data") {
                guard let f = fmt, f.ch != 0, f.rate != 0, f.bits != 0 else { return nil }
                let avail = Int(size) - (pos + 8)
                let data = (n == 0 || n == 0xFFFF_FFFF) ? avail : min(n, avail)
                return SpeechPy.round(Double(data) / (Double(f.rate * f.ch * f.bits) / 8), 3)
            }
            pos += 8 + n + (n & 1)
        }
        return nil
    }

    // wav_to_array：照 Python 的 wave 模块读出全部帧，当成 16 位整数、除以 32767（单精度）。读不了回 nil（Python 那边是抛例外，调用端当成算不出来）
    static func samples(_ d: Data) -> [Float]? {
        guard tag(d, 0, "RIFF"), tag(d, 8, "WAVE") else { return nil }
        var pos = 12
        var framesize: Int?
        while pos + 8 <= d.count {
            let n = le32(d, pos + 4)
            let body = pos + 8
            if tag(d, pos, "fmt ") {
                guard body + 16 <= d.count, n >= 16 else { return nil }
                let format = le16(d, body), channels = le16(d, body + 2)
                var bits = le16(d, body + 14)
                if format == 0xFFFE {                 // WAVE_FORMAT_EXTENSIBLE：子格式必须是 PCM
                    guard n >= 40, body + 40 <= d.count, le16(d, body + 16) >= 22, le16(d, body + 24) == 1 else { return nil }
                    bits = le16(d, body + 14)
                } else if format != 1 { return nil }
                let width = (bits + 7) / 8
                guard width > 0, channels > 0 else { return nil }
                framesize = channels * width
            } else if tag(d, pos, "data") {
                guard let fs = framesize else { return nil }
                let want = (n / fs) * fs
                let got = max(0, min(want, min(n, d.count - body)))
                guard got % 2 == 0 else { return nil }        // np.frombuffer(dtype=int16)：字节数必须是 2 的倍数
                var out = [Float](repeating: 0, count: got / 2)
                let base = d.startIndex + body
                for i in 0..<(got / 2) {
                    let v = Int16(bitPattern: UInt16(d[base + 2 * i]) | UInt16(d[base + 2 * i + 1]) << 8)
                    out[i] = Float(v) / Float(32767)
                }
                return out
            }
            pos = body + n + (n & 1)
        }
        return nil
    }

    // segment_offsets：在整段音频里找出各句的起点（秒）。以字数比例估计，再对齐到最近的静音间隙
    static func segmentOffsets(_ audio: [Float], _ segments: [String]) -> [Double] {
        let n = segments.count
        if n <= 1 || audio.isEmpty { return [] }
        let w = segments.map { max(DocsMD.weight($0), 0.5) }
        let total = SpeechPy.sum(w), dur = Double(audio.count) / Double(sampleRate)
        let targets = (1..<n).map { dur * DocsMD.pySum(w[..<$0]) / total }
        let frame = Int(Double(sampleRate) * 0.01)
        let frames = audio.count / frame
        var sil = [Bool](repeating: false, count: frames)
        let thr = Float(0.015)
        audio.withUnsafeBufferPointer { p in
            for f in 0..<frames {
                var m: Float = 0
                for k in (f * frame)..<((f + 1) * frame) { let a = abs(p[k]); if a > m { m = a } }
                sil[f] = m < thr
            }
        }
        var gaps: [(c: Double, l: Double)] = []
        var i = 0
        while i < frames {
            if sil[i] {
                var j = i
                while j < frames, sil[j] { j += 1 }
                if Double(j - i) * 0.01 >= 0.09 { gaps.append((Double(i + j) / 2 * 0.01, Double(j - i) * 0.01)) }
                i = j
            } else { i += 1 }
        }
        var offs: [Double] = [], used: Set<Int> = []
        let tol = max(0.5, 0.4 * dur / Double(n))
        for t in targets {
            var best: (d: Double, gi: Int, c: Double)?
            for (gi, g) in gaps.enumerated() where !used.contains(gi) {
                let d = abs(g.c - t)
                if d <= tol && (best == nil || d < best!.d) { best = (d, gi, g.c) }
            }
            if let b = best { used.insert(b.gi); offs.append(b.c) } else { offs.append(t) }
        }
        offs.sort()
        return offs.map { SpeechPy.round($0, 3) }
    }
}
