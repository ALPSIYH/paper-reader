import Foundation
import AVFoundation

/// Local playback and offsets use WAV. The shared copy is mono, 24 kHz AAC.
/// Folder and base name are the existing recipe and exact text digests.
final class SharedAudio: @unchecked Sendable {
    private let queue = DispatchQueue(label: "reader.audio.shared", qos: .utility)
    private let lock = NSLock()
    private var hits = 0, misses = 0, written = 0, failed = 0
    private var generation = 0
    private var pending = Set<String>()
    private var scanning = false, retry = false
    private var remaining = 0

    func stats() -> [String: Int] {
        lock.lock(); defer { lock.unlock() }
        return ["hits": hits, "misses": misses, "written": written, "failed": failed, "pending": pending.count + remaining]
    }
    func cancel() {
        lock.withLock {
            generation += 1; pending.removeAll()
            scanning = false; retry = false; remaining = 0
        }
    }
    func root(_ app: CoreApp) -> URL? {
        guard let sync = app.sync, (try? sync.state()) == .on,
              (try? SyncTables.ctl(app.db,"audio_enabled")) == "1",
              (try? SyncTables.ctl(app.db,"recheck")) != "ask",
              let path = try? SyncTables.ctl(app.db,"folder"), path.hasPrefix("/") else { return nil }
        let folder = URL(fileURLWithPath:path, isDirectory:true)
        if PreviewServices.nextBundle {
            guard (try? NextSyncDestination.verify(folder, db: app.db, checkLogs: false)) != nil else { return nil }
        } else if PreviewServices.previewBundle, (try? PreviewSync.check(folder)) == nil { return nil }
        return folder.resolvingSymlinksInPath()
    }

    static func target(_ root: URL, name: String) -> URL? {
        guard let m = CoreSpeech.reNewName.match(name), let recipe = m[1], let text = m[2] else { return nil }
        let fm = FileManager.default
        let canonical = root.resolvingSymlinksInPath().standardizedFileURL
        let audio = canonical.appendingPathComponent("audio")
        let folder = audio.appendingPathComponent(recipe)
        for d in [audio, folder] where (try? fm.destinationOfSymbolicLink(atPath:d.path)) != nil { return nil }
        let file = folder.appendingPathComponent("\(text).m4a")
        guard (try? fm.destinationOfSymbolicLink(atPath:file.path)) == nil,
              let real = try? DocsPy.realPath(file.path), let base = try? DocsPy.realPath(canonical.path),
              real.hasPrefix(base + "/") else { return nil }
        return file
    }
    enum Failure: Error { case invalidAudio }
    // Optional, local-only fallback on Macs whose AudioToolbox service
    // does not provide an AAC codec. Never pass environment credentials.
    private static func transcode(_ input: URL, _ output: URL, encoding: Bool) throws {
        #if os(macOS)
        guard let bin = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { throw Failure.invalidAudio }
        var args = [bin, "-nostdin", "-loglevel", "error", "-protocol_whitelist", "file", "-f", encoding ? "wav" : "mov", "-i", input.path,
                    "-vn", "-map", "0:a:0", "-ac", "1", "-ar", "24000", "-t", "1800", "-c:a", encoding ? "aac" : "pcm_s16le"]
        if encoding { args += ["-b:a", "40k"] }
        let command = try ImportsProc(args + ["-y",output.path], env:["LANG":"C"], cwd:nil)
        let timeout = DispatchWorkItem { command.kill() }
        DispatchQueue.global().asyncAfter(deadline:.now()+120, execute:timeout)
        _ = command.readAll()
        let status = command.wait()
        timeout.cancel()
        guard status == 0 else { throw Failure.invalidAudio }
        #else
        throw Failure.invalidAudio
        #endif
    }

