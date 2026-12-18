import SwiftUI
import UniformTypeIdentifiers
import ReaderSync

extension MobileSyncController {
    var settingsAttention: Bool {
        if message != nil { return true }
        guard let r = report else { return false }
        return r.held + r.invalid + r.newer + r.lost > 0
    }

    func settingsStatus(compact: Bool = false) -> String {
        if downloading { return compact ? "正在下载" : "正在从 iCloud 下载" }
        if merging { return compact ? "正在合并" : "正在合并阅读记录" }
        if working { return "正在同步" }
        if paused { return "已暂停" }
        if message != nil { return "同步未完成" }
        if !connected { return compact ? "未连接" : "与 Mac 同步" }
        if settingsAttention { return compact ? "需要检查" : "同步需要检查" }
        if let r = report {
            if r.waiting + r.stale > 0 || r.macDelivery == .waiting { return compact ? "等待下载" : "等待 iCloud 下载" }
            if r.macDelivery == .snapshot { return compact ? "仅收到快照" : "已收到 Mac 快照" }
            if r.pending + r.outgoing > 0 { return "有待同步记录" }
        }
        return compact ? "已开启" : "已开启同步"
    }
}

struct MobileSyncSettings: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @ObservedObject private var sync = MobileSyncController.shared
    @State private var picking = false
    @State private var confirm = false

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    Image(systemName: statusIcon)
                        .font(.title2.weight(.medium))
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        .foregroundStyle(sync.settingsAttention ? ReaderPalette.ochre : ReaderPalette.ink)
                        .padding(10)
                        .background(ReaderPalette.wash, in: Circle())
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title).font(.headline)
                        if let date = sync.report?.lastExchange {
                            Text("上次检查 \(date.formatted(date: .abbreviated, time: .shortened))")
                                .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if sync.working { ProgressView().accessibilityLabel(title) }
                }
                .padding(.vertical, 6)
                if let message = sync.message {
                    Text(message).font(.callout).textSelection(.enabled)
                } else if sync.connected && !sync.paused {
                    if sync.report?.macDelivery == .waiting {
                        Text("Mac 的同步文件尚未下载完整，正在等待 iCloud 更新。")
                            .font(.callout).foregroundStyle(.secondary)
                    } else if sync.report?.macDelivery == .snapshot {
                        Text("尚未收到快照之后的更新。如果刚在 Mac 上修改过，请等 iCloud 下载完成。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                if sync.connected {
                    syncActions
                } else {
                    Button("连接 Mac", systemImage: "link") { confirm = true }.disabled(sync.working)
                }
            } footer: {
                if !sync.connected {
                    Text("先在 Mac「设置 → 同步」开启 iCloud 同步，再选择 iCloud 云盘里的 PaperReader-Open-Sync 文件夹。")
                } else if sync.paused {
                    Text("修改会保存在本机，继续后再同步。")
                }
            }
            if let r = sync.report {
                if r.outgoing + r.pending + r.held + r.waiting + r.stale + r.invalid + r.newer + r.lost > 0 {
                    Section("同步详情") {
                        count("等待写出", r.outgoing)
                        count("等待 iCloud 下载", r.waiting + r.stale)
                        count("等待对应文献或功能", r.pending)
                        count("需要在 Mac 检查", r.held + r.invalid)
                        count("需要更新阅读器", r.newer)
                        if r.lost > 0 {
                            NavigationLink {
                                MobileSyncConflicts()
                            } label: { count("已保留的冲突文本", r.lost) }
                        }
                    }
                }
                Section("已连接的设备") {
                    Label("本机", systemImage: UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone")
                    ForEach(r.devices.filter { $0.d != r.device }, id: \.d) { d in
                        LabeledContent {
                            if let t = r.deviceTimes[d.d], t > 0 {
                                Text(Date(timeIntervalSince1970: Double(t) / 1000), style: .relative).font(.subheadline).monospacedDigit()
                            }
                        } label: {
                            Label(d.name.isEmpty ? d.kind : d.name, systemImage: d.kind == "mac" ? "desktopcomputer" : "iphone")
                        }
                    }
                }
            }
            MobileMediaSettings()
            Section {
                if sync.connected {
                    Button("重新授权同步文件夹") { picking = true }.disabled(sync.working)
                }
                DisclosureGroup("同步哪些内容") {
                    Text("连接后，打开阅读器会自动同步。刚换设备时，请等 iCloud 下载完成。")
                    Text("同一书库中的阅读和朗读进度、笔记、高亮、PDF 批注、问答、清单、主题、项目、综述、对照表、订阅、部分偏好与用量。")
                    Text("原始 PDF 仍从书库读取。私人导入的文件和密钥保留在本机。")
                }.font(.callout)
            }
        }
        .readerSettingsSurface()
        .interactiveDismissDisabled(sync.merging)
        .confirmationDialog("与 Mac 合并阅读记录？", isPresented: $confirm, titleVisibility: .visible) {
            Button("选择同步文件夹") { picking = true }
        } message: {
            Text("阅读记录、笔记、批注、问答、清单、研究资料、订阅、部分偏好与用量将写入所选目录。请只选择你自己的 iCloud 云盘。首次合并前会在手机保留备份。")
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let url): sync.connect(url)
            case .failure(let error) where (error as NSError).code != NSUserCancelledError: sync.recordFailure(error)
            default: break
            }
        }
    }

    private var syncActions: some View {
        let layout = typeSize >= .xxLarge
            ? AnyLayout(VStackLayout(spacing: 8))
            : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            if !sync.paused {
                Button { sync.requestRefresh(manual: true) } label: {
                    Label("立即同步", systemImage: "arrow.triangle.2.circlepath")
                        .fontWeight(.semibold)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(ReaderPalette.wash, in: RoundedRectangle(cornerRadius: 12))
                        .contentShape(Rectangle())
                }
            }
            Button { sync.setPaused(!sync.paused) } label: {
                Label(sync.paused ? "继续同步" : "暂停同步", systemImage: sync.paused ? "play" : "pause")
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
        }
        .buttonStyle(.borderless)
        .tint(ReaderPalette.ink)
        .disabled(sync.working)
    }

    private var statusIcon: String {
        if sync.paused { return "pause.circle" }
        if sync.settingsAttention { return "exclamationmark.icloud" }
        if sync.downloading { return "icloud.and.arrow.down" }
        return "icloud"
    }

    private var title: String { sync.settingsStatus() }

    @ViewBuilder private func count(_ label: String, _ n: Int) -> some View {
        if n > 0 { LabeledContent(label, value: n.formatted()).monospacedDigit() }
    }
}

private struct MobileSyncConflicts: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var items: [MobileSyncLostItem] = []
    @State private var failure: String?
    var body: some View {
        List {
            if let failure { Text(failure) }
            ForEach(items) { item in
                VStack(alignment: .leading, spacing: 8) {
                    Text(item.text).textSelection(.enabled)
                    let layout = typeSize.isAccessibilitySize
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                        : AnyLayout(HStackLayout(spacing: 10))
                    layout {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.device)
                            Text(item.date, format: .dateTime.year().month().day().hour().minute())
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .foregroundStyle(.secondary)
                        Button("复制", systemImage: "doc.on.doc") { UIPasteboard.general.string = item.text }
                            .buttonStyle(.borderless)
                    }.font(.subheadline)
                }
            }
        }
        .readerSettingsSurface()
        .navigationTitle("已保留的文本")
        .task {
            do { items = try MobileSyncController.shared.conflicts() }
            catch { failure = error.localizedDescription }
        }
    }
}
