import Foundation

// 正式库、旧预览与新安装互不接管同步目录。新安装只允许在用户选择的父目录下另建，
// 或连接另一台同版 Mac 建立的目录。目录身份和是否上云均记在本机，不能靠替换目录沿用许可。
struct NextSyncDestination {
    static let name = "PaperReader-Open-Sync"
    static let marker = "reader-next-v1.txt"
    static let consentKey = "next_destination_v1"
    private static let owner = "io.github.alpsiyh.paperreader.mac/"
    private static let invalid = CoreSync.Refused(why: "同步目录不属于此版本、位置已更改或含有链接。请另选文件夹，原数据已保留。")
    private static let shared = CoreSync.Refused(why: "请选择个人 iCloud 云盘中未共享的文件夹或本机文件夹。")
    private static let pending = CoreSync.Refused(why: "同步目录的识别文件尚未下载，请在访达中下载后重试。")
    private static let consent = CoreSync.Refused(why: "目标目录已改变或未确认，请重新选择同步文件夹。")
    let folder: URL
    let cloud: Bool
    let token: String?

    static func child(of parent: URL) -> URL {
        parent.resolvingSymlinksInPath().standardizedFileURL.appendingPathComponent(name, isDirectory: true)
    }

    // 仅查询目标，不建目录或写文件。父目录不存在时也不能替用户重建。
    static func inspect(_ folder: URL, allowNew: Bool, checkLogs: Bool = true) throws -> NextSyncDestination {
        let fm = FileManager.default
        let parent = folder.deletingLastPathComponent()
        guard folder.lastPathComponent == name, folder.path == child(of: parent).path,
              let dir = DocsPy.lst(parent.path), dir.isDir, !dir.isLink else { throw invalid }
        let meta = try parent.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemIsSharedKey])
        let cloud = CoreSync.inICloud(parent.path) || meta.isUbiquitousItem == true
        if cloud {
            guard let drive = SyncProbe.drive,
                  parent.path == drive.path || parent.path.hasPrefix(drive.path + "/"),
                  fm.ubiquityIdentityToken != nil, meta.isUbiquitousItem == true, meta.ubiquitousItemIsShared == false else { throw shared }
        }
        if allowNew {
            var p = parent
            while p.path.count > 1 {
                guard ![name, PreviewSync.name, "文献阅读器同步"].contains(p.lastPathComponent),
                      !["format.json", ".format.json.icloud", "reader.db", "papers"].contains(where: {
                          DocsPy.lst(p.appendingPathComponent($0).path) != nil
                      }) else { throw invalid }
                p.deleteLastPathComponent()
            }
        }
        guard let item = DocsPy.lst(folder.path) else {
            guard allowNew, !fm.fileExists(atPath: parent.appendingPathComponent(".\(name).icloud").path) else { throw invalid }
            return NextSyncDestination(folder: folder, cloud: cloud, token: nil)
        }
        guard item.isDir, !item.isLink else { throw invalid }
        let attrs = try folder.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemIsSharedKey])
        guard (!cloud || attrs.ubiquitousItemIsShared == false), (attrs.isUbiquitousItem == true) == cloud else { throw shared }
        // 既有目录即使为空也不能冒领。未下载的标记不能当成新目录。
        let file = folder.appendingPathComponent(marker)
        if cloud, SyncDisk().state(of: file) == .absent { throw pending }
        guard let st = DocsPy.lst(file.path), !st.isLink, !st.isDir, st.size == owner.utf8.count + 36,
              let text = try? String(contentsOf: file, encoding: .utf8), text.hasPrefix(owner),
              let id = UUID(uuidString: String(text.dropFirst(owner.count))) else { throw invalid }
        for component in ["devices", "format.json", ".format.json.nosync", "audio", "products-v1"] {
            if DocsPy.lst(folder.appendingPathComponent(component).path)?.isLink == true { throw invalid }
        }
        // 日志以设备为子目录，不能让外部日志或符号链接绕过上层隔离。
        let devices = folder.appendingPathComponent("devices")
        if checkLogs, DocsPy.lst(devices.path) != nil {
            for device in try fm.contentsOfDirectory(at: devices, includingPropertiesForKeys:nil) {
                guard let st = DocsPy.lst(device.path), !st.isLink else { throw invalid }
                if !st.isDir { continue }
                for log in try fm.contentsOfDirectory(at: device, includingPropertiesForKeys:nil) {
                    if DocsPy.lst(log.path)?.isLink == true { throw invalid }
                }
            }
        }
        return NextSyncDestination(folder: folder, cloud: cloud, token: id.uuidString)
    }

    var identity: String? {
        token.map { (cloud ? "icloud/" : "local/") + $0 }
    }
    private static var cloudAllowed: Bool {
        PreviewServices.active && ProcessInfo.processInfo.environment["READER_BASE"] == nil
    }
    // 只有经用户确认的目标才允许写入 iCloud。测试启动参数不能替代许可。
    func authorize(confirmation: String?, expected: String?, previous: String?) throws {
        guard !cloud || Self.cloudAllowed else { throw Self.consent }
        if let previous {
            guard identity == previous else { throw Self.consent }
            return
        }
        if cloud || confirmation != nil {
            guard confirmation == folder.path, expected == (token ?? "new") else { throw Self.consent }
        }
    }

    // 不创建已失联的旧目录，不写入同名目录。建立新目录的动作只在明确开启时执行。
    func prepare() throws -> String {
        let created: String
        if let token { created = token }
        else {
            guard mkdir(folder.path, 0o700) == 0 else { throw Self.invalid }
            created = UUID().uuidString
            try Data((Self.owner + created).utf8).write(to: folder.appendingPathComponent(Self.marker), options: .withoutOverwriting)
        }
        let current = try Self.inspect(folder, allowNew: false)
        guard current.cloud == cloud, current.token == created, let identity = current.identity else { throw Self.consent }
        return identity
    }

    static func verify(_ folder: URL, db: CoreDB, checkLogs: Bool = true) throws {
        guard let saved = try SyncTables.ctl(db, consentKey), folder.lastPathComponent == name,
              try SyncTables.ctl(db, "folder") == folder.path else { throw consent }
        guard !saved.hasPrefix("icloud/") || cloudAllowed else { throw consent }
        let current = try inspect(folder, allowNew: false, checkLogs: checkLogs)
        guard current.identity == saved else { throw consent }
    }
}
