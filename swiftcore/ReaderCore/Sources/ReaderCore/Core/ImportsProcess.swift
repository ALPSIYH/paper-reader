import Foundation

// 通知与本机文件工具。PDF 转换直接由 NativePDF 完成。
final class ImportsProc: @unchecked Sendable {
    // Popen 起不来时 Python 丢的例外（FileNotFoundError、PermissionError…）
    struct SpawnError: Error { let type: String, message: String }

    #if os(macOS)
    private let process = Process()
    private let outPipe = Pipe(), errPipe = Pipe()
    private let lock = NSLock()
    private var errData = Data()
    private let errDone = DispatchSemaphore(value: 0), exited = DispatchSemaphore(value: 0)
    private var pending = Data()

    // env＝交给子进程的整份环境变量；cwd＝工作目录（nil 是沿用内核的）
    init(_ cmd: [String], env: [String: String], cwd: String?) throws {
        let exe = cmd[0]
        guard PLFile.exists(exe) else { throw SpawnError(type: "FileNotFoundError", message: "[Errno 2] No such file or directory: \(DocsPy.repr(exe))") }
        guard access(exe, X_OK) == 0, !PLFile.isDir(exe) else { throw SpawnError(type: "PermissionError", message: "[Errno 13] Permission denied: \(DocsPy.repr(exe))") }
        if let cwd, !PLFile.isDir(cwd) {
            throw PLFile.exists(cwd) ? SpawnError(type: "NotADirectoryError", message: "[Errno 20] Not a directory: \(DocsPy.repr(cwd))")
                                     : SpawnError(type: "FileNotFoundError", message: "[Errno 2] No such file or directory: \(DocsPy.repr(cwd))")
        }
        process.executableURL = URL(fileURLWithPath: exe)
        process.arguments = Array(cmd.dropFirst())
        process.environment = env
        if let cwd { process.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.terminationHandler = { [exited] _ in exited.signal() }
        do { try process.run() } catch { throw SpawnError(type: "OSError", message: error.localizedDescription) }
        // 标准错误在旁边一直读着（Python 是等结束后才读；输出很多时它会卡住，这里不会）
        let h = errPipe.fileHandleForReading
        Thread.detachNewThread { [self] in
            while true {
                let d = h.availableData
                if d.isEmpty { break }
                lock.lock(); errData.append(d); if errData.count > 1 << 20 { errData.removeFirst(errData.count - (1 << 20)) }; lock.unlock()
            }
            errDone.signal()
        }
    }

    // for line in proc.stdout：一行一行交出去（不带行尾），读到子进程关掉输出为止
    func lines(_ body: (String) -> Void) {
        let h = outPipe.fileHandleForReading
        while true {
            let d = h.availableData
            if d.isEmpty { break }
            pending.append(d)
            while let at = pending.firstIndex(of: 0x0A) {
                body(String(decoding: pending[pending.startIndex..<at], as: UTF8.self))
                pending.removeSubrange(pending.startIndex...at)
            }
        }
        if !pending.isEmpty { body(String(decoding: pending, as: UTF8.self)); pending.removeAll() }
    }
    // 全部的标准输出（subprocess.run(capture_output=True) 的 stdout；换行统一成 \n）
    func readAll() -> String {
        var all = Data()
        let h = outPipe.fileHandleForReading
        while true { let d = h.availableData; if d.isEmpty { break }; all.append(d) }
        return PLPy.universalNewlines(String(decoding: all, as: UTF8.self))
    }

    // proc.wait(timeout)：等它结束，回结束码；等不到回 nil
    func wait(timeout: Double? = nil) -> Int32? {
        if let t = timeout {
            if exited.wait(timeout: .now() + t) == .timedOut { return nil }
        } else { exited.wait() }
        exited.signal()                      // 之后再问还是立刻有答案
        return code
    }
    // Python 的 returncode：被信号结束的是负的信号号码
    private var code: Int32 { process.terminationReason == .uncaughtSignal ? -process.terminationStatus : process.terminationStatus }
    func terminate() { if process.isRunning { process.terminate() } }                       // SIGTERM
    func kill() { if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) } }
    // (proc.stderr.read() or "")[-n:]
    func stderrTail(_ n: Int) -> String {
        _ = errDone.wait(timeout: .now() + 5); errDone.signal()
        lock.lock(); let d = errData; lock.unlock()
        let u = Array(PLPy.universalNewlines(String(decoding: d, as: UTF8.self)).unicodeScalars)
        return PLPy.str(u.suffix(n))
    }

    #endif

    // msg.get("i", 0) 这类数字：整数、小数都当成数
    static func number(_ v: PJ?) -> Double {
        switch v { case .int(let i)?: return Double(i); case .float(let d)?: return d; case .bool(let b)?: return b ? 1 : 0; default: return 0 }
    }

    // tempfile.TemporaryDirectory(prefix:)：系统的暂存文件夹里新建一个，用完整个删掉
    static func withTempDir<T>(_ prefix: String, _ body: (String) throws -> T) throws -> T {
        var base = NSTemporaryDirectory()
        while base.count > 1, base.hasSuffix("/") { base.removeLast() }
        var tpl = Array((base + "/" + prefix + "XXXXXXXX").utf8CString)
        guard mkdtemp(&tpl) != nil else { throw JobsPyError(type: "OSError", message: String(cString: strerror(errno))) }
        let dir = String(cString: tpl)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        return try body(dir)
    }
}