    static func encode(_ input: URL, to file: URL) throws {
        do { try encodeSystem(input, to:file) }
        catch {
            guard let length = SpeechWav.seconds(input.path), length > 0, length <= 1800 else { throw Failure.invalidAudio }
            let temp = file.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).m4a")
            defer { try? FileManager.default.removeItem(at:temp) }
            try transcode(input,temp,encoding:true)
            guard let frames = SynthAudio.samples(try decode(temp)), abs(Double(frames.count)/24000 - length) < 0.2 else { throw Failure.invalidAudio }
            if !FileManager.default.fileExists(atPath:file.path) { try FileManager.default.moveItem(at:temp, to:file) }
        }
    }
    private static func encodeSystem(_ input: URL, to file: URL) throws {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: file.path) else { return }
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories:true)
        let tmp = file.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).m4a")
        guard fm.createFile(atPath:tmp.path, contents:nil) else { throw Failure.invalidAudio }
        defer { if fm.fileExists(atPath:tmp.path) { try? fm.removeItem(at: tmp) } }
        let expected = try autoreleasepool { () throws -> Int64 in
            let wav = try AVAudioFile(forReading:input)
            guard wav.length > 0, wav.length <= 24000 * 1800, wav.processingFormat.sampleRate == 24000,
                  wav.processingFormat.channelCount == 1, let buf = AVAudioPCMBuffer(pcmFormat:wav.processingFormat, frameCapacity:16384) else { throw Failure.invalidAudio }
            let output = try AVAudioFile(forWriting:tmp, settings:[AVFormatIDKey:kAudioFormatMPEG4AAC, AVNumberOfChannelsKey:1,
                AVSampleRateKey:24000, AVEncoderBitRateKey:40000])
            while wav.framePosition < wav.length {
                try wav.read(into:buf)
                guard buf.frameLength > 0 else { throw Failure.invalidAudio }
                try output.write(from:buf)
            }
            if #available(macOS 15, iOS 18, *) { output.close() }
            return wav.length
        }
        let check = try AVAudioFile(forReading:tmp)
        guard check.length > 0 && abs(check.length-expected) <= 4096 else { throw Failure.invalidAudio }
        if !fm.fileExists(atPath: file.path) { try fm.moveItem(at:tmp, to:file) }
    }

    static func decode(_ file: URL) throws -> Data {
        let attributes = try file.resourceValues(forKeys:[.fileSizeKey,.isRegularFileKey,.isSymbolicLinkKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink != true,
              (1...32_000_000).contains(attributes.fileSize ?? 0) else { throw Failure.invalidAudio }
        do { return try decodeSystem(file) }
        catch {
            return try ImportsProc.withTempDir("reader-aac-") { dir in
                let tmp = URL(fileURLWithPath:dir).appendingPathComponent("audio.wav")
                try transcode(file,tmp,encoding:false)
                let wav = try Data(contentsOf:tmp)
                guard let duration = SpeechWav.seconds(tmp.path), duration > 0, duration <= 1800 else { throw Failure.invalidAudio }
                return wav
            }
        }
    }

    // AVAudioFile.framePosition can raise an Objective-C exception when
    // the system converter isn't available. Check each OSStatus instead.
    private static func decodeSystem(_ file: URL) throws -> Data {
        var fileRef: ExtAudioFileRef?
        guard ExtAudioFileOpenURL(file as CFURL, &fileRef) == noErr, let ref = fileRef else { throw Failure.invalidAudio }
        defer { ExtAudioFileDispose(ref) }
        var input = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout.size(ofValue: input))
        guard ExtAudioFileGetProperty(ref, kExtAudioFileProperty_FileDataFormat, &size, &input) == noErr,
              input.mChannelsPerFrame == 1, input.mSampleRate == 24000, input.mFormatID == kAudioFormatMPEG4AAC else { throw Failure.invalidAudio }
        var format = AudioStreamBasicDescription(mSampleRate: 24000, mFormatID:kAudioFormatLinearPCM,
            mFormatFlags:kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, mBytesPerPacket:2,
            mFramesPerPacket:1, mBytesPerFrame:2, mChannelsPerFrame:1, mBitsPerChannel:16, mReserved:0)
        guard ExtAudioFileSetProperty(ref, kExtAudioFileProperty_ClientDataFormat, size, &format) == noErr else { throw Failure.invalidAudio }
        var pcm = Data(), buffer = [UInt8](repeating:0, count:32768)
        while pcm.count <= 86_400_000 {
            var frames: UInt32 = 16384
            let status = buffer.withUnsafeMutableBytes { bytes -> OSStatus in
                var list = AudioBufferList(mNumberBuffers:1, mBuffers:AudioBuffer(mNumberChannels:1, mDataByteSize:32768, mData:bytes.baseAddress))
                return ExtAudioFileRead(ref, &frames, &list)
            }
            guard status == noErr, frames <= 16384 else { throw Failure.invalidAudio }
            if frames == 0 { break }
            pcm.append(contentsOf:buffer.prefix(Int(frames)*2))
        }
        guard !pcm.isEmpty, pcm.count <= 86_400_000 else { throw Failure.invalidAudio }
        return SynthAudio.wavBytes(pcm)
    }

    // Keep an encoding in a private temporary file until permission and the
    // target directory have been revalidated. Never replace an existing cloud copy.
    private func upload(_ app: CoreApp, name: String, base: URL, ticket: Int) {
        guard let dest = Self.target(base, name: name), !FileManager.default.fileExists(atPath: dest.path),
              !Self.placeholder(dest), lock.withLock({ generation == ticket }), root(app) == base else { return }
        let input = app.dataDir.appendingPathComponent("tts_cache/\(name)")
        guard DocsPy.lst(input.path)?.isFile == true, DocsPy.lst(input.deletingLastPathComponent().path)?.isDir == true else { return }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: tmp) }
        do {
            try Self.encode(input, to: tmp)
            guard lock.withLock({ generation == ticket }), root(app) == base else { return }
            _ = try ReaderSharedMedia.audio(root: base, name: name, local: tmp)
            lock.withLock { if generation == ticket { written += 1 } }
        } catch {
            lock.withLock { if generation == ticket { failed += 1; retry = true } }
        }
    }

    func enqueue(_ app: CoreApp, name: String) {
        guard let base = root(app), CoreSpeech.reNewName.match(name) != nil else { return }
        let ticket = lock.withLock { pending.insert(name).inserted ? generation : nil }
        guard let ticket else { return }
        queue.async { [weak self, weak app] in
            guard let self, let app else { return }
            self.upload(app, name: name, base: base, ticket: ticket)
            self.lock.withLock { if self.generation == ticket { self.pending.remove(name) } }
        }
    }

    func retryIfNeeded(_ app: CoreApp) {
        if lock.withLock({ retry && !scanning }) { backfill(app) }
    }
    func backfill(_ app: CoreApp) {
        let ticket: Int? = lock.withLock {
            guard !scanning else { return nil }
            scanning = true; retry = false
            return generation
        }
        guard let ticket else { return }
        queue.async { [weak self, weak app] in
            guard let self, let app else { return }
            guard let base = self.root(app) else {
                self.lock.withLock { if self.generation == ticket { self.scanning = false; self.retry = true } }
                return
            }
            let folder = app.dataDir.appendingPathComponent("tts_cache")
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
                .filter { $0.hasSuffix(".wav") && CoreSpeech.reNewName.match($0) != nil }
            self.batch(app, base: base, names: names[...], ticket: ticket)
        }
    }

    // One bounded batch at a time. Foreground synthesis gets a turn between
    // batches even when tens of thousands of older WAVs need encoding.
    private func batch(_ app: CoreApp, base: URL, names: ArraySlice<String>, ticket: Int) {
        guard lock.withLock({ generation == ticket }) else { return }
        guard !names.isEmpty, root(app) == base else {
            lock.withLock {
                if generation == ticket {
                    remaining = 0; scanning = false
                    if !names.isEmpty { retry = true }
                }
            }
            return
        }
        let batch = names.prefix(12)
        lock.withLock { if generation == ticket { remaining = names.count } }
        for name in batch {
            guard lock.withLock({ generation == ticket }) else { return }
            autoreleasepool { upload(app, name: name, base: base, ticket: ticket) }
        }
        queue.async { [weak self, weak app] in
            guard let self, let app else { return }
            self.batch(app, base: base, names: names.dropFirst(batch.count), ticket: ticket)
        }
    }

    static func placeholder(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath:url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).icloud").path)
    }

    func read(_ app: CoreApp, name: String) throws -> Data? {
        guard let base = root(app), let file = Self.target(base, name:name) else { return nil }
        let fm = FileManager.default
        if Self.placeholder(file) || (try? file.resourceValues(forKeys:[.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus) == .notDownloaded {
            try? fm.startDownloadingUbiquitousItem(at:file)
            throw ApiError(409, "已有共享语音，等待 iCloud 下载后重试。")
        }
        guard fm.fileExists(atPath:file.path) else {
            lock.lock(); misses += 1; lock.unlock()
            return nil
        }
        do {
            let data = try Self.decode(file)
            lock.lock(); hits += 1; lock.unlock()
            return data
        } catch {
            lock.lock(); failed += 1; lock.unlock()
            throw ApiError(409, "共享语音文件无法解码，已停止自动付费合成。")
        }
    }
}
