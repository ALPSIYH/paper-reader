import Foundation

// 合成这一组的音频工具（tts_server.py 的 _pcm_to_wav、_resample_wav、_trim、normalize、_normalize_wav、fake_wav）。
// 数值照 numpy 的做法逐步算：单精度的地方用 Float、双精度的地方用 Double，求和用 numpy 的成对求和，转 16 位整数是向零截断。
// 和 Python 的逐项比对在 tools/synth/numeric_cases.py（生成用例与 Python 的答案）与 corecheck 的 synth-numeric。
enum SynthAudio {
    static let sampleRate = SpeechWav.sampleRate          // SR = 24000

    // ---------- WAV 的读写 ----------
    // wave.open(buf, "wb")：44 字节的文件头＋数据（PCM、16 位）
    static func wavBytes(_ pcm: Data, rate: Int = 24000, channels: Int = 1) -> Data {
        var d = Data(capacity: 44 + pcm.count)
        func u32(_ v: Int) { var x = UInt32(truncatingIfNeeded: v).littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func u16(_ v: Int) { var x = UInt16(truncatingIfNeeded: v).littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + pcm.count); d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(channels); u32(rate); u32(rate * channels * 2); u16(channels * 2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(pcm.count)
        d.append(pcm)
        return d
    }
    // (np.clip(a, -1, 1) * 32767).astype(np.int16).tobytes()：单精度相乘，向零截断
    static func int16Bytes(_ a: [Float], clip: Bool = true) -> Data {
        var d = Data(count: a.count * 2)
        d.withUnsafeMutableBytes { raw in
            let p = raw.bindMemory(to: Int16.self)
            for i in 0..<a.count {
                var x = a[i]
                if clip { x = x < -1 ? -1 : (x > 1 ? 1 : x) }
                let v = x * Float(32767)
                // 没有夹过的值（fake_wav）超出 16 位时 numpy 的结果依平台而定；这里夹在边界上（替身的振幅是 0.02，不会走到）
                p[i] = v.isNaN ? 0 : Int16(max(-32768, min(32767, v.rounded(.towardZero)))).littleEndian
            }
        }
        return d
    }
    // _pcm_to_wav：原始 PCM（16 位、单声道）加上文件头；多出来的半个采样丢掉
    static func pcmToWav(_ pcm: Data, rate: Int = 24000) -> Data {
        wavBytes(pcm.prefix(pcm.count - pcm.count % 2), rate: rate)
    }

    // Python wave 模块读 WAV：采样率、声道、每个采样的字节数、全部帧
    struct WavIn { let rate: Int, channels: Int, width: Int; let frames: Data }
    struct WavError: Error, CustomStringConvertible { let description: String }
    static func readWav(_ d: Data) throws -> WavIn {
        let b = [UInt8](d)
        func le16(_ at: Int) -> Int { Int(b[at]) | Int(b[at + 1]) << 8 }
        func le32(_ at: Int) -> Int { le16(at) | le16(at + 2) << 16 }
        func tag(_ at: Int, _ s: String) -> Bool { b.count >= at + 4 && Array(b[at..<(at + 4)]) == Array(s.utf8) }
        guard tag(0, "RIFF") else { throw WavError(description: "file does not start with RIFF id") }
        guard tag(8, "WAVE") else { throw WavError(description: "not a WAVE file") }
        var pos = 12
        var fmt: (rate: Int, ch: Int, width: Int)?
        while pos + 8 <= b.count {
            let n = le32(pos + 4), body = pos + 8
            if tag(pos, "fmt ") {
                guard body + 16 <= b.count, n >= 16 else { throw WavError(description: "bad fmt chunk") }
                let format = le16(body), ch = le16(body + 2), rate = le32(body + 4), bits = le16(body + 14)
                if format == 0xFFFE {
                    guard n >= 40, body + 40 <= b.count, le16(body + 16) >= 22, le16(body + 24) == 1 else { throw WavError(description: "unknown extended format") }
                } else if format != 1 { throw WavError(description: "unknown format: \(format)") }
                let width = (bits + 7) / 8
                guard width > 0 else { throw WavError(description: "bad sample width") }
                guard ch > 0 else { throw WavError(description: "bad # of channels") }
                fmt = (rate, ch, width)
            } else if tag(pos, "data") {
                guard let f = fmt else { throw WavError(description: "data chunk before fmt chunk") }
                let fs = f.ch * f.width
                let want = (n / fs) * fs
                let got = max(0, min(want, min(n, b.count - body)))
                return WavIn(rate: f.rate, channels: f.ch, width: f.width, frames: Data(b[body..<(body + got)]))
            }
            pos = body + n + (n & 1)
        }
        throw WavError(description: "fmt chunk and/or data chunk missing")
    }

    // ---------- numpy 的几个算法 ----------
    // np.add.reduce 对连续的单精度数组：成对求和（128 个一块、块内 8 路累加）
    static func pairwiseSum(_ a: UnsafeBufferPointer<Float>, _ lo: Int, _ n: Int) -> Float {
        if n < 8 {
            var res: Float = 0
            for i in 0..<n { res += a[lo + i] }
            return res
        }
        if n <= 128 {
            var r0 = a[lo], r1 = a[lo + 1], r2 = a[lo + 2], r3 = a[lo + 3], r4 = a[lo + 4], r5 = a[lo + 5], r6 = a[lo + 6], r7 = a[lo + 7]
            var i = 8
            let top = n - (n % 8)
            while i < top {
                r0 += a[lo + i]; r1 += a[lo + i + 1]; r2 += a[lo + i + 2]; r3 += a[lo + i + 3]
                r4 += a[lo + i + 4]; r5 += a[lo + i + 5]; r6 += a[lo + i + 6]; r7 += a[lo + i + 7]
                i += 8
            }
            var res = ((r0 + r1) + (r2 + r3)) + ((r4 + r5) + (r6 + r7))
            while i < n { res += a[lo + i]; i += 1 }
            return res
        }
        var n2 = n / 2
        n2 -= n2 % 8
        return pairwiseSum(a, lo, n2) + pairwiseSum(a, lo + n2, n - n2)
    }
    // np.mean(单精度数组)：单精度求和，再除以个数
    static func mean(_ a: [Float]) -> Float {
        a.withUnsafeBufferPointer { pairwiseSum($0, 0, $0.count) } / Float(a.count)
    }

    // ---------- 修剪、音量 ----------
    // _trim：去掉头尾的静音（门槛 thr），各留 keep 秒，最多各剪 max_cut 秒。全是静音时留前 0.1 秒
    static func trim(_ a: [Float], thr: Double = 0.012, keep: Double = 0.03, maxCut: Double = 1.0) -> [Float] {
        if a.isEmpty { return a }
        let t = Float(thr)
        guard let first = a.firstIndex(where: { abs($0) > t }), let last = a.lastIndex(where: { abs($0) > t }) else {
            return Array(a.prefix(Int(Double(sampleRate) * 0.1)))
        }
        let k = Int(keep * Double(sampleRate)), cut = Int(maxCut * Double(sampleRate))
        let s = max(0, min(first - k, cut))
        let e = min(a.count, max(last + k, a.count - cut))
        return s < e ? Array(a[s..<e]) : []
    }
    // normalize：把均方根音量调到 normalize_db（分贝），峰值不超过 0.98。target 为 nil（配置里写了 null）或音频太小声时原样
    static func normalize(_ a: [Float], targetDB: Double?) -> [Float] {
        guard let target = targetDB, !a.isEmpty else { return a }
        let sq = a.map { $0 * $0 }
        let rms = Double(mean(sq).squareRoot())
        if rms < 1e-4 { return a }
        var gain = pow(10.0, target / 20) / rms
        var peak: Float = 0
        for x in a { let v = abs(x); if v > peak { peak = v } }
        gain = min(gain, 0.98 / (Double(peak) + 1e-9))
        let g = Float(gain)
        return a.map { $0 * g }
    }
    // _normalize_wav：读成单精度 → 修剪（keep 0.06）→ 调音量 → 写回 24 kHz 单声道 16 位
    static func normalizeWav(_ data: Data, targetDB: Double?) throws -> Data {
        guard let a = samples(data) else { throw WavError(description: "not a readable WAVE file") }
        return wavBytes(int16Bytes(normalize(trim(a, keep: 0.06), targetDB: targetDB)), rate: sampleRate)
    }

    // ---------- 换采样率 ----------
    // _resample_wav：任何采样率、声道数、位深的 WAV → 24 kHz 单声道 16 位（多声道取平均，线性内插）
    static func resampleWav(_ data: Data) throws -> Data {
        let w = try readWav(data)
        let raw = [UInt8](w.frames)
        var a: [Float]
        if w.width == 2 {
            guard raw.count % 2 == 0 else { throw WavError(description: "buffer size must be a multiple of element size") }
            a = (0..<(raw.count / 2)).map { Float(Int16(bitPattern: UInt16(raw[2 * $0]) | UInt16(raw[2 * $0 + 1]) << 8)) / Float(32767) }
        } else if w.width == 4 {
            guard raw.count % 4 == 0 else { throw WavError(description: "buffer size must be a multiple of element size") }
            a = (0..<(raw.count / 4)).map {
                let v = Int32(bitPattern: UInt32(raw[4 * $0]) | UInt32(raw[4 * $0 + 1]) << 8 | UInt32(raw[4 * $0 + 2]) << 16 | UInt32(raw[4 * $0 + 3]) << 24)
                return Float(v) / Float(2147483647)
            }
        } else {
            a = raw.map { (Float($0) - 128) / 128 }
        }
        if w.channels > 1 {
            let ch = w.channels
            guard a.count % ch == 0 else { throw WavError(description: "cannot reshape array") }
            var m = [Float](repeating: 0, count: a.count / ch)
            a.withUnsafeBufferPointer { p in for i in 0..<m.count { m[i] = pairwiseSum(p, i * ch, ch) / Float(ch) } }
            a = m
        }
        if w.rate != sampleRate {
            guard w.rate > 0 else { throw WavError(description: "division by zero") }
            let n = a.count
            let m = Int(Double(n * sampleRate) / Double(w.rate))
            var out = [Float](repeating: 0, count: max(0, m))
            if m > 0 {
                guard n > 0 else { throw WavError(description: "array of sample points is empty") }
                // np.linspace(0, n-1, m)：k × 步长，最后一个直接是终点；np.interp：斜率 ×（x − 左点）＋ 左值，全用双精度
                let stop = Double(n - 1)
                let step = m > 1 ? stop / Double(m - 1) : 0
                for k in 0..<m {
                    let x = (m > 1 && k == m - 1) ? stop : Double(k) * step
                    var j = Int(x.rounded(.down))
                    if j >= n - 1 { j = n - 1 }
                    if j == n - 1 || Double(j) == x { out[k] = Float(Double(a[j])) }
                    else { out[k] = Float((Double(a[j + 1]) - Double(a[j])) * (x - Double(j)) + Double(a[j])) }
                }
            }
            a = out
        }
        return wavBytes(int16Bytes(a), rate: sampleRate)
    }

    // ---------- 替身引擎 ----------
    // fake_wav：开发实例的替身（--fake-engine cloud）。每一句一段 16 Hz、振幅 0.02 的正弦（听不见，但高于句界侦测的静音门槛），句尾 0.25 秒静音；
    // 长度依加权字数。应用里没有替身，只有双副本比对时用
    static func fakeParts(_ text: String) -> [String] {
        // re.split(r"(?<=[。！？!?.])\s*", text)：每个句末符号之后切开，后面的空白吃掉；只有空白的不要；一段都没有就是整段文字
        let enders: Set<Unicode.Scalar> = ["。", "！", "？", "!", "?", "."]
        let u = Array(text.unicodeScalars)
        var parts: [String] = [], cur = String.UnicodeScalarView()
        var i = 0
        while i < u.count {
            cur.append(u[i])
            if enders.contains(u[i]) {
                parts.append(String(cur)); cur = String.UnicodeScalarView()
                i += 1
                while i < u.count, DocsPy.isSpace(u[i]) { i += 1 }
                continue
            }
            i += 1
        }
        parts.append(String(cur))
        let kept = parts.filter { !DocsPy.strip($0).isEmpty }
        return kept.isEmpty ? [text] : kept
    }
    static func fakeWav(_ text: String, secondsPerWeight: Double = 0.21) -> Data {
        let sr = Double(sampleRate)
        let w = 2 * Double.pi * 16
        let gap = Int(sr * 0.25)
        let lens = fakeParts(text).map { max(Int(sr * secondsPerWeight * max(DocsMD.weight($0), 2.0)), Int(sr * 0.4)) }
        var a = [Float](repeating: 0, count: lens.reduce(0) { $0 + $1 + gap })
        a.withUnsafeMutableBufferPointer { p in
            var at = 0
            for n in lens {
                for k in 0..<n { p[at + k] = Float(0.02 * sin(w * (Double(k) / sr))) }
                at += n + gap
            }
        }
        return wavBytes(int16Bytes(a, clip: false), rate: sampleRate)
    }
    // wav_to_array 的快路：自己写出来的 WAV（44 字节文件头、单声道 16 位）直接整块读；别的样子交给 SpeechWav.samples
    static func samples(_ d: Data) -> [Float]? {
        guard d.count >= 44, d.prefix(4).elementsEqual("RIFF".utf8), d.dropFirst(36).prefix(4).elementsEqual("data".utf8) else { return SpeechWav.samples(d) }
        return d.withUnsafeBytes { raw -> [Float]? in
            func le16(_ at: Int) -> Int { Int(raw[at]) | Int(raw[at + 1]) << 8 }
            func le32(_ at: Int) -> Int { le16(at) | le16(at + 2) << 16 }
            guard le32(16) == 16, le16(20) == 1, le16(22) == 1, le16(34) == 16, le32(40) == raw.count - 44, (raw.count - 44) % 2 == 0 else { return nil }
            let n = (raw.count - 44) / 2
            var out = [Float](repeating: 0, count: n)
            for i in 0..<n {
                let v = Int16(bitPattern: UInt16(raw[44 + 2 * i]) | UInt16(raw[45 + 2 * i]) << 8)
                out[i] = Float(v) / Float(32767)
            }
            return out
        } ?? SpeechWav.samples(d)
    }
}