// 这一组读写文件的小工具
enum ImportsFS {
    // _atomic_write：先写暂存文件再改名
    static func atomicWrite(_ path: String, _ data: Data) throws {
        let dir = (path as NSString).deletingLastPathComponent, name = (path as NSString).lastPathComponent
        let tmp = "\(dir)/.\(name).\(getpid())-\(String(format: "%08x", UInt32.random(in: 0...UInt32.max))).tmp"
        defer { if PLFile.exists(tmp) { unlink(tmp) } }
        guard FileManager.default.createFile(atPath: tmp, contents: data) else { throw JobsPyError(type: "OSError", message: "写不进 \(tmp)") }
        guard rename(tmp, path) == 0 else { throw JobsPyError(type: "OSError", message: String(cString: strerror(errno)) + "：" + path) }
    }
    // OSError 的 str()：[Errno N] 说明: '路径'
    static func osError(_ code: Int32, _ path: String) -> String { "[Errno \(code)] \(String(cString: strerror(code))): \(DocsPy.repr(path))" }
    static func errorType(_ code: Int32) -> String {
        switch code {
        case ENOENT: return "FileNotFoundError"
        case EACCES, EPERM: return "PermissionError"
        case EEXIST: return "FileExistsError"
        case ENOTDIR: return "NotADirectoryError"
        case EISDIR: return "IsADirectoryError"
        default: return "OSError"
        }
    }
    struct MkdirError: Error { let code: Int32, path: String
        var text: String { ImportsFS.osError(code, path) } }
    // Path(p).mkdir(parents=True, exist_ok=True)：出错时带的是真正建不了的那一层
    static func mkdirs(_ path: String) throws {
        if mkdir(path, 0o777) == 0 { return }
        let e = errno
        if e == ENOENT {
            let parent = (path as NSString).deletingLastPathComponent
            if parent.isEmpty || parent == path { throw MkdirError(code: e, path: path) }
            try mkdirs(parent)
            if mkdir(path, 0o777) == 0 { return }
            let e2 = errno
            if PLFile.isDir(path) { return }
            throw MkdirError(code: e2, path: path)
        }
        if PLFile.isDir(path) { return }
        throw MkdirError(code: e, path: path)
    }
    // str(Path(p))：去掉多余的斜线和单独的「.」
    static func pathStr(_ p: String) -> String {
        if p.isEmpty { return "." }
        let parts = p.split(separator: "/", omittingEmptySubsequences: true).filter { $0 != "." }
        let abs = p.hasPrefix("/")
        let s = parts.joined(separator: "/")
        return abs ? "/" + s : (s.isEmpty ? "." : s)
    }
    // Path(p).name
    static func pathName(_ p: String) -> String {
        p.split(separator: "/", omittingEmptySubsequences: true).filter { $0 != "." }.last.map(String.init) ?? ""
    }
    static func parent(_ p: String) -> String { let d = (p as NSString).deletingLastPathComponent; return d.isEmpty ? "." : d }
    // shutil.rmtree(d, ignore_errors=True)
    static func rmtree(_ p: String) { try? FileManager.default.removeItem(atPath: p) }
    // hashlib.sha1(文件内容).hexdigest()；读不到抛 OSError
    static func sha1File(_ path: String) throws -> String {
        guard let d = PLFile.bytes(path) else { throw JobsPyError(type: "OSError", message: osError(errno == 0 ? EIO : errno, path)) }
        return DocsPy.sha1Hex(d)
    }
    // Python 的 \w（re，文字模式）：字母、各种数字、底线
    static func isWord(_ u: Unicode.Scalar) -> Bool {
        if u == "_" { return true }
        switch u.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter, .decimalNumber, .letterNumber, .otherNumber: return true
        default: return false
        }
    }
    // urllib.parse.unquote：%XX 解开（连着的几个一起当成 UTF-8，坏的换成 U+FFFD）；不成对的 % 原样留着
    static func unquote(_ s: String) -> String {
        let b = Array(s.utf8)
        var out = [UInt8](), run = [UInt8](), i = 0
        func hex(_ c: UInt8) -> UInt8? { switch c { case 48...57: return c - 48; case 65...70: return c - 55; case 97...102: return c - 87; default: return nil } }
        func flush() { if !run.isEmpty { out.append(contentsOf: Array(String(decoding: run, as: UTF8.self).utf8)); run.removeAll() } }
        while i < b.count {
            if b[i] == 0x25, i + 2 < b.count, let h = hex(b[i + 1]), let l = hex(b[i + 2]) { run.append(h << 4 | l); i += 3; continue }
            flush(); out.append(b[i]); i += 1
        }
        flush()
        return String(decoding: out, as: UTF8.self)
    }
}
